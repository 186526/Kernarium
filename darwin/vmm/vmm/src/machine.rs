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
//!
//! This module owns the machine's configuration, lifecycle and shared run
//! state. `run` holds the carrier bodies, the exit loop and the threads beside
//! them; `assembly` holds the device plans, the wiring and the written tree.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, PoisonError, mpsc};
use std::time::{Duration, Instant};

use hvf_sys::hv::Gic as KernelGic;
use hvf_sys::mem::GuestRam;
use hvf_sys::{GuestRamRegion, MemoryFlags, VcpuId, Vm};

use crate::assembly::{BlockPlan, NetPlan};
use crate::exit::{ExitHandler, PendingLines};
use crate::gic::{self, Gic, GicModel};
use crate::loader::{self, EntryRegisters, Image, Layout};
use crate::psci::Psci;
use crate::run::{
    CallWatch, RunWake, call_descriptors, carrier, completion_pump, end_with, kernel_gic,
    map_regions, receive_events,
};
use crate::vhost_user::Connection;
use crate::vhost_user::frontend::Frontend;
use crate::virtio_mmio::Devices;
use crate::vtimer::VirtualTimer;
use crate::{Error, Result};

/// The guest-physical address the RAM mapping starts at.
///
/// The loader places the kernel at the same address, which
/// `crate::loader::Layout::plan` takes as its base argument.
pub const GUEST_RAM_BASE: u64 = 0x4000_0000;

/// The guest-physical base of the block device's register window.
pub const DEVICE_WINDOW_BASE: u64 = 0x0a00_0000;

/// One raw image the block device serves, and how the guest may use it.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct BlockImage {
    /// The device name the image is served under.
    pub name: String,
    /// The image's path on the host.
    pub path: PathBuf,
    /// Whether the guest may only read the image.
    pub read_only: bool,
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
    /// The guest's backing images, in the order the device presents them.
    pub block_images: Vec<BlockImage>,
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
    pending: Arc<PendingLines>,
    psci: Arc<Mutex<Psci>>,
    ids: Arc<PublishedIds>,
    frontends: Vec<Frontend>,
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
        let timer = Arc::new(VirtualTimer::measured()?.with_vcpus(config.vcpu_count)?);
        let mut frontends = Vec::with_capacity(config.device_sockets.len());
        for path in &config.device_sockets {
            frontends.push(Frontend::adopt(Connection::connect(path)?)?);
        }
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
        let pending = Arc::new(PendingLines::new(config.vcpu_count));
        Ok(Machine {
            vm: Arc::new(vm),
            devices: Arc::new(Mutex::new(devices)),
            ram,
            gic: Arc::new(Mutex::new(gic)),
            kernel_gic,
            timer: Arc::clone(&timer),
            handler: Arc::new(Mutex::new(
                ExitHandler::new(config.vcpu_count)
                    .with_pending(Arc::clone(&pending))
                    .with_timer(timer),
            )),
            pending,
            psci: Arc::new(Mutex::new(Psci::new(config.vcpu_count))),
            ids,
            frontends,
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
    /// No `Vcpu` lives in the machine: the library binds a vCPU to the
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
            pending: Arc::clone(&self.pending),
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
                    stop_started(&shared, pump, None, None);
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
                        // next check, and the join waits for that.
                        stop_started(&shared, pump, None, None);
                        return Err(Error::Io(error));
                    }
                }
            }
        };
        // The front end's call descriptors are watched on one thread beside the
        // network receiver: one thread serves every queue, so no queue gets a
        // thread of its own. A machine with no device socket has nothing to
        // watch and starts no thread, and a host whose event queue is
        // unavailable starts none either. A descriptor the host refuses to
        // watch fails the run: the calls it carries would never be served.
        //
        // The descriptors come from the front ends this machine attached in
        // `create`, so a running machine watches what the device servers
        // notify, not a copy a caller made.
        let calls = match call_descriptors(&self.frontends, self.config.vcpu_count) {
            Ok(calls) => calls,
            Err(error) => {
                stop_started(&shared, pump, receiver, None);
                return Err(error);
            }
        };
        let watcher = match CallWatch::new(calls) {
            Ok(Some(mut watch)) => {
                let count = self.config.vcpu_count as usize;
                let mut wake = RunWake {
                    timer: Arc::clone(&self.timer),
                    ids: Arc::clone(&self.ids),
                };
                let ending = {
                    let shared = Arc::clone(&shared);
                    move || {
                        shared.stopping.is_requested()
                            || shared.ended()
                            || shared.join.all_finished(count)
                    }
                };
                let handler = Arc::clone(&self.handler);
                // A watcher that stops on an error serves no further call, so
                // the run fails rather than booting on with a dead watcher.
                let watched = Arc::clone(&shared);
                match std::thread::Builder::new()
                    .name("vhost-call-watch".to_owned())
                    .spawn(move || {
                        if watch.watch(&ending, &handler, &mut wake).is_err() {
                            end_with(&watched, RunEnd::Failed);
                        }
                    }) {
                    Ok(watcher) => Some(watcher),
                    Err(error) => {
                        stop_started(&shared, pump, receiver, None);
                        return Err(Error::Io(error));
                    }
                }
            }
            Ok(None) => None,
            Err(error) => {
                stop_started(&shared, pump, receiver, None);
                return Err(Error::Hypervisor(error));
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
                    // long. A stop request ends them at their next exit; the
                    // pump, receiver and watcher leave on the same request.
                    shared.stopping.request();
                    for carrier in carriers {
                        let _ = carrier.join();
                    }
                    stop_started(&shared, pump, receiver, watcher);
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
        if let Some(watcher) = watcher {
            let _ = watcher.join();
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

/// Stops a run that failed before its carriers started, and joins the threads
/// it started.
///
/// The pump, the network receiver and the call watcher all leave on a stop
/// request, and each of their waits is bounded, so the joins return once the
/// request is seen. Joining them is what keeps a leaked thread from touching
/// guest memory after the failed run returns and the caller drops the
/// machine, which unmaps that memory.
fn stop_started(
    shared: &Shared,
    pump: std::thread::JoinHandle<()>,
    receiver: Option<std::thread::JoinHandle<()>>,
    watcher: Option<std::thread::JoinHandle<()>>,
) {
    shared.stopping.request();
    if let Some(receiver) = receiver {
        let _ = receiver.join();
    }
    if let Some(watcher) = watcher {
        let _ = watcher.join();
    }
    let _ = pump.join();
}

/// The identifiers the carriers publish, so a stop request reaches a vCPU
/// whose carrier is inside `hv_vcpu_run`.
#[derive(Debug)]
pub(crate) struct PublishedIds(Mutex<Vec<Option<VcpuId>>>);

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
    pub(crate) fn publish(&self, index: u32, id: VcpuId) {
        let mut ids = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let slot = index as usize;
        if slot >= ids.len() {
            ids.resize(slot + 1, None);
        }
        ids[slot] = Some(id);
    }

    /// Forgets the identifier of a carrier that is about to drop its vCPU.
    pub(crate) fn retract(&self, index: u32) {
        let mut ids = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(slot) = ids.get_mut(index as usize) {
            *slot = None;
        }
    }

    /// Ends the run of vCPU `index`, if its carrier published an identifier.
    ///
    /// The watcher calls this for the one vCPU a call belongs to. A carrier
    /// retracts its identifier before it drops the vCPU, so an identifier still
    /// in the slot is live at its call; an index with no identifier is a vCPU
    /// that has not started or has already returned, and needs no exit.
    pub(crate) fn request_exit_at(&self, index: u32) {
        let ids = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(id) = ids.get(index as usize).copied().flatten() {
            let _ = id.request_exit();
        }
    }

    /// Ends the run of every vCPU whose carrier published an identifier.
    ///
    /// The guard is held across every call. A carrier retracts its identifier
    /// before it drops the vCPU, and `retract` needs this guard, so an
    /// identifier still in the table is live at its call. The cost is one
    /// `hv_vcpus_exit` per published vCPU while carriers wait for the same
    /// lock; the call only marks the exit pending.
    pub(crate) fn request_exit(&self) {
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
pub(crate) struct CarrierJoin {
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
    pub(crate) fn all_finished(&self, count: usize) -> bool {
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
pub(crate) struct StartRequest {
    pub(crate) entry: u64,
    pub(crate) context_id: u64,
}

/// The state every carrier of one run shares.
pub(crate) struct Shared {
    pub(crate) vm: Arc<Vm>,
    pub(crate) gic: Arc<Mutex<Gic>>,
    pub(crate) kernel_gic: Option<Arc<KernelGic>>,
    pub(crate) timer: Arc<VirtualTimer>,
    pub(crate) handler: Arc<Mutex<ExitHandler>>,
    /// The bits `handler` records a line in, shared so a park predicate reads
    /// them without the handler's lock.
    pub(crate) pending: Arc<PendingLines>,
    pub(crate) psci: Arc<Mutex<Psci>>,
    pub(crate) devices: Arc<Mutex<Devices>>,
    pub(crate) ids: Arc<PublishedIds>,
    pub(crate) stopping: StopSignal,
    starts: Mutex<Vec<Option<StartRequest>>>,
    pub(crate) end: Mutex<Option<RunEnd>>,
    pub(crate) join: Arc<CarrierJoin>,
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
    pub(crate) fn model(&self) -> GicModel {
        self.gic
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .model()
    }

    /// Whether a carrier has reported the run's end.
    pub(crate) fn ended(&self) -> bool {
        self.end
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_some()
    }

    /// Whether `PSCI_CPU_ON` has asked for vCPU `index` to start.
    pub(crate) fn start_requested(&self, index: u32) -> bool {
        self.starts.lock().unwrap_or_else(PoisonError::into_inner)[index as usize].is_some()
    }

    /// Takes the start `PSCI_CPU_ON` left for vCPU `index`.
    pub(crate) fn take_start(&self, index: u32) -> Option<StartRequest> {
        self.starts.lock().unwrap_or_else(PoisonError::into_inner)[index as usize].take()
    }

    /// The number of vCPUs the run carries.
    pub(crate) fn vcpu_count(&self) -> u32 {
        self.starts
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .len() as u32
    }

    /// Records that `PSCI_CPU_ON` starts vCPU `index` with `request`.
    pub(crate) fn set_start(&self, index: u32, request: StartRequest) {
        self.starts.lock().unwrap_or_else(PoisonError::into_inner)[index as usize] = Some(request);
    }

    /// Records that a carrier returned and wakes the run's joiner.
    pub(crate) fn carrier_finished(&self) {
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
    use crate::loader::{IMAGE_ALIGNMENT, Segment};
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
                BlockImage {
                    name: "root".to_owned(),
                    path: root,
                    read_only: false,
                },
                BlockImage {
                    name: "data".to_owned(),
                    path: missing.clone(),
                    read_only: false,
                },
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
            block_images: vec![BlockImage {
                name: "root".to_owned(),
                path: PathBuf::from("/nonexistent/kernarium/block.img"),
                read_only: false,
            }],
            ..MachineConfig::default()
        })
        .expect_err("the image does not open");
        match error {
            Error::Device { device, .. } => assert_eq!(device, "root"),
            other => panic!("the image failure was reported as {other}"),
        }
    }
}
