// SPDX-License-Identifier: GPL-2.0-or-later
//! The machine: one VM, its guest RAM, and one carrier thread per vCPU.
//!
//! A machine is built from a [`MachineConfig`]. Building it creates the VM,
//! maps guest RAM, installs the interrupt controller and measures the
//! virtual-timer timebase; no vCPU exists until [`Machine::run`] starts one
//! carrier thread per configured vCPU. The library binds a vCPU to the thread
//! that calls `hv_vcpu_create`, so each carrier creates its own vCPU, runs it
//! and drops it on the same thread, and [`Machine`] itself holds none.
//!
//! A run ends when the guest powers off or resets, or when the caller asks it
//! to stop. A stop request ends each running vCPU at its next exit and wakes
//! each parked one, so no carrier waits out its park before the run can join
//! it.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, PoisonError, mpsc};
use std::time::{Duration, Instant};

use hvf_sys::hv::{Gic as KernelGic, GicConfig};
use hvf_sys::mem::GuestRam;
use hvf_sys::{GuestRamRegion, InterruptType, MemoryFlags, Register, Vcpu, VcpuExit, VcpuId, Vm};

use crate::block::{self, BlockDevice};
use crate::exit::{
    ExitAction, ExitClass, ExitFault, ExitHandler, System, data_abort_has_syndrome,
    data_abort_is_cache_maintenance, data_abort_is_write, data_abort_register, data_abort_width,
};
use crate::fdt::{self, DeviceTable, Node};
use crate::gic::{self, Gic, GicHost, GicModel, GicRegisterHost, MmioError, SpiLine};
use crate::loader::{self, EntryRegisters, Image, Layout};
use crate::net::NetDevice;
use crate::psci::Psci;
use crate::virtio_mmio::{Device, Devices};
use crate::vtimer::{Park, TimerDelivery, TimerLine, UNARMED_TIMER_PARK, VirtualTimer};
use crate::{Error, Result};

/// The guest-physical address the RAM mapping starts at.
///
/// The loader places the kernel at the same address, which
/// `crate::loader::Layout::plan` takes as its base argument.
pub const GUEST_RAM_BASE: u64 = 0x4000_0000;

/// The guest-physical base of the block device's register window.
pub const DEVICE_WINDOW_BASE: u64 = 0x0a00_0000;

/// The largest queue the block device serves.
const BLOCK_QUEUE_SIZE: u32 = block::QUEUE_SIZE;

/// How long the completion pump waits for a report before it re-checks whether
/// the run still needs it.
const COMPLETION_PUMP_WAIT: Duration = Duration::from_millis(250);

/// How long the network receiver rests after a readiness it could not turn into
/// frames.
///
/// The provider's descriptor is level-triggered: one byte per queued frame
/// keeps it readable, and a device the driver has not started or has posted no
/// buffer to would stay readable without a frame. The rest keeps that state
/// from spinning the thread, at a cost of at most this delay on the next frame.
const NET_IDLE_BACKOFF: Duration = Duration::from_millis(10);

/// The block device the machine builds from `block_images`, and the window it
/// occupies.
struct BlockPlan {
    /// The device itself, opened before the hypervisor is asked for anything.
    device: BlockDevice,
    /// The guest-physical base of the device's register window.
    window: u64,
}

impl BlockPlan {
    /// The block device the configuration asks for, or `None` when it names no
    /// image.
    ///
    /// Every image is opened here, before the hypervisor is asked for
    /// anything, so an image the host refuses ends the machine's creation with
    /// no VM, mapping or worker behind it.
    fn of(config: &MachineConfig) -> Result<Option<Self>> {
        let Some((name, _)) = config.block_images.first() else {
            return Ok(None);
        };
        let images = config
            .block_images
            .iter()
            .map(|(_, path)| block::Image {
                path: path.clone(),
                read_only: false,
            })
            .collect::<Vec<_>>();
        let device = BlockDevice::new(images).map_err(|source| Error::Device {
            device: name.clone(),
            source: Box::new(source),
        })?;
        Ok(Some(BlockPlan {
            device,
            window: DEVICE_WINDOW_BASE,
        }))
    }

    /// What the transport reports about the device behind the window.
    fn transport(&self) -> Device {
        Device {
            device_id: block::DEVICE_ID,
            features: self.device.features(),
            queue_count: 1,
            queue_size: BLOCK_QUEUE_SIZE,
        }
    }

    /// The tree entry the window is described by.
    fn node(&self) -> Node {
        Node::virtio_mmio(
            "block",
            fdt::MmioWindow {
                base: self.window,
                interrupt: device_line(0).0,
            },
            BLOCK_QUEUE_SIZE,
        )
    }
}

/// The network device the machine builds when `net` is set, and the window it
/// occupies.
struct NetPlan {
    /// The device itself, opened before the hypervisor is asked for anything.
    device: NetDevice<Box<dyn crate::net::Packets>>,
    /// The guest-physical base of the device's register window.
    window: u64,
    /// The device's index in the window table, which is what names its line.
    index: usize,
}

impl NetPlan {
    /// The network device the configuration asks for, or `None` when it asks
    /// for none.
    ///
    /// The provider is opened here, before the hypervisor is asked for
    /// anything, so a host without the device layer ends the machine's
    /// creation with no VM or mapping behind it. The window follows the block
    /// device's because a device table keeps its windows in ascending order.
    fn of(config: &MachineConfig, has_block: bool) -> Result<Option<Self>> {
        if !config.net {
            return Ok(None);
        }
        let device = NetDevice::open().map_err(|source| Error::Device {
            device: "net".to_owned(),
            source: Box::new(source),
        })?;
        let (window, index) = Self::placement(has_block);
        Ok(Some(NetPlan {
            device: device.erase(),
            window,
            index,
        }))
    }

    /// The window and the index the network device takes beside a block
    /// device, or without one.
    ///
    /// The device table keeps its windows in order, so a machine with a block
    /// device puts the network device behind the window after it and on the
    /// line after it.
    fn placement(has_block: bool) -> (u64, usize) {
        if has_block {
            (DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE, 1)
        } else {
            (DEVICE_WINDOW_BASE, 0)
        }
    }

    /// What the transport reports about the device behind the window.
    fn transport(&self) -> Device {
        Device {
            device_id: crate::net::DEVICE_ID,
            features: self.device.features(),
            queue_count: crate::net::QUEUE_COUNT,
            queue_size: crate::net::QUEUE_SIZE,
        }
    }

    /// The tree entry the window is described by.
    fn node(&self) -> Node {
        Node::virtio_mmio(
            "net",
            fdt::MmioWindow {
                base: self.window,
                interrupt: device_line(self.index).0,
            },
            crate::net::QUEUE_SIZE,
        )
    }
}

/// How the guest is configured.
#[derive(Clone, Debug)]
pub struct MachineConfig {
    /// The guest's RAM size in bytes.
    pub guest_ram_bytes: u64,
    /// The number of vCPUs to create.
    pub vcpu_count: u32,
    /// The kernel artifact to load.
    pub kernel_path: PathBuf,
    /// The device tree to place, or `None` to have the machine write one.
    pub fdt_path: Option<PathBuf>,
    /// One listening socket path per vhost-user device.
    pub device_sockets: Vec<PathBuf>,
    /// The guest's backing images, keyed by the device name they serve.
    pub block_images: Vec<(String, PathBuf)>,
    /// Serve one virtio-net device on the window after the block device's.
    pub net: bool,
    /// How long a stop request waits for the vCPUs to leave the guest.
    pub stop_timeout: Duration,
}

impl Default for MachineConfig {
    fn default() -> Self {
        MachineConfig {
            guest_ram_bytes: 2 << 30,
            vcpu_count: 1,
            kernel_path: PathBuf::new(),
            fdt_path: None,
            device_sockets: Vec::new(),
            block_images: Vec::new(),
            net: false,
            stop_timeout: Duration::from_secs(5),
        }
    }
}

/// How a run ended.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RunEnd {
    /// The guest powered itself off.
    PowerOff,
    /// The guest asked to restart.
    Restart,
    /// The caller asked the run to stop.
    Stopped,
    /// The guest ended without saying how.
    Failed,
}

/// A shared request that ends a run, readable without borrowing the machine.
///
/// The request ends a vCPU inside `hv_vcpu_run` at its next exit and wakes a
/// parked one at once, so a stop never waits out a park. It also wakes the run
/// that is waiting for its carriers, which is how the stop timeout starts at
/// the request rather than at the run's start.
#[derive(Clone, Debug, Default)]
pub struct StopSignal {
    stopping: Arc<AtomicBool>,
    timer: Arc<OnceLock<Arc<VirtualTimer>>>,
    ids: Arc<OnceLock<Arc<PublishedIds>>>,
    join: Arc<Mutex<Option<Arc<CarrierJoin>>>>,
}

impl StopSignal {
    /// Asks the run to end: every parked vCPU wakes, and every running one
    /// ends its exit.
    ///
    /// The request reaches the vCPUs through the identifiers their carriers
    /// publish, so the FFI's stop path, which can call nothing else, ends a
    /// guest that is inside `hv_vcpu_run`.
    pub fn request(&self) {
        self.stopping.store(true, Ordering::SeqCst);
        if let Some(timer) = self.timer.get() {
            let _ = timer.wake_all();
        }
        if let Some(ids) = self.ids.get() {
            ids.request_exit();
        }
        let join = self
            .join
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        if let Some(join) = join {
            join.wake();
        }
    }

    /// Whether the run has been asked to end.
    pub fn is_requested(&self) -> bool {
        self.stopping.load(Ordering::SeqCst)
    }

    /// Wires the timer whose waiters a request wakes.
    fn attach_timer(&self, timer: Arc<VirtualTimer>) {
        let _ = self.timer.set(timer);
    }

    /// Wires the identifiers of the vCPUs a request ends.
    fn attach_ids(&self, ids: Arc<PublishedIds>) {
        let _ = self.ids.set(ids);
    }

    /// Wires the counter of the run in progress, which a request wakes.
    fn attach_join(&self, join: Arc<CarrierJoin>) {
        *self.join.lock().unwrap_or_else(PoisonError::into_inner) = Some(join);
    }
}

/// The monitor's process-wide state for one guest.
///
/// Fields drop in declaration order: the carriers are gone before the VM that
/// carried them is released, and the RAM mapping outlives that VM. The block
/// device's guest-memory view borrows the mapping `ram` owns, so `devices` is
/// declared before `ram` and drops first.
#[derive(Debug)]
pub struct Machine {
    vm: Arc<Vm>,
    devices: Arc<Mutex<Devices>>,
    ram: GuestRam,
    gic: Arc<Mutex<Gic>>,
    kernel_gic: Option<Arc<KernelGic>>,
    timer: Arc<VirtualTimer>,
    handler: Arc<Mutex<ExitHandler>>,
    psci: Arc<Mutex<Psci>>,
    ids: Arc<PublishedIds>,
    config: MachineConfig,
    stopping: StopSignal,
}

impl Machine {
    /// Creates the VM, maps guest RAM, installs the interrupt controller and
    /// measures the virtual timer.
    ///
    /// Guest RAM is one allocation and reaches the hypervisor as one region,
    /// so every page the guest owns answers the same VM object.
    ///
    /// The configuration is checked before anything is allocated or mapped,
    /// so a refused configuration leaves no VM, no mapping and no vCPU behind.
    /// No vCPU is created here: the library binds one to the thread that
    /// creates it, so each carrier creates its own at the start of a run.
    ///
    /// The block device is opened before guest RAM is allocated, so an image
    /// the host refuses ends creation before any mapping exists.
    pub fn create(config: MachineConfig) -> Result<Self> {
        if config.vcpu_count == 0 {
            return Err(Error::InvalidConfiguration(
                "the vCPU count must be at least one".to_owned(),
            ));
        }
        if config.guest_ram_bytes == 0 {
            return Err(Error::InvalidConfiguration(
                "the guest needs at least one byte of RAM".to_owned(),
            ));
        }
        if config.vcpu_count > gic::MAX_VCPUS {
            return Err(Error::InvalidConfiguration(format!(
                "the vCPU count {} exceeds the {} a GIC serves",
                config.vcpu_count,
                gic::MAX_VCPUS
            )));
        }
        match Vm::max_vcpu_count() {
            Ok(ceiling) if config.vcpu_count > ceiling => {
                return Err(Error::InvalidConfiguration(format!(
                    "the vCPU count {} exceeds the {ceiling} this host carries",
                    config.vcpu_count
                )));
            }
            // The device backend of the pinned Hypervisor library carries no
            // `hv_vm_get_max_vcpu_count`, so its answer is no ceiling.
            Err(error) if error.is_unsupported() => {}
            Err(error) => return Err(Error::Hypervisor(error)),
            Ok(_) => {}
        }
        let block = BlockPlan::of(&config)?;
        // Whether a block device precedes the network device fixes the second
        // one's window and line. This host has no network device layer, so
        // `NetPlan::of` refuses the configuration at `NetDevice::open` before
        // it reaches the placement, and no test here can drive the argument.
        // `a_net_plan_takes_the_window_after_the_block_device_and_the_second_line`
        // pins the two answers; a host with the layer covers the wiring with a
        // `Machine::create` test that sets `net` and `block_images` together
        // and again without an image, and reads `Devices::windows` and
        // `DeviceTable::interrupt("net")` from the machine it creates.
        let net = NetPlan::of(&config, block.is_some())?;
        let ram = GuestRam::allocate(config.guest_ram_bytes).map_err(Error::Hypervisor)?;
        let devices = Self::wire_devices(block, net, &ram)?;
        let vm = Vm::create().map_err(Error::Hypervisor)?;
        let (kernel_gic, host) = kernel_gic()?;
        let gic = Gic::new(host, true, config.vcpu_count)?;
        let timer = Arc::new(VirtualTimer::measured()?);
        let regions = [GuestRamRegion {
            guest_address: GUEST_RAM_BASE,
            host_address: ram.host_address(),
            length: ram.length(),
            flags: MemoryFlags::READ | MemoryFlags::WRITE | MemoryFlags::EXECUTE,
        }];
        map_regions(&regions, |region| vm.map(region).map_err(Error::Hypervisor))?;
        let stopping = StopSignal::default();
        stopping.attach_timer(Arc::clone(&timer));
        let ids = Arc::new(PublishedIds::new(config.vcpu_count));
        stopping.attach_ids(Arc::clone(&ids));
        Ok(Machine {
            vm: Arc::new(vm),
            devices: Arc::new(Mutex::new(devices)),
            ram,
            gic: Arc::new(Mutex::new(gic)),
            kernel_gic,
            timer: Arc::clone(&timer),
            handler: Arc::new(Mutex::new(
                ExitHandler::new(config.vcpu_count).with_timer(timer),
            )),
            psci: Arc::new(Mutex::new(Psci::new(config.vcpu_count))),
            ids,
            config,
            stopping,
        })
    }

    /// The configuration this machine was built from.
    pub fn config(&self) -> &MachineConfig {
        &self.config
    }

    /// The VM the carriers create their vCPUs in.
    pub fn vm(&self) -> &Vm {
        &self.vm
    }

    /// The host allocation the guest's RAM is mapped over.
    pub fn guest_ram(&self) -> &GuestRam {
        &self.ram
    }

    /// The guest's RAM, for the loader to write before the guest starts.
    pub fn guest_ram_mut(&mut self) -> &mut GuestRam {
        &mut self.ram
    }

    /// The number of vCPUs a run creates.
    ///
    /// No [`Vcpu`] lives in the machine: the library binds a vCPU to the
    /// thread that creates it, so the value belongs to its carrier thread for
    /// its whole life.
    pub fn vcpu_count(&self) -> u32 {
        self.config.vcpu_count
    }

    /// Runs every vCPU until the guest ends.
    ///
    /// The image and the device tree are placed first, then one carrier thread
    /// per vCPU is started. Each carrier creates its own vCPU, writes the boot
    /// protocol's registers on the first one, runs the exit loop and drops the
    /// vCPU on the same thread. The first end reason a carrier reports ends
    /// every other carrier, and the carriers are joined before this returns.
    pub fn run(&mut self) -> Result<RunEnd> {
        let layout = self.load()?;
        let entries = EntryRegisters::for_layout(&layout);
        let join = Arc::new(CarrierJoin::default());
        self.stopping.attach_join(Arc::clone(&join));
        let shared = Arc::new(Shared {
            vm: Arc::clone(&self.vm),
            gic: Arc::clone(&self.gic),
            kernel_gic: self.kernel_gic.clone(),
            timer: Arc::clone(&self.timer),
            handler: Arc::clone(&self.handler),
            psci: Arc::clone(&self.psci),
            devices: Arc::clone(&self.devices),
            ids: Arc::clone(&self.ids),
            stopping: self.stopping.clone(),
            starts: Mutex::new(vec![None; self.config.vcpu_count as usize]),
            end: Mutex::new(None),
            join,
            stop_timeout: self.config.stop_timeout,
        });
        let (completion_wake, completion_wakes) = mpsc::channel::<()>();
        self.devices
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .install_completion_wake(completion_wake);
        let pump = {
            let shared = Arc::clone(&shared);
            let count = self.config.vcpu_count as usize;
            std::thread::Builder::new()
                .name("virtio-blk-pump".to_owned())
                .spawn(move || completion_pump(&shared, &completion_wakes, count))?
        };
        // The provider's interrupt descriptors are watched on their own
        // thread, because the wait blocks until a frame arrives. A host whose
        // event queue is unavailable, such as one without the device layer,
        // has no descriptor to watch and starts no thread.
        //
        // The devices lock is taken in its own statement so the guard drops
        // before the match below: the Err arm joins the pump, and the pump
        // takes this lock just after its stop check, so a guard held across
        // the join would deadlock it. The spawn-failure arm below runs after
        // this statement, so it joins without the lock.
        let net_irqs = {
            let devices = self.devices.lock().unwrap_or_else(PoisonError::into_inner);
            devices.net_irqs()
        };
        let receiver = {
            let descriptors = match net_irqs {
                Ok(descriptors) => descriptors,
                Err(error) => {
                    // The pump already runs, and its own exit needs a stop
                    // request: without one it would wait out its timeout and
                    // keep the VM and the controller alive. The error names the
                    // network device, so it is propagated as it is.
                    shared.stopping.request();
                    let _ = pump.join();
                    return Err(error);
                }
            };
            if descriptors.is_empty() {
                None
            } else {
                let receiver_shared = Arc::clone(&shared);
                let count = self.config.vcpu_count as usize;
                match std::thread::Builder::new()
                    .name("virtio-net-rx".to_owned())
                    .spawn(move || receive_events(&receiver_shared, descriptors, count))
                {
                    Ok(receiver) => Some(receiver),
                    Err(error) => {
                        // The pump already runs and would wait out its timeout
                        // between checks forever; a stop request ends it at its
                        // next check, and the join below waits for that.
                        shared.stopping.request();
                        let _ = pump.join();
                        return Err(Error::Io(error));
                    }
                }
            }
        };
        let mut carriers = Vec::with_capacity(self.config.vcpu_count as usize);
        for index in 0..self.config.vcpu_count {
            let body = Arc::clone(&shared);
            let carriers_body = move || carrier(index, entries, &body);
            match hvf_sys::thread::spawn_vcpu(index, carriers_body) {
                Ok(carrier) => carriers.push(carrier),
                Err(error) => {
                    // The carriers already started would run until the guest
                    // ends on its own, and joining them here would wait that
                    // long. A stop request ends them at their next exit.
                    shared.stopping.request();
                    for carrier in carriers {
                        let _ = carrier.join();
                    }
                    if let Some(receiver) = receiver {
                        let _ = receiver.join();
                    }
                    let _ = pump.join();
                    return Err(Error::Hypervisor(error));
                }
            }
        }
        let end = shared.wait_for_carriers(self.config.vcpu_count as usize);
        let joined = carriers
            .into_iter()
            .try_for_each(|carrier| carrier.join().map_err(Error::Hypervisor));
        if let Some(receiver) = receiver {
            let _ = receiver.join();
        }
        let _ = pump.join();
        joined?;
        Ok(end)
    }

    /// Reads the kernel, writes the image and the tree into guest memory, and
    /// answers the layout they landed at.
    fn load(&mut self) -> Result<Layout> {
        let file = std::fs::read(&self.config.kernel_path).map_err(|error| {
            Error::Load(format!("{}: {error}", self.config.kernel_path.display()))
        })?;
        let image = Image::from_elf(&file)?;
        let tree = match &self.config.fdt_path {
            Some(path) => std::fs::read(path)
                .map_err(|error| Error::DeviceTree(format!("{}: {error}", path.display())))?,
            None => {
                let model = self
                    .gic
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .model();
                let devices = self.devices.lock().unwrap_or_else(PoisonError::into_inner);
                Self::write_tree(&self.config, model, &devices)?
            }
        };
        let layout = Layout::plan(&image, GUEST_RAM_BASE, tree.len() as u64)?;
        let memory = self.ram.as_mut_slice();
        loader::copy_into(&image, &file, &layout, memory)?;
        loader::write_tree(&tree, &layout, memory)?;
        Ok(layout)
    }

    /// The tree a machine writes when the configuration names no blob, built
    /// from the device table the assembly installed, so the guest finds the
    /// devices the machine serves.
    fn write_tree(config: &MachineConfig, model: GicModel, devices: &Devices) -> Result<Vec<u8>> {
        fdt::write(&fdt::Description {
            ram_size: config.guest_ram_bytes,
            vcpu_count: config.vcpu_count,
            gic_model: model,
            boot_arguments: String::new(),
            initrd: None,
            devices: devices.table().clone(),
        })
    }

    /// The devices one block plan asks for: a plan installs its window, its
    /// device and the tree entry the guest finds it by, and an empty plan
    /// installs neither a window nor a device.
    ///
    /// The guest memory is attached here rather than by the caller, so a
    /// `Devices` this answers is ready to serve a queue: a window with no
    /// memory would answer a notify with [`crate::virtio_mmio::AccessError::MissingMemory`].
    fn wire_devices(
        block: Option<BlockPlan>,
        net: Option<NetPlan>,
        ram: &GuestRam,
    ) -> Result<Devices> {
        let mut nodes = Vec::new();
        let mut windows = Vec::new();
        if let Some(plan) = &block {
            nodes.push(plan.node());
            windows.push((plan.window, plan.transport()));
        }
        if let Some(plan) = &net {
            nodes.push(plan.node());
            windows.push((plan.window, plan.transport()));
        }
        let table = DeviceTable::new(nodes)?;
        let mut devices = Devices::new(windows);
        if let Some(plan) = block {
            devices.install_block(0, plan.device);
        }
        if let Some(plan) = net {
            devices.install_net(plan.index, plan.device);
        }
        devices.install_table(table);
        devices.attach_memory(
            ram.guest_memory(GUEST_RAM_BASE)
                .map_err(Error::Hypervisor)?,
        );
        Ok(devices)
    }

    /// Asks the run to stop, which ends each running vCPU's exit and wakes
    /// each parked one.
    pub fn stop(&self) {
        self.stopping.request();
    }

    /// A handle that ends the run without borrowing the machine.
    pub fn stop_signal(&self) -> StopSignal {
        self.stopping.clone()
    }
}

/// Installs the in-kernel GICv3 when the host carries `hv_gic_create`, and
/// answers which controller serves when it does not.
///
/// The call must run after `hv_vm_create` and before the first
/// `hv_vcpu_create`, which is why it is here and not in a carrier. A host
/// without the call gets the userspace model, decided by the answer rather
/// than by an SDK version.
fn kernel_gic() -> Result<(Option<Arc<KernelGic>>, GicHost)> {
    let mut config = match GicConfig::create() {
        Ok(config) => config,
        Err(error) if error.is_unsupported() => return Ok((None, GicHost::KernelUnavailable)),
        Err(error) => return Err(Error::Hypervisor(error)),
    };
    config
        .set_distributor_base(fdt::GICV3_DISTRIBUTOR_BASE)
        .map_err(Error::Hypervisor)?;
    config
        .set_redistributor_base(fdt::GICV3_REDISTRIBUTOR_BASE)
        .map_err(Error::Hypervisor)?;
    match KernelGic::create(config) {
        Ok(gic) => Ok((Some(Arc::new(gic)), GicHost::KernelAvailable)),
        Err(error) if error.is_unsupported() => Ok((None, GicHost::KernelUnavailable)),
        Err(error) => Err(Error::Hypervisor(error)),
    }
}

/// The identifiers the carriers publish, so a stop request reaches a vCPU
/// whose carrier is inside `hv_vcpu_run`.
#[derive(Debug)]
struct PublishedIds(Mutex<Vec<Option<VcpuId>>>);

impl Default for PublishedIds {
    fn default() -> Self {
        PublishedIds::new(0)
    }
}

impl PublishedIds {
    /// The table a machine of `vcpu_count` vCPUs publishes into, one slot per
    /// vCPU.
    fn new(vcpu_count: u32) -> Self {
        PublishedIds(Mutex::new(vec![None; vcpu_count as usize]))
    }

    /// Records the identifier of the vCPU carrier `index` created.
    fn publish(&self, index: u32, id: VcpuId) {
        let mut ids = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let slot = index as usize;
        if slot >= ids.len() {
            ids.resize(slot + 1, None);
        }
        ids[slot] = Some(id);
    }

    /// Forgets the identifier of a carrier that is about to drop its vCPU.
    fn retract(&self, index: u32) {
        let mut ids = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(slot) = ids.get_mut(index as usize) {
            *slot = None;
        }
    }

    /// Ends the run of every vCPU whose carrier published an identifier.
    ///
    /// The guard is held across every call. A carrier retracts its identifier
    /// before it drops the vCPU, and `retract` needs this guard, so an
    /// identifier still in the table is live at its call. The cost is one
    /// `hv_vcpus_exit` per published vCPU while carriers wait for the same
    /// lock; the call only marks the exit pending.
    fn request_exit(&self) {
        let ids = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        for id in ids.iter().flatten() {
            let _ = id.request_exit();
        }
    }
}

/// The count of carriers that have returned, and the wait a run joins them by.
///
/// A stop request wakes the wait, so a run that is asked to stop starts its
/// [`MachineConfig::stop_timeout`] at the request rather than at its start.
#[derive(Debug, Default)]
struct CarrierJoin {
    finished: Mutex<usize>,
    finished_signal: Condvar,
}

impl CarrierJoin {
    /// Records that one carrier returned and wakes the run's joiner.
    fn carrier_finished(&self) {
        let mut finished = self.finished.lock().unwrap_or_else(PoisonError::into_inner);
        *finished += 1;
        self.finished_signal.notify_all();
    }

    /// Wakes the run's joiner without recording a return.
    fn wake(&self) {
        self.finished_signal.notify_all();
    }

    /// Whether every one of `count` carriers has returned.
    fn all_finished(&self, count: usize) -> bool {
        *self.finished.lock().unwrap_or_else(PoisonError::into_inner) >= count
    }

    /// Waits until every one of `count` carriers has returned, or until
    /// `stopping` is set, whichever comes first.
    fn wait_until_finished_or_stopped(&self, count: usize, stopping: &StopSignal) {
        let mut finished = self.finished.lock().unwrap_or_else(PoisonError::into_inner);
        while *finished < count && !stopping.is_requested() {
            finished = self
                .finished_signal
                .wait(finished)
                .unwrap_or_else(PoisonError::into_inner);
        }
    }

    /// Waits up to `timeout` for every one of `count` carriers to return, and
    /// answers whether they all did.
    fn wait_for(&self, count: usize, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let mut finished = self.finished.lock().unwrap_or_else(PoisonError::into_inner);
        while *finished < count {
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            let (guard, _) = self
                .finished_signal
                .wait_timeout(finished, deadline - now)
                .unwrap_or_else(PoisonError::into_inner);
            finished = guard;
        }
        true
    }
}

/// Where `PSCI_CPU_ON` starts a vCPU.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct StartRequest {
    entry: u64,
    context_id: u64,
}

/// The state every carrier of one run shares.
struct Shared {
    vm: Arc<Vm>,
    gic: Arc<Mutex<Gic>>,
    kernel_gic: Option<Arc<KernelGic>>,
    timer: Arc<VirtualTimer>,
    handler: Arc<Mutex<ExitHandler>>,
    psci: Arc<Mutex<Psci>>,
    devices: Arc<Mutex<Devices>>,
    ids: Arc<PublishedIds>,
    stopping: StopSignal,
    starts: Mutex<Vec<Option<StartRequest>>>,
    end: Mutex<Option<RunEnd>>,
    join: Arc<CarrierJoin>,
    stop_timeout: Duration,
}

impl std::fmt::Debug for Shared {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("Shared").finish_non_exhaustive()
    }
}

impl Shared {
    /// The controller the run installed, which decides how a line reaches the
    /// guest.
    fn model(&self) -> GicModel {
        self.gic
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .model()
    }

    /// Whether a carrier has reported the run's end.
    fn ended(&self) -> bool {
        self.end
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_some()
    }

    /// Whether `PSCI_CPU_ON` has asked for vCPU `index` to start.
    fn start_requested(&self, index: u32) -> bool {
        self.starts.lock().unwrap_or_else(PoisonError::into_inner)[index as usize].is_some()
    }

    /// Takes the start `PSCI_CPU_ON` left for vCPU `index`.
    fn take_start(&self, index: u32) -> Option<StartRequest> {
        self.starts.lock().unwrap_or_else(PoisonError::into_inner)[index as usize].take()
    }

    /// The number of vCPUs the run carries.
    fn vcpu_count(&self) -> u32 {
        self.starts
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .len() as u32
    }

    /// Records that `PSCI_CPU_ON` starts vCPU `index` with `request`.
    fn set_start(&self, index: u32, request: StartRequest) {
        self.starts.lock().unwrap_or_else(PoisonError::into_inner)[index as usize] = Some(request);
    }

    /// Records that a carrier returned and wakes the run's joiner.
    fn carrier_finished(&self) {
        self.join.carrier_finished();
    }

    /// Waits for the carriers to return, and reports the run's end.
    ///
    /// While nothing asks the run to end the wait has no bound, so a booting
    /// guest is never cut short. Once a stop is requested the carriers have
    /// [`MachineConfig::stop_timeout`] to leave, and a carrier still inside
    /// its run after that is ended again before the join.
    fn wait_for_carriers(&self, count: usize) -> RunEnd {
        self.join
            .wait_until_finished_or_stopped(count, &self.stopping);
        if !self.join.all_finished(count) && !self.join.wait_for(count, self.stop_timeout) {
            self.stopping.request();
            self.ids.request_exit();
        }
        let end = self.end.lock().unwrap_or_else(PoisonError::into_inner);
        match *end {
            Some(end) => end,
            None if self.stopping.is_requested() => RunEnd::Stopped,
            None => RunEnd::Failed,
        }
    }
}

/// Records `end` as the run's end, ends every carrier that has not returned,
/// and keeps the first reason reported.
fn end_with(shared: &Shared, end: RunEnd) {
    let mut slot = shared.end.lock().unwrap_or_else(PoisonError::into_inner);
    slot.get_or_insert(end);
    drop(slot);
    shared.stopping.request();
    shared.ids.request_exit();
}

/// Drains the block devices' completion reports for as long as the run needs
/// them, and raises the line of each window whose used-ring entries are
/// readable.
///
/// The worker publishes its entries and reports without waiting for a reader,
/// so this is the production consumer of every report: a report the guest has
/// not acknowledged raises the line, and one that arrives after an
/// acknowledgement raises it again. The pump waits for a report, re-checks the
/// run between waits, and returns once every carrier has returned or the run is
/// ending.
fn completion_pump(shared: &Shared, wakes: &mpsc::Receiver<()>, carriers: usize) {
    loop {
        if shared.stopping.is_requested() || shared.ended() || shared.join.all_finished(carriers) {
            return;
        }
        let _ = wakes.recv_timeout(COMPLETION_PUMP_WAIT);
        let raised = {
            let mut devices = shared
                .devices
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            devices.pump_completions()
        };
        for device in raised {
            if notify_device(shared, device).is_err() {
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
}

/// Waits on the network providers' descriptors and drains the receive queue
/// of every device a readiness belongs to.
///
/// The wait carries the pump's timeout so a stop request is seen even when the
/// provider has no frame. A readiness that delivers no frame rests for
/// [`NET_IDLE_BACKOFF`], because the level-triggered descriptor stays readable
/// until the frame that queued it is read. That sleep is unexercised on a host
/// without an event queue: `receive_events` leaves before the loop when
/// `hvf_sys::event::EventQueue::new` answers unsupported, so only
/// [`receive_backoff`]'s own test covers the decision. A host that cannot build
/// the queue or watch a descriptor leaves the thread at once; its devices then
/// serve only the notifications the guest posts.
fn receive_events(shared: &Shared, descriptors: Vec<i32>, carriers: usize) {
    let queue = match hvf_sys::event::EventQueue::new() {
        Ok(queue) => queue,
        Err(_) => return,
    };
    for fd in &descriptors {
        let watch = hvf_sys::event::Watch {
            fd: *fd,
            filter: hvf_sys::event::Filter::Read,
        };
        if queue.add(watch).is_err() {
            return;
        }
    }
    let mut ready = vec![
        hvf_sys::event::Ready {
            fd: 0,
            filter: hvf_sys::event::Filter::Read
        };
        descriptors.len()
    ];
    loop {
        if shared.stopping.is_requested() || shared.ended() || shared.join.all_finished(carriers) {
            return;
        }
        match queue.wait(&mut ready, Some(COMPLETION_PUMP_WAIT)) {
            Ok(0) => continue,
            Ok(_) => {}
            Err(_) => return,
        }
        let received = {
            let mut devices = shared
                .devices
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            devices.receive()
        };
        match received {
            Ok(served) => {
                if let Some(backoff) = receive_backoff(served) {
                    std::thread::sleep(backoff);
                }
            }
            Err(_) => {
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
}

/// The rest the receiver takes after a readiness that delivered `served`
/// frames: one backoff when it delivered none, none when it made progress.
fn receive_backoff(served: usize) -> Option<Duration> {
    (served == 0).then_some(NET_IDLE_BACKOFF)
}

/// One carrier thread's run loop.
///
/// The thread creates the vCPU itself, writes the boot protocol's registers on
/// the machine's first vCPU, publishes the identifier a stop request reaches it
/// by, runs the loop and drops the vCPU before it returns.
fn carrier(index: u32, entries: EntryRegisters, shared: &Shared) {
    let mut vcpu = match shared.vm.create_vcpu(index) {
        Ok(vcpu) => vcpu,
        Err(_) => {
            end_with(shared, RunEnd::Failed);
            shared.carrier_finished();
            return;
        }
    };
    if index == 0 && !write_entry_registers(&vcpu, entries) {
        end_with(shared, RunEnd::Failed);
        shared.carrier_finished();
        return;
    }
    shared.ids.publish(index, vcpu.id());
    run_carrier(index, &mut vcpu, shared);
    shared.ids.retract(index);
    shared.carrier_finished();
    drop(vcpu);
}

/// Writes the registers the boot protocol sets on the machine's first vCPU.
fn write_entry_registers(vcpu: &Vcpu, entries: EntryRegisters) -> bool {
    [
        (Register::Pc, entries.pc),
        (Register::X(0), entries.x0),
        (Register::X(1), entries.x1),
        (Register::X(2), entries.x2),
        (Register::X(3), entries.x3),
        (Register::Pstate, entries.pstate),
    ]
    .iter()
    .all(|(register, value)| vcpu.set_register(*register, *value).is_ok())
}

/// The exit loop of one carrier, from its first entry to its return.
///
/// A vCPU the machine did not boot runs only after `PSCI_CPU_ON` starts it, and
/// returns to that wait after `PSCI_CPU_OFF` powers it down.
fn run_carrier(index: u32, vcpu: &mut Vcpu, shared: &Shared) {
    let model = shared.model();
    let userspace = model != GicModel::KernelV3;
    let mut delivery = TimerDelivery::new();
    let mut started = index == 0;
    loop {
        if shared.stopping.is_requested() || shared.ended() {
            return;
        }
        if !started {
            park_until_started(index, vcpu, shared);
            if shared.stopping.is_requested() || shared.ended() {
                return;
            }
            match shared.take_start(index) {
                Some(start) => {
                    let written = vcpu.set_register(Register::Pc, start.entry).is_ok()
                        && vcpu.set_register(Register::X(0), start.context_id).is_ok();
                    if !written {
                        end_with(shared, RunEnd::Failed);
                        return;
                    }
                    started = true;
                }
                None => continue,
            }
        }
        if userspace {
            // One claim covers every queue that asserted before it; a line
            // asserted after the claim clears the record again and is
            // delivered on the next run.
            let line = shared
                .gic
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .claim_injection(index);
            let waiting = shared
                .handler
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .enter(index);
            if waiting || line.is_some() {
                if let Some(line) = line {
                    if inject(vcpu, shared, model, line).is_err() {
                        record_exit(index, shared);
                        end_with(shared, RunEnd::Failed);
                        return;
                    }
                }
            }
            if delivery.ensure_masked(vcpu).is_err() {
                record_exit(index, shared);
                end_with(shared, RunEnd::Failed);
                return;
            }
        } else {
            shared
                .handler
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .enter(index);
        }
        if vcpu.run().is_err() {
            record_exit(index, shared);
            end_with(shared, RunEnd::Failed);
            return;
        }
        let exit = vcpu.exit();
        record_exit(index, shared);
        let class = ExitClass::of(&exit);
        if class == ExitClass::Canceled {
            continue;
        }
        if userspace && class == ExitClass::DataAbort {
            match serve_gic_window(index, vcpu, shared) {
                GicAccess::Served => continue,
                GicAccess::Unmapped => {}
                GicAccess::Failed => {
                    end_with(shared, RunEnd::Failed);
                    return;
                }
            }
        }
        if userspace {
            let line = TimerLineFor {
                gic: &shared.gic,
                kernel_gic: shared.kernel_gic.as_deref(),
                index,
            };
            if delivery
                .on_exit(class == ExitClass::VirtualTimer, vcpu, vcpu, &line)
                .is_err()
            {
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
        match handle_exit(index, vcpu, shared, &exit) {
            Ok(ExitAction::Resume) => {}
            Ok(ExitAction::Park { wait }) => park(index, vcpu, shared, fallback(wait)),
            Ok(ExitAction::Off) => started = false,
            Ok(ExitAction::Notify { device }) => {
                if notify_device(shared, device).is_err() {
                    end_with(shared, RunEnd::Failed);
                    return;
                }
            }
            Ok(ExitAction::Lower { device }) => {
                if lower_device(shared, device).is_err() {
                    end_with(shared, RunEnd::Failed);
                    return;
                }
            }
            Ok(ExitAction::Start {
                mpidr,
                entry,
                context_id,
            }) => {
                let target = (mpidr & 0xff) as u32;
                if target >= shared.vcpu_count() {
                    end_with(shared, RunEnd::Failed);
                    return;
                }
                shared.set_start(target, StartRequest { entry, context_id });
                let _ = shared.timer.wake_all();
            }
            Ok(ExitAction::End(end)) => {
                end_with(shared, end);
                return;
            }
            Err(_) => {
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
}

/// Records that the vCPU of carrier `index` has returned from its run.
fn record_exit(index: u32, shared: &Shared) {
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .exited(index);
}

/// Carries out the exit vCPU `index` returned with, against the machine state.
///
/// Every lock is taken in one order, `handler` then `psci`, `devices` and
/// `gic`, and no other path takes two of them, so no carrier can deadlock
/// against another.
fn handle_exit(
    index: u32,
    vcpu: &mut Vcpu,
    shared: &Shared,
    exit: &VcpuExit,
) -> std::result::Result<ExitAction, ExitFault> {
    let handler = shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    let mut psci = shared.psci.lock().unwrap_or_else(PoisonError::into_inner);
    let mut devices = shared
        .devices
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    let mut gic = shared.gic.lock().unwrap_or_else(PoisonError::into_inner);
    let mut host = GicRegisterHost::new(&mut gic, index);
    let mut system = System::new(&mut psci, &mut devices, &mut host);
    handler.handle(index, exit, vcpu, &mut system)
}

/// Whether a line is recorded for the vCPU at `index`, which is the second
/// reason a park ends.
///
/// The GIC lock is taken under the timer's condition mutex, and no path takes
/// the two in the other order, so a notification that asserts the line before
/// it broadcasts is visible to the predicate the broadcast re-runs.
fn line_waiting(gic: &Mutex<Gic>, index: u32) -> bool {
    gic.lock()
        .unwrap_or_else(PoisonError::into_inner)
        .deliverable(index)
}

/// Whether a park's wait may end: the run ended, a stop was requested, or a
/// line is recorded for the vCPU.
///
/// This is the predicate `park` installs on the timer; a test drives it with a
/// masked timer, because `park` itself needs a live `Vcpu` as the timer
/// source.
fn wake_requested(stopping: &StopSignal, ended: bool, gic: &Mutex<Gic>, index: u32) -> bool {
    ended || stopping.is_requested() || line_waiting(gic, index)
}

/// Parks a vCPU for the wait its exit handler decided, and wakes it again.
///
/// A host whose timer registers cannot be read cannot block on them; the wait
/// then falls back to the bound the handler computed, so the loop stays
/// responsive to a line and to a stop request without spinning.
fn park(index: u32, vcpu: &mut Vcpu, shared: &Shared, fallback: Duration) {
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .park(index);
    if !shared.stopping.is_requested() && !shared.ended() {
        // A device notification records a pending line before it broadcasts,
        // so the predicate answers that line too and the broadcast ends the
        // wait. A stop request is the other reason to leave the park.
        let ready = || wake_requested(&shared.stopping, shared.ended(), &shared.gic, index);
        let waited = shared.timer.wait(&*vcpu, &ready);
        match waited {
            Ok(_) => {}
            Err(error) if error.is_unsupported() => std::thread::sleep(fallback),
            Err(_) => {
                shared
                    .handler
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .wake(index);
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .wake(index);
}

/// Parks a vCPU that has not been started, until `PSCI_CPU_ON` names it or the
/// run ends.
fn park_until_started(index: u32, vcpu: &Vcpu, shared: &Shared) {
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .park(index);
    if !shared.stopping.is_requested() && !shared.ended() && !shared.start_requested(index) {
        let waited = shared.timer.wait(vcpu, &|| {
            shared.stopping.is_requested() || shared.ended() || shared.start_requested(index)
        });
        match waited {
            Ok(_) => {}
            Err(error) if error.is_unsupported() => {
                std::thread::sleep(fallback(Park::Bounded(UNARMED_TIMER_PARK)))
            }
            Err(_) => {
                shared
                    .handler
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .wake(index);
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .wake(index);
}

/// How long a park waits when the host's timer registers cannot be read.
fn fallback(wait: Park) -> Duration {
    match wait {
        Park::Wait(duration) | Park::Bounded(duration) => duration,
        Park::Spin(_) => Duration::from_micros(50),
        Park::Indefinite => UNARMED_TIMER_PARK,
    }
}

/// How a data abort against the interrupt controller's window was answered.
enum GicAccess {
    /// The controller window covered the access and the guest resumes.
    Served,
    /// The address is outside every window of this model.
    Unmapped,
    /// The access could not be carried out.
    Failed,
}

/// Serves a data abort inside the interrupt controller's own window.
///
/// The controller's windows are the monitor's own, so they are decoded before
/// the device windows see the same data abort.
fn serve_gic_window(index: u32, vcpu: &mut Vcpu, shared: &Shared) -> GicAccess {
    let exit = vcpu.exit();
    let syndrome = exit.exception.syndrome;
    if !data_abort_has_syndrome(syndrome) || data_abort_is_cache_maintenance(syndrome) {
        return GicAccess::Unmapped;
    }
    let address = exit.exception.physical_address;
    let width = data_abort_width(syndrome);
    let target = data_abort_register(syndrome);
    let mut gic = shared.gic.lock().unwrap_or_else(PoisonError::into_inner);
    let read = if data_abort_is_write(syndrome) {
        let value = if target == 31 {
            0
        } else {
            match vcpu.get_register(Register::X(target)) {
                Ok(value) => value,
                Err(_) => return GicAccess::Failed,
            }
        };
        match gic.mmio_write(index, address, width, value) {
            Ok(()) => None,
            Err(MmioError::Unmapped) | Err(MmioError::Width { .. }) => return GicAccess::Unmapped,
            Err(MmioError::NoSuchVcpu(_)) => return GicAccess::Failed,
        }
    } else {
        match gic.mmio_read(index, address, width) {
            Ok(value) => Some(value),
            Err(MmioError::Unmapped) | Err(MmioError::Width { .. }) => return GicAccess::Unmapped,
            Err(MmioError::NoSuchVcpu(_)) => return GicAccess::Failed,
        }
    };
    drop(gic);
    if let Some(value) = read {
        if target != 31 && vcpu.set_register(Register::X(target), value).is_err() {
            return GicAccess::Failed;
        }
    }
    let pc = match vcpu.get_register(Register::Pc) {
        Ok(pc) => pc,
        Err(_) => return GicAccess::Failed,
    };
    if vcpu.set_register(Register::Pc, pc.wrapping_add(4)).is_err() {
        return GicAccess::Failed;
    }
    GicAccess::Served
}

/// Delivers one line to the vCPU before its run: an SPI through the in-kernel
/// controller, or the virtual interrupt bit of the userspace model.
///
/// The caller claimed the line with [`Gic::claim_injection`], so a
/// notification that arrives from here on is recorded again and injected on
/// the next run rather than folded into this one.
fn inject(
    vcpu: &Vcpu,
    shared: &Shared,
    model: GicModel,
    line: SpiLine,
) -> std::result::Result<(), ()> {
    match model {
        GicModel::KernelV3 => {
            let kernel = shared.kernel_gic.as_deref().ok_or(())?;
            kernel.set_spi(line.0, true).map_err(|_| ())
        }
        GicModel::UserspaceV3 | GicModel::UserspaceV2 => vcpu
            .set_pending_interrupt(InterruptType::Irq)
            .map_err(|_| ()),
    }
}

/// Delivers a device's used-ring notification as the SPI its window states.
///
/// The in-kernel controller raises the line itself; the userspace model
/// records it in the redistributor's pending set and wakes every carrier, so
/// the vCPU the line is routed to claims it before its next run. One
/// assertion covers every queue of the device that notified since the last
/// run, which is what J4 asks for.
fn notify_device(shared: &Shared, device: usize) -> std::result::Result<(), ()> {
    let line = device_line(device);
    match shared.kernel_gic.as_deref() {
        Some(kernel) => kernel.set_spi(line.0, true).map_err(|_| ()),
        None => {
            shared
                .gic
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .assert_line(line);
            // A parked carrier must re-check its claim, and one inside
            // `hv_vcpu_run` must leave so the loop reaches the claim at all.
            let _ = shared.timer.wake_all();
            shared.ids.request_exit();
            Ok(())
        }
    }
}

/// Lowers a device's line once the guest has handled the last status bit it
/// raised.
fn lower_device(shared: &Shared, device: usize) -> std::result::Result<(), ()> {
    let line = device_line(device);
    match shared.kernel_gic.as_deref() {
        Some(kernel) => kernel.set_spi(line.0, false).map_err(|_| ()),
        None => {
            shared
                .gic
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .deassert_line(line);
            Ok(())
        }
    }
}

/// The SPI the machine's device table gives the device at `device`.
///
/// The table numbers devices in window order and starts their interrupts at
/// [`fdt::FIRST_SPI`], so the nth device's line is `FIRST_SPI + n`. The same
/// number must be the `interrupt` of that device's window in the tree, which
/// is what the guest programs into its distributor.
fn device_line(device: usize) -> SpiLine {
    SpiLine(fdt::FIRST_SPI + device as u32)
}

/// The virtual timer's line as the controller the run installed takes it.
struct TimerLineFor<'a> {
    gic: &'a Mutex<Gic>,
    kernel_gic: Option<&'a KernelGic>,
    index: u32,
}

impl TimerLine for TimerLineFor<'_> {
    fn set_timer_line(&self, asserted: bool) -> Result<()> {
        match self.kernel_gic {
            Some(kernel) => kernel
                .set_spi(SpiLine::VIRTUAL_TIMER.0, asserted)
                .map_err(Error::Hypervisor),
            None => {
                let gic = self.gic.lock().unwrap_or_else(PoisonError::into_inner);
                if asserted {
                    gic.assert_private_line(self.index, SpiLine::VIRTUAL_TIMER);
                } else {
                    gic.deassert_private_line(self.index, SpiLine::VIRTUAL_TIMER);
                }
                Ok(())
            }
        }
    }
}

/// Maps each region through `map`, one call per region.
///
/// A guest with several discontiguous regions needs one call each, and every
/// region of the set-memory-table command goes through the same path, so the
/// two ranges a caller compares are the ones the hypervisor was given.
fn map_regions<F>(regions: &[GuestRamRegion], mut map: F) -> Result<()>
where
    F: FnMut(GuestRamRegion) -> Result<()>,
{
    for region in regions {
        map(*region)?;
    }
    Ok(())
}

/// The guest ranges a layout leaves for zeroing.
///
/// A segment contributes the part of its loaded image that the file does not
/// fill, which is the `.bss` it declares in its headers. The loader writes the
/// file's bytes and leaves the rest as the allocation left it, so these are
/// the ranges a caller may report rather than write.
#[cfg(test)]
pub fn zeroing_ranges(layout: &Layout) -> Vec<std::ops::Range<u64>> {
    layout
        .placements
        .iter()
        .filter(|placement| placement.zero_size > 0)
        .map(|placement| {
            let start = placement.guest_address + placement.copy_size;
            start..start + placement.zero_size
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use hvf_sys::HvError;

    use super::*;
    use crate::fdt::Node;
    use crate::loader::{IMAGE_ALIGNMENT, Segment};
    use crate::vtimer::{CNTV_CTL_IMASK, TimerRegisters, TimerSource, Wake};

    /// A network provider the test drives without the device layer.
    #[derive(Clone, Debug, Default)]
    struct TestPackets {
        state: std::sync::Arc<Mutex<PacketState>>,
    }

    #[derive(Debug, Default)]
    struct PacketState {
        pending: Vec<Vec<u8>>,
    }

    impl crate::net::Packets for TestPackets {
        fn open(&self) -> Result<(net_sys::MacAddress, u32)> {
            Ok((net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]), 1500))
        }

        fn irq_fd(&self) -> Result<i32> {
            Ok(9)
        }

        fn read(&self, buffer: &mut [u8]) -> Result<usize> {
            let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            if state.pending.is_empty() {
                return Ok(0);
            }
            let frame = state.pending.remove(0);
            let length = frame.len().min(buffer.len());
            buffer[..length].copy_from_slice(&frame[..length]);
            Ok(length)
        }

        fn write(&self, _frame: &[u8]) -> Result<()> {
            Ok(())
        }
    }

    #[test]
    fn a_configuration_with_no_vcpu_is_refused_before_anything_is_created() {
        let error = Machine::create(MachineConfig {
            vcpu_count: 0,
            ..MachineConfig::default()
        })
        .expect_err("a machine needs a vCPU");
        assert!(matches!(error, Error::InvalidConfiguration(_)));
    }

    #[test]
    fn a_configuration_with_no_guest_ram_is_refused_before_anything_is_created() {
        let error = Machine::create(MachineConfig {
            guest_ram_bytes: 0,
            ..MachineConfig::default()
        })
        .expect_err("a machine needs RAM");
        assert!(matches!(error, Error::InvalidConfiguration(_)));
    }

    #[test]
    fn a_zeroed_range_is_the_tail_of_a_segment_its_file_does_not_fill() {
        // This pins the range formula only. `loader::copy_into` writes the
        // same tail, and its own tests assert what it writes.
        let image = Image::new(
            vec![
                Segment {
                    offset: 0,
                    physical_address: 0,
                    virtual_address: 0,
                    file_size: 0x2000,
                    memory_size: 0x2000,
                },
                Segment {
                    offset: 0x2000,
                    physical_address: 0x2000,
                    virtual_address: 0x2000,
                    file_size: 0x1000,
                    memory_size: 0x3000,
                },
            ],
            IMAGE_ALIGNMENT,
        )
        .expect("the image describes a kernel");
        let layout = Layout::plan(&image, IMAGE_ALIGNMENT, 0x1000).expect("the image is placeable");
        let ranges = zeroing_ranges(&layout);
        let zeroed: u64 = image.segments().iter().map(Segment::zeroed_size).sum();
        assert_eq!(
            ranges,
            vec![IMAGE_ALIGNMENT + 0x3000..IMAGE_ALIGNMENT + 0x5000]
        );
        assert_eq!(
            ranges
                .iter()
                .map(|range| range.end - range.start)
                .sum::<u64>(),
            zeroed
        );
    }

    #[test]
    fn a_segment_whose_file_fills_it_contributes_no_zeroed_range() {
        let image = Image::new(
            vec![Segment {
                offset: 0,
                physical_address: 0,
                virtual_address: 0,
                file_size: 0x1000,
                memory_size: 0x1000,
            }],
            IMAGE_ALIGNMENT,
        )
        .expect("the image describes a kernel");
        let layout = Layout::plan(&image, IMAGE_ALIGNMENT, 0x1000).expect("the image is placeable");
        assert!(zeroing_ranges(&layout).is_empty());
    }

    #[test]
    fn each_contiguous_region_reaches_the_mapping_call_once() {
        // The mapping call is the closure below. Counting the regions it
        // receives says nothing about `hv_vm_map`, whose real call count is
        // observable only through a counter in `Vm::map`.
        let regions = [
            GuestRamRegion {
                guest_address: 0,
                host_address: std::ptr::null_mut(),
                length: 0x4000,
                flags: MemoryFlags::READ | MemoryFlags::WRITE,
            },
            GuestRamRegion {
                guest_address: 0x1_0000,
                host_address: std::ptr::null_mut(),
                length: 0x8000,
                flags: MemoryFlags::READ | MemoryFlags::WRITE,
            },
        ];
        let mut mapped = Vec::new();
        map_regions(&regions, |region| {
            mapped.push((region.guest_address, region.length));
            Ok(())
        })
        .expect("every region is mapped");
        assert_eq!(mapped, vec![(0, 0x4000), (0x1_0000, 0x8000)]);
    }

    #[test]
    fn every_index_of_a_sized_table_accepts_a_publish() {
        // `Machine::create` cannot be reached on a host with no hypervisor, so
        // this drives the table the run publishes into directly. The last
        // index is the one an empty table panicked on.
        let ids = PublishedIds::new(4);
        for index in 0..4 {
            ids.publish(index, VcpuId::for_test());
        }
        assert_eq!(
            ids.0
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .iter()
                .filter(|slot| slot.is_some())
                .count(),
            4
        );
        ids.retract(3);
        assert!(
            ids.0.lock().unwrap_or_else(PoisonError::into_inner)[3].is_none(),
            "a retracted identifier is forgotten"
        );
        // A request reaches every identifier still published, and none of the
        // retracted ones.
        ids.request_exit();
        assert!(
            ids.0.lock().unwrap_or_else(PoisonError::into_inner)[0].is_some(),
            "a publish before the request stays published"
        );
    }

    #[test]
    fn a_publish_past_the_table_grows_it_instead_of_panicking() {
        let ids = PublishedIds::new(1);
        ids.publish(0, VcpuId::for_test());
        ids.publish(3, VcpuId::for_test());
        assert_eq!(
            ids.0.lock().unwrap_or_else(PoisonError::into_inner).len(),
            4,
            "the table reaches the published index"
        );
    }

    #[test]
    fn each_device_window_states_its_own_interrupt() {
        assert_eq!(device_line(0), SpiLine(fdt::FIRST_SPI));
        assert_eq!(device_line(3), SpiLine(fdt::FIRST_SPI + 3));
    }

    #[test]
    fn a_machine_assembly_wires_the_block_window_and_serves_a_notify() {
        // `Machine::create` cannot reach its own assembly on a host with no
        // hypervisor, so this drives `wire_devices` with the plan the
        // configuration produces. A window, a device, a tree entry or a
        // memory view that the assembly stops installing fails here, as does
        // an assembly whose window serves no notification.
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("root.img");
        std::fs::write(&path, vec![0_u8; 4 << 20]).expect("the image");
        let plan = BlockPlan::of(&MachineConfig {
            block_images: vec![("root".to_owned(), path)],
            ..MachineConfig::default()
        })
        .expect("the plan is built")
        .expect("the configuration names an image");
        let ram = GuestRam::allocate(16 << 20).expect("guest RAM is allocated");
        let mut devices =
            Machine::wire_devices(Some(plan), None, &ram).expect("the devices are wired");

        assert_eq!(devices.windows(), [DEVICE_WINDOW_BASE]);
        assert_eq!(
            devices.table().interrupt("block"),
            Some(device_line(0).0),
            "the tree names the line the run loop raises"
        );

        let memory = ram
            .guest_memory(GUEST_RAM_BASE)
            .expect("the guest memory view");
        let layout = block::QueueLayout {
            descriptor: GUEST_RAM_BASE + 0x1_0000,
            driver: GUEST_RAM_BASE + 0x2_0000,
            device: GUEST_RAM_BASE + 0x3_0000,
            size: 8,
        };
        let header = block::RequestHeader {
            request_type: block::RequestType::Flush,
            sector: 0,
        };
        let chain = [
            block::Descriptor {
                address: GUEST_RAM_BASE + 0x10_0000,
                length: block::RequestHeader::SIZE as u32,
                flags: block::DESCRIPTOR_NEXT,
                next: 1,
            },
            block::Descriptor {
                address: GUEST_RAM_BASE + 0x11_0000,
                length: 1,
                flags: block::DESCRIPTOR_WRITE,
                next: 0,
            },
        ];
        vm_memory::Bytes::write(
            &memory,
            &header.encode(),
            vm_memory::GuestAddress(chain[0].address),
        )
        .expect("the request header");
        for (index, descriptor) in chain.iter().enumerate() {
            vm_memory::Bytes::write(
                &memory,
                &descriptor.encode(),
                vm_memory::GuestAddress(
                    layout.descriptor + index as u64 * block::Descriptor::SIZE as u64,
                ),
            )
            .expect("the descriptor");
        }
        vm_memory::Bytes::write(
            &memory,
            &1_u16.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        vm_memory::Bytes::write(
            &memory,
            &0_u16.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 4),
        )
        .expect("the available ring");

        for (offset, value) in [
            (0x030, 0),
            (0x038, u32::from(layout.size)),
            (0x080, layout.descriptor as u32),
            (0x084, (layout.descriptor >> 32) as u32),
            (0x090, layout.driver as u32),
            (0x094, (layout.driver >> 32) as u32),
            (0x0a0, layout.device as u32),
            (0x0a4, (layout.device >> 32) as u32),
            (0x044, 1),
            (0x070, crate::virtio_mmio::STATUS_DRIVER_OK),
        ] {
            devices
                .store(DEVICE_WINDOW_BASE + offset, 4, value)
                .expect("the driver startup store");
        }
        let served = devices
            .store(DEVICE_WINDOW_BASE + 0x050, 4, 0)
            .expect("the notify is served");
        assert_eq!(
            served.completion,
            crate::virtio_mmio::Completion::Handed { queue: 0 },
            "the device took the notification"
        );
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .interrupt_status(),
            0,
            "the line waits for the entry"
        );

        // The worker publishes the entry behind the store, so the test waits
        // for it in guest memory, with a deadline.
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut used = [0_u8; 2];
        loop {
            vm_memory::Bytes::read(
                &memory,
                &mut used,
                vm_memory::GuestAddress(layout.device + 2),
            )
            .expect("the used index");
            if u16::from_le_bytes(used) == 1 {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "the worker did not publish a used entry within ten seconds"
            );
            std::thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(
            devices.pump_completions(),
            [0],
            "the pump answers the window whose entry is readable"
        );
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .interrupt_status(),
            crate::virtio_mmio::INTERRUPT_USED_RING
        );
    }

    #[test]
    fn a_written_tree_names_the_block_window_and_its_line() {
        // `Machine::load` writes the tree through `write_tree` from the
        // devices the assembly installed, and `load` has no caller a test can
        // reach. This drives the same helper with the same devices, so a tree
        // built from any other table, or one that moves the window or the
        // line, fails here.
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("root.img");
        std::fs::write(&path, vec![0_u8; 1 << 20]).expect("the image");
        let config = MachineConfig {
            block_images: vec![("root".to_owned(), path)],
            ..MachineConfig::default()
        };
        let plan = BlockPlan::of(&config)
            .expect("the plan is built")
            .expect("the configuration names an image");
        let ram = GuestRam::allocate(16 << 20).expect("guest RAM is allocated");
        let devices = Machine::wire_devices(Some(plan), None, &ram).expect("the devices are wired");

        let tree = Machine::write_tree(&config, GicModel::UserspaceV3, &devices)
            .expect("the tree is written");
        let properties = node_properties(&tree, "virtio_mmio@a000000");
        let payload = |name: &str| {
            properties
                .iter()
                .find(|(property, _)| property == name)
                .map(|(_, payload)| payload.as_slice())
                .unwrap_or_else(|| panic!("the node carries {name}"))
        };
        assert_eq!(payload("compatible"), b"virtio,mmio\0");
        let mut register = Vec::new();
        register.extend_from_slice(&DEVICE_WINDOW_BASE.to_be_bytes());
        register.extend_from_slice(&crate::virtio_mmio::WINDOW_SIZE.to_be_bytes());
        assert_eq!(payload("reg"), register, "the window's base and size");
        let mut interrupts = Vec::new();
        for cell in [
            0,
            device_line(0).0 - fdt::FIRST_SPI,
            fdt::MMIO_INTERRUPT_FLAGS,
        ] {
            interrupts.extend_from_slice(&cell.to_be_bytes());
        }
        assert_eq!(
            payload("interrupts"),
            interrupts,
            "the block line as the binding names it"
        );
    }

    /// The properties of the named node in a written tree, read back from the
    /// blob's structure block as `(name, payload)` pairs.
    fn node_properties(blob: &[u8], wanted: &str) -> Vec<(String, Vec<u8>)> {
        const BEGIN_NODE: u32 = 1;
        const END_NODE: u32 = 2;
        const PROP: u32 = 3;

        fn word(blob: &[u8], offset: usize) -> u32 {
            u32::from_be_bytes(blob[offset..offset + 4].try_into().expect("a whole word"))
        }

        let strings = word(blob, 12) as usize;
        let name = blob
            .windows(wanted.len())
            .position(|window| window == wanted.as_bytes())
            .expect("the blob carries the node name");
        assert_eq!(
            word(blob, name - 4),
            BEGIN_NODE,
            "the name is a node's, not a copy inside a property"
        );
        let mut offset = (name + wanted.len() + 4) & !3;
        let mut properties = Vec::new();
        loop {
            match word(blob, offset) {
                END_NODE => break,
                PROP => {
                    let length = word(blob, offset + 4) as usize;
                    let name_offset = strings + word(blob, offset + 8) as usize;
                    let name = &blob[name_offset..];
                    let name = &name[..name.iter().position(|byte| *byte == 0).expect("a name")];
                    let payload = offset + 12;
                    properties.push((
                        String::from_utf8(name.to_vec()).expect("a property name"),
                        blob[payload..payload + length].to_vec(),
                    ));
                    offset = (payload + length + 3) & !3;
                }
                _ => panic!("a device node holds only properties"),
            }
        }
        properties
    }

    #[test]
    fn a_device_table_entry_and_the_run_loop_agree_on_the_line() {
        // The tree builder refuses a window whose interrupt is outside the SPI
        // range, and the run loop derives the same number from the device
        // index, so a window built with `device_line` is one the tree accepts.
        assert!(
            DeviceTable::new(vec![Node::virtio_mmio(
                "block",
                fdt::MmioWindow {
                    base: 0x0a00_0000,
                    interrupt: device_line(0).0,
                },
                256,
            )])
            .is_ok()
        );
    }

    #[test]
    fn a_recorded_line_ends_a_park_waiting_on_a_masked_timer() {
        // `park` needs a live `Vcpu` as its timer source, which this host
        // cannot create, so this drives the predicate `park` installs: a
        // waiter on a masked timer, which parks with no timeout, and a
        // notification that records a line and broadcasts. Dropping the line
        // read from `wake_requested` leaves the waiter asleep and the channel
        // silent.
        //
        // What this pins: the line term of the predicate composition and that
        // a recorded line ends a real `VirtualTimer::wait`. What it does not
        // pin: that `park` itself calls `wake_requested`, which needs a live
        // `Vcpu`.
        struct MaskedTimer;

        impl TimerSource for MaskedTimer {
            fn host_counter(&self) -> hvf_sys::time::Instant {
                hvf_sys::time::Instant::now()
            }

            fn vtimer_offset(&self) -> std::result::Result<u64, HvError> {
                Ok(0)
            }

            fn timer_registers(&self) -> std::result::Result<TimerRegisters, HvError> {
                Ok(TimerRegisters {
                    compare_value: 0,
                    control: CNTV_CTL_IMASK,
                })
            }
        }

        let mut gic = Gic::new(GicHost::KernelUnavailable, true, 1).expect("a userspace GICv3");
        gic.mmio_write(0, gic::DISTRIBUTOR_BASE, 4, 3)
            .expect("the distributor enable");
        gic.mmio_write(
            0,
            gic::DISTRIBUTOR_BASE + 0x100 + u64::from(fdt::FIRST_SPI / 32) * 4,
            4,
            u64::from(1u32 << (fdt::FIRST_SPI % 32)),
        )
        .expect("the SPI enable");
        let gic = Arc::new(Mutex::new(gic));
        let stopping = StopSignal::default();
        let timer = Arc::new(
            VirtualTimer::new(
                hvf_sys::time::Timebase::read().expect("the host has a clock"),
                hvf_sys::time::ParkCost::new(hvf_sys::time::Ticks::new(10_000)),
            )
            .expect("a condition"),
        );

        let (sender, receiver) = std::sync::mpsc::channel();
        let friend = std::thread::spawn({
            let gic = Arc::clone(&gic);
            let timer = Arc::clone(&timer);
            let stopping = stopping.clone();
            move || {
                let wake = timer.wait(&MaskedTimer, &|| wake_requested(&stopping, false, &gic, 0));
                sender
                    .send(matches!(wake, Ok(Wake::Woken)))
                    .expect("the test is listening");
            }
        });

        let deadline = Instant::now() + Duration::from_secs(2);
        while timer.round_trips() == 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(
            timer.round_trips() > 0,
            "the waiter never reached the condition"
        );
        gic.lock()
            .unwrap_or_else(PoisonError::into_inner)
            .assert_line(SpiLine(fdt::FIRST_SPI));
        timer.wake_all().expect("the broadcast");

        let woken = receiver
            .recv_timeout(Duration::from_secs(2))
            .expect("a recorded line ends the wait");
        assert!(woken, "the wait ended because the line was recorded");
        friend.join().expect("the waiting thread");
    }

    #[test]
    fn a_mapping_is_not_attempted_when_the_hypervisor_is_absent() {
        let error = Machine::create(MachineConfig {
            guest_ram_bytes: 16 << 20,
            ..MachineConfig::default()
        })
        .expect_err("this host carries no hypervisor");
        assert!(matches!(
            error,
            Error::Hypervisor(HvError::Unsupported { .. })
        ));
    }

    #[test]
    fn the_configured_images_become_one_block_window_on_the_first_line() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let root = directory.path().join("root.img");
        let data = directory.path().join("data.img");
        std::fs::write(&root, vec![0_u8; 1 << 20]).expect("the root image");
        std::fs::write(&data, vec![0_u8; 1 << 20]).expect("the data image");
        let plan = BlockPlan::of(&MachineConfig {
            block_images: vec![("root".to_owned(), root), ("data".to_owned(), data)],
            ..MachineConfig::default()
        })
        .expect("the images open")
        .expect("the configuration names images");
        assert_eq!(plan.window, DEVICE_WINDOW_BASE);
        // Both images reach the one device, which presents them back to back.
        assert_eq!(plan.device.images().len(), 2);
        assert_eq!(
            plan.device.config().capacity,
            (2 << 20) / block::SECTOR_SIZE,
            "the capacity covers both images"
        );
        let node = plan.node();
        assert_eq!(node.window.base, DEVICE_WINDOW_BASE);
        assert_eq!(node.window.interrupt, device_line(0).0);
        assert_eq!(node.queue_size, BLOCK_QUEUE_SIZE);
        // The transport reports the block device type and the bits the device
        // offers, which is what the guest negotiates against.
        let transport = plan.transport();
        assert_eq!(transport.device_id, block::DEVICE_ID);
        assert_eq!(transport.features, plan.device.features());
        assert_eq!(transport.queue_count, 1);
        assert_eq!(transport.queue_size, BLOCK_QUEUE_SIZE);
    }

    #[test]
    fn a_net_plan_takes_the_window_after_the_block_device_and_the_second_line() {
        // The device table keeps its windows in ascending order, so a machine
        // with both devices puts the network device behind the second window
        // and on the second line. Neither answer is the block device's.
        assert_eq!(
            NetPlan::placement(true),
            (DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE, 1)
        );
        assert_eq!(device_line(1), SpiLine(fdt::FIRST_SPI + 1));
        // With no block device it takes the first window and the first line.
        assert_eq!(NetPlan::placement(false), (DEVICE_WINDOW_BASE, 0));
        assert_eq!(device_line(0), SpiLine(fdt::FIRST_SPI));
    }

    #[test]
    fn a_net_plan_reports_the_network_devices_own_transport() {
        let plan = NetPlan {
            device: NetDevice::with_config(
                TestPackets::default(),
                crate::net::Config {
                    mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
                    status: crate::net::STATUS_LINK_UP,
                },
            )
            .erase(),
            window: DEVICE_WINDOW_BASE,
            index: 0,
        };
        let transport = plan.transport();
        assert_eq!(transport.device_id, crate::net::DEVICE_ID);
        assert_eq!(transport.queue_count, crate::net::QUEUE_COUNT);
        assert_eq!(transport.queue_size, crate::net::QUEUE_SIZE);
        assert_eq!(transport.features, plan.device.features());
        let node = plan.node();
        assert_eq!(node.name, "net");
        assert_eq!(node.window.base, DEVICE_WINDOW_BASE);
        assert_eq!(node.window.interrupt, device_line(0).0);
        assert_eq!(node.queue_size, crate::net::QUEUE_SIZE);
    }

    #[test]
    fn a_machine_without_the_net_flag_wires_no_network_device() {
        assert!(
            NetPlan::of(&MachineConfig::default(), true)
                .expect("an empty configuration is valid")
                .is_none()
        );
    }

    #[test]
    fn a_machine_with_no_block_image_wires_the_network_device_alone() {
        // The network device alone takes the first window and the first line:
        // neither the block plan's window nor its line may appear, and the
        // configuration space must answer from the installed device.
        let plan = NetPlan {
            device: NetDevice::with_config(
                TestPackets::default(),
                crate::net::Config {
                    mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
                    status: crate::net::STATUS_LINK_UP,
                },
            )
            .erase(),
            window: DEVICE_WINDOW_BASE,
            index: 0,
        };
        let ram = GuestRam::allocate(16 << 20).expect("guest RAM is allocated");
        let devices = Machine::wire_devices(None, Some(plan), &ram).expect("the devices are wired");

        assert_eq!(devices.windows(), [DEVICE_WINDOW_BASE]);
        assert_eq!(
            devices.table().interrupt("net"),
            Some(device_line(0).0),
            "the tree names the line the run loop raises"
        );
        assert_eq!(device_line(0).0, 32, "the first device sits on FIRST_SPI");
        let config = crate::net::Config {
            mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
            status: crate::net::STATUS_LINK_UP,
        };
        assert_eq!(
            devices
                .load(DEVICE_WINDOW_BASE + crate::virtio_mmio::CONFIG_OFFSET, 8)
                .expect("the net window answers its configuration space")
                .completion,
            crate::virtio_mmio::Completion::Value(u64::from_le_bytes(config.encode())),
            "the installed device answers its own configuration space"
        );
    }

    #[test]
    fn a_receiver_rests_only_after_a_readiness_that_delivered_no_frame() {
        assert_eq!(receive_backoff(0), Some(NET_IDLE_BACKOFF));
        assert_eq!(receive_backoff(1), None);
        assert_eq!(receive_backoff(3), None);
    }

    #[test]
    fn a_refused_network_device_ends_creation_before_the_hypervisor_is_asked() {
        // This host has no device layer, so opening the provider fails. The
        // failure must be the provider's, which means it happened before
        // `hv_vm_create`; a hypervisor failure here would mean the device was
        // opened after the VM.
        let error = Machine::create(MachineConfig {
            guest_ram_bytes: 16 << 20,
            net: true,
            ..MachineConfig::default()
        })
        .expect_err("this host has no network device layer");
        match error {
            Error::Device { device, .. } => assert_eq!(device, "net"),
            other => panic!("the host failure is reported as the device's: {other}"),
        }
    }

    #[test]
    fn the_network_plans_window_and_line_reach_the_written_tree() {
        // Two windows, the block device first: the tree names both in the
        // order the table holds them, and each interrupt is its own line.
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("root.img");
        std::fs::write(&path, vec![0_u8; 1 << 20]).expect("the image");
        let config = MachineConfig {
            block_images: vec![("root".to_owned(), path)],
            ..MachineConfig::default()
        };
        let block = BlockPlan::of(&config)
            .expect("the plan is built")
            .expect("the configuration names an image");
        let net = NetPlan {
            device: NetDevice::with_config(
                TestPackets::default(),
                crate::net::Config {
                    mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
                    status: crate::net::STATUS_LINK_UP,
                },
            )
            .erase(),
            window: DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE,
            index: 1,
        };
        let ram = GuestRam::allocate(16 << 20).expect("guest RAM is allocated");
        let mut devices =
            Machine::wire_devices(Some(block), Some(net), &ram).expect("the devices are wired");
        assert_eq!(
            devices.windows(),
            [
                DEVICE_WINDOW_BASE,
                DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE
            ]
        );
        assert_eq!(devices.table().interrupt("block"), Some(device_line(0).0));
        assert_eq!(devices.table().interrupt("net"), Some(device_line(1).0));
        assert_eq!(
            devices
                .load(
                    DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE + 0x008,
                    4
                )
                .expect("the net window answers its device id")
                .completion,
            crate::virtio_mmio::Completion::Value(u64::from(crate::net::DEVICE_ID))
        );
        let config = crate::net::Config {
            mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
            status: crate::net::STATUS_LINK_UP,
        };
        assert_eq!(
            devices
                .load(
                    DEVICE_WINDOW_BASE
                        + crate::virtio_mmio::WINDOW_SIZE
                        + crate::virtio_mmio::CONFIG_OFFSET,
                    8
                )
                .expect("the net window answers its configuration space")
                .completion,
            crate::virtio_mmio::Completion::Value(u64::from_le_bytes(config.encode())),
            "the installed device answers its own configuration space"
        );
        // A notify only reaches the device through the memory the wiring
        // attached, so serving one here is what the attachment buys.
        let layout = block::QueueLayout {
            descriptor: GUEST_RAM_BASE + 0x1_0000,
            driver: GUEST_RAM_BASE + 0x2_0000,
            device: GUEST_RAM_BASE + 0x3_0000,
            size: 8,
        };
        for (offset, value) in [
            (0x030, crate::net::RX_QUEUE),
            (0x038, u32::from(layout.size)),
            (0x080, (layout.descriptor & 0xffff_ffff) as u32),
            (0x084, (layout.descriptor >> 32) as u32),
            (0x090, (layout.driver & 0xffff_ffff) as u32),
            (0x094, (layout.driver >> 32) as u32),
            (0x0a0, (layout.device & 0xffff_ffff) as u32),
            (0x0a4, (layout.device >> 32) as u32),
            (0x044, 1),
        ] {
            devices
                .store(
                    DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE + offset,
                    4,
                    value,
                )
                .expect("the driver startup store");
        }
        devices
            .store(
                DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE + 0x070,
                4,
                crate::virtio_mmio::STATUS_DRIVER_OK,
            )
            .expect("the driver status");
        let memory = ram
            .guest_memory(GUEST_RAM_BASE)
            .expect("the guest memory is attached");
        let descriptor = block::Descriptor {
            address: GUEST_RAM_BASE + 0x4_0000,
            length: 2048,
            flags: block::DESCRIPTOR_WRITE,
            next: 0,
        };
        vm_memory::Bytes::write(
            &memory,
            &descriptor.encode(),
            vm_memory::GuestAddress(layout.descriptor),
        )
        .expect("the descriptor");
        vm_memory::Bytes::write(
            &memory,
            &0_u16.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 4),
        )
        .expect("the available ring");
        vm_memory::Bytes::write(
            &memory,
            &1_u16.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        devices
            .store(
                DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE + 0x050,
                4,
                crate::net::RX_QUEUE,
            )
            .expect("the notify reaches the attached memory");
    }

    #[test]
    fn a_machine_with_no_images_serves_no_window() {
        assert!(
            BlockPlan::of(&MachineConfig::default())
                .expect("an empty configuration is valid")
                .is_none()
        );
        let ram = GuestRam::allocate(4 << 20).expect("guest RAM is allocated");
        let devices = Machine::wire_devices(None, None, &ram).expect("no devices is a valid table");
        assert!(devices.windows().is_empty());
        assert_eq!(devices.table(), &DeviceTable::default());
    }

    #[test]
    fn a_refused_image_is_reported_with_the_path_that_failed() {
        // Every image is opened through the same device, so the error has to
        // name the image the host refused rather than the device's first
        // image, which is the one the configuration key names.
        let directory = tempfile::tempdir().expect("a temporary directory");
        let root = directory.path().join("root.img");
        std::fs::write(&root, vec![0_u8; 1 << 20]).expect("the root image");
        let missing = directory.path().join("data.img");
        let error = Machine::create(MachineConfig {
            guest_ram_bytes: 16 << 20,
            block_images: vec![
                ("root".to_owned(), root),
                ("data".to_owned(), missing.clone()),
            ],
            ..MachineConfig::default()
        })
        .expect_err("the second image does not open");
        let rendered = error.to_string();
        assert!(
            rendered.contains(&missing.display().to_string()),
            "the failure names the image that failed: {rendered}"
        );
    }

    #[test]
    fn a_refused_image_ends_creation_before_the_hypervisor_is_asked() {
        // The path names no file, so opening it fails. Creation must report
        // that failure rather than the `hv_vm_create` error this host would
        // answer, because the image is opened first and nothing is mapped
        // when it is refused.
        let error = Machine::create(MachineConfig {
            guest_ram_bytes: 16 << 20,
            block_images: vec![(
                "root".to_owned(),
                PathBuf::from("/nonexistent/kernarium/block.img"),
            )],
            ..MachineConfig::default()
        })
        .expect_err("the image does not open");
        match error {
            Error::Device { device, .. } => assert_eq!(device, "root"),
            other => panic!("the image failure was reported as {other}"),
        }
    }
}
