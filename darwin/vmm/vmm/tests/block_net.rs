// SPDX-License-Identifier: GPL-2.0-or-later
//! The check-hvf test `vmm-block-async`.
//!
//! `tests/integration/hvf/run_vmm_test.py` runs `vmm_block_async` with
//! `--exact` and `--nocapture`. The body makes every assertion that needs no
//! VM first, so a host with no hypervisor still proves the asynchronous
//! contract before the gate. A host that has one then runs a vCPU whose store
//! to the notify register is served by the run loop's own exit handler, and
//! requires that exit to return before the worker serves the readiness the
//! store queued. A host whose hypervisor answers `HV_UNSUPPORTED` or
//! `HV_DENIED` cannot create a VM; the body prints the code and leaves with
//! status zero before the harness reports, which the runner reads as "skipped"
//! rather than "failed". The device semantics themselves are covered by the
//! unit tests in `block.rs` and `net.rs`, so this target holds only the
//! function the runner names.

use std::fs;
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

use hvf_sys::file::{Command, RecordedCall};
use hvf_sys::mem::GuestRam;
use hvf_sys::{
    Exception, ExitReason, GuestRamRegion, HvError, MemoryFlags, Register, SystemRegister,
    VcpuExit, Vm,
};
use vm_memory::{GuestAddress, GuestMemoryBackend, GuestMemoryMmap};
use vmm::block::{
    BlockDevice, CompletionHook, DEVICE_ID, Descriptor, Image, QUEUE_SIZE, QueueLayout,
    RequestHeader, RequestType,
};
use vmm::exit::{
    ExitAction, ExitClass, ExitContext, ExitHandler, System, SystemRegisterHost,
    data_abort_is_write, data_abort_width,
};
use vmm::loader::PSTATE_EL1H_MASKED;
use vmm::machine::{DEVICE_WINDOW_BASE, GUEST_RAM_BASE};
use vmm::psci::Psci;
use vmm::virtio_mmio::{Device, Devices, STATUS_DRIVER_OK};

/// The `hv_return_t` a host without a hypervisor reports.
const HV_UNSUPPORTED: u64 = 0xfae9_400f;

/// Where the test's guest memory holds each structure.
const DESCRIPTOR_TABLE: u64 = 0x1_0000;
const AVAILABLE_RING: u64 = 0x2_0000;
const USED_RING: u64 = 0x3_0000;
const BUFFER_AREA: u64 = 0x10_0000;
const GUEST_RAM: usize = 4 << 20;

const NEXT: u16 = 1;
const WRITE: u16 = 2;

/// How long any wait in the body may take before it fails.
const WAIT: Duration = Duration::from_secs(30);

fn guest_memory() -> GuestMemoryMmap<()> {
    GuestMemoryMmap::from_ranges(&[(GuestAddress(0), GUEST_RAM)]).expect("guest memory")
}

/// The rings a VM-free readiness publishes into, inside the test's own guest
/// memory view.
fn layout() -> QueueLayout {
    QueueLayout {
        descriptor: DESCRIPTOR_TABLE,
        driver: AVAILABLE_RING,
        device: USED_RING,
        size: 8,
    }
}

fn write_guest(memory: &GuestMemoryMmap<()>, address: u64, bytes: &[u8]) {
    memory
        .get_slice(GuestAddress(address), bytes.len())
        .expect("a guest buffer")
        .copy_from(bytes);
}

/// Places the one flush chain every readiness in this test publishes, with its
/// buffers at `buffer_base`.
fn place_flush(memory: &GuestMemoryMmap<()>, layout: QueueLayout, buffer_base: u64) {
    let header = RequestHeader {
        request_type: RequestType::Flush,
        sector: 0,
    };
    write_guest(memory, buffer_base, &header.encode());
    let chain = [
        Descriptor {
            address: buffer_base,
            length: RequestHeader::SIZE as u32,
            flags: NEXT,
            next: 1,
        },
        Descriptor {
            address: buffer_base + 0x1000,
            length: 1,
            flags: WRITE,
            next: 0,
        },
    ];
    for (position, descriptor) in chain.iter().enumerate() {
        write_guest(
            memory,
            layout.descriptor + position as u64 * Descriptor::SIZE as u64,
            &descriptor.encode(),
        );
    }
}

/// Publishes readiness number `published`, counting from one: the driver's
/// available index rises by one and the ring names the flush chain's head.
fn publish_flush(memory: &GuestMemoryMmap<()>, layout: QueueLayout, published: u16) {
    let slot = u64::from(published.wrapping_sub(1) % layout.size);
    write_guest(memory, layout.driver + 4 + slot * 2, &0_u16.to_le_bytes());
    write_guest(memory, layout.driver + 2, &published.to_le_bytes());
}

/// Holds the worker in its completion hook and lets it through one completion
/// at a time, so a check made while it is held sees exactly the work the
/// worker has done.
#[derive(Debug, Default)]
struct CompletionGate {
    state: Mutex<GateState>,
    changed: Condvar,
}

#[derive(Debug, Default)]
struct GateState {
    /// The completions the worker published and reached the hook with.
    arrivals: usize,
    /// How many arrivals the test has let through.
    passed: usize,
}

impl CompletionGate {
    /// The hook for `BlockDevice::start_queue`. It records the arrival, waits,
    /// with a hard bound, until the test lets that many arrivals through, and
    /// never blocks the report itself.
    fn hook(self: &Arc<Self>) -> CompletionHook {
        let gate = Arc::clone(self);
        Arc::new(move || {
            let mut state = gate.state.lock().unwrap_or_else(PoisonError::into_inner);
            state.arrivals += 1;
            gate.changed.notify_all();
            let deadline = Instant::now() + WAIT;
            while state.passed < state.arrivals {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    break;
                }
                state = gate
                    .changed
                    .wait_timeout(state, remaining)
                    .unwrap_or_else(PoisonError::into_inner)
                    .0;
            }
        }) as CompletionHook
    }

    /// Waits, with a hard bound, until the worker has reached the hook `count`
    /// times.
    fn wait_until_arrived(&self, count: usize) {
        let deadline = Instant::now() + WAIT;
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        while state.arrivals < count {
            let remaining = deadline.saturating_duration_since(Instant::now());
            assert!(
                !remaining.is_zero(),
                "the worker reached the hook {} of {count} times",
                state.arrivals
            );
            state = self
                .changed
                .wait_timeout(state, remaining)
                .unwrap_or_else(PoisonError::into_inner)
                .0;
        }
    }

    /// Lets the next arrival through.
    fn pass(&self) {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        state.passed += 1;
        self.changed.notify_all();
    }
}

/// The check-hvf test: queueing a readiness never waits for the worker.
///
/// Every assertion that needs no VM runs first, so a host without a hypervisor
/// still runs and reports the asynchronous contract. A host that has one then
/// runs a real vCPU whose guest instruction stores to the notify register, and
/// requires that the exit returns with the readiness that store queued still
/// unserved: the exit is served by the run loop's own handler and returns
/// before the worker reaches the job, so the vCPU thread never waits for the
/// device's I/O. A host whose hypervisor answers
/// HV_UNSUPPORTED or HV_DENIED prints the code and leaves with status zero,
/// which the runner reads as skipped.
#[test]
fn vmm_block_async() {
    // Every assertion here holds without a VM, so a host without a hypervisor
    // still proves the contract, and a broken one fails the check instead of
    // being skipped.
    async_contract_without_a_vm();
    the_notify_store_returns_before_the_worker_serves_the_job();

    // A host whose hypervisor answers HV_UNSUPPORTED or HV_DENIED cannot
    // create a VM; the body prints the code and leaves with status zero before
    // the harness reports, which the runner reads as skipped rather than
    // failed.
    let vm = match Vm::create() {
        Ok(vm) => vm,
        Err(HvError::Unsupported { .. }) => {
            println!("{HV_UNSUPPORTED:#010x}");
            std::process::exit(0)
        }
        Err(HvError::Denied { code, .. }) => {
            println!("{code:#010x}");
            std::process::exit(0)
        }
        Err(other) => panic!("the VM could not be created: {other}"),
    };
    exit_returns_before_the_worker_serves_the_job(&vm);
}

/// The part of the check a host without a hypervisor can run.
///
/// The worker never waits for a report to be read: the test holds it in the
/// hook after each completion, so a kick made while two reports are unread
/// returns anyway. Every readiness then reports from the worker's own thread.
fn async_contract_without_a_vm() {
    let directory = tempfile::tempdir().expect("a temporary directory");
    let path = directory.path().join("flush.img");
    fs::write(&path, vec![0x5a_u8; 4 << 20]).expect("the image");
    let mut device = BlockDevice::new(vec![Image {
        path,
        read_only: false,
    }])
    .expect("the device opens");
    assert_eq!(
        device.recorded_calls().first().expect("the image").first(),
        Some(&RecordedCall {
            command: Command::NoCache,
            argument: Some(1),
        }),
        "the image is opened with the host cache bypassed"
    );
    let gate = Arc::new(CompletionGate::default());
    device
        .start_queue(layout(), Some(gate.hook()))
        .expect("the worker starts");
    let queue = device.queue().expect("the queue");
    assert_ne!(
        queue.thread(),
        thread::current().id(),
        "the worker is a thread of its own"
    );

    let memory = guest_memory();
    place_flush(&memory, layout(), BUFFER_AREA);
    // The worker stops in the hook after its first report, so the second
    // readiness is published and queued while it is held: the first report is
    // still unread, and the kick returns anyway.
    publish_flush(&memory, layout(), 1);
    queue.kick(memory.clone()).expect("the readiness is queued");
    gate.wait_until_arrived(1);
    publish_flush(&memory, layout(), 2);
    queue.kick(memory.clone()).expect("the readiness is queued");
    assert_eq!(
        queue.flush_count(),
        1,
        "the second kick returned before the worker served it"
    );

    // Held after its second report with two reports now unread: the third
    // kick returns too, which is what a bounded channel could not do.
    gate.pass();
    gate.wait_until_arrived(2);
    publish_flush(&memory, layout(), 3);
    queue.kick(memory.clone()).expect("the readiness is queued");
    assert_eq!(
        queue.flush_count(),
        2,
        "the third kick returned with two reports unread"
    );

    gate.pass();
    gate.wait_until_arrived(3);
    gate.pass();
    let completions = queue.wait_for(3, WAIT).expect("every readiness reports");
    for completion in completions {
        assert!(completion.flushed, "the flush ran on the worker");
        assert_eq!(
            completion.thread,
            queue.thread(),
            "the fsync ran on the queue's worker, never on the queueing thread"
        );
        assert_eq!(completion.served.len(), 1);
        assert_eq!(completion.served[0].head, 0);
    }
    assert_eq!(queue.flush_count(), 3);
}

/// The same device memory the VM-free body uses, but placed inside the RAM the
/// VM maps, so a guest's own store can reach the rings.
fn vm_layout() -> QueueLayout {
    QueueLayout {
        descriptor: GUEST_RAM_BASE + DESCRIPTOR_TABLE,
        driver: GUEST_RAM_BASE + AVAILABLE_RING,
        device: GUEST_RAM_BASE + USED_RING,
        size: 8,
    }
}

/// The three words a vCPU runs: build the notify register's address in `X0`,
/// then store the queue index to it.
///
/// The store is `str wzr, [x0]`: queue 0 is the one the driver marked ready,
/// and the run loop serves the resulting stage-2 abort from the device
/// windows. The vCPU runs exactly once, so nothing follows the store and the
/// handler's advance of `PC` lands on no instruction this test relies on.
const NOTIFY: [u32; 3] = [
    0xd2a1_4000, // movz x0, #0x0a00, lsl #16
    0xf280_0a00, // movk x0, #0x0050
    0xb900_001f, // str wzr, [x0]
];

/// A system-register host that carries no trapped register. The vCPU stores
/// only to the device window, so the handler never reaches the interrupt
/// controller's trapped set through this value.
struct NoSystemRegisters;

impl SystemRegisterHost for NoSystemRegisters {
    fn read(&mut self, _register: u32) -> Option<u64> {
        None
    }

    fn write(&mut self, _register: u32, _value: u64) -> bool {
        false
    }
}

/// The device's used index, which the worker publishes once it has written the
/// job's entry.
fn used_index(memory: &GuestMemoryMmap<()>, layout: QueueLayout) -> u16 {
    let mut used = [0_u8; 2];
    memory
        .get_slice(GuestAddress(layout.device + 2), 2)
        .expect("the used index")
        .copy_to(&mut used);
    u16::from_le_bytes(used)
}

/// The part of the check a host with a hypervisor can run: a real vCPU's store
/// to the notify register is served by the run loop's exit handler, and that
/// exit returns before the worker serves the readiness the store queued.
///
/// The worker is held the only way a caller can hold it: [`BlockDevice`] is
/// started with the gate's hook before it is installed behind the window, so
/// the run loop's own `notify_block` finds the queue already started and keeps
/// the hook. A driver store makes the worker serve the first readiness, and
/// the gate holds it after that job's used entry. The second readiness is
/// published while the worker is held, so the vCPU's store is what queues it:
/// the store returns from `hv_vcpu_run`, its exit is served, and the used index
/// still names the first job alone. The second job lands only once the gate
/// lets the worker through, which is what proves the store queued work the
/// worker had not yet touched.
fn exit_returns_before_the_worker_serves_the_job(vm: &Vm) {
    let directory = tempfile::tempdir().expect("a temporary directory");
    let path = directory.path().join("flush.img");
    fs::write(&path, vec![0x5a_u8; 4 << 20]).expect("the image");

    // The guest RAM the VM maps, laid out exactly as the run loop maps it, so
    // the guest's stores and the device's rings are the same bytes.
    let ram = GuestRam::allocate(GUEST_RAM as u64).expect("guest RAM is allocated");
    vm.map(GuestRamRegion {
        guest_address: GUEST_RAM_BASE,
        host_address: ram.host_address(),
        length: ram.length(),
        flags: MemoryFlags::READ | MemoryFlags::WRITE | MemoryFlags::EXECUTE,
    })
    .expect("the RAM is mapped");

    let memory = ram
        .guest_memory(GUEST_RAM_BASE)
        .expect("the guest memory view");
    for (position, word) in NOTIFY.iter().enumerate() {
        write_guest(
            &memory,
            GUEST_RAM_BASE + position as u64 * 4,
            &word.to_le_bytes(),
        );
    }
    let layout = vm_layout();
    place_flush(&memory, layout, GUEST_RAM_BASE + BUFFER_AREA);
    publish_flush(&memory, layout, 1);

    // The device is started with the gate's hook and only then put behind the
    // window, so the queue the run loop's `notify_block` reaches is already the
    // one the gate holds.
    let gate = Arc::new(CompletionGate::default());
    let mut block = BlockDevice::new(vec![Image {
        path,
        read_only: false,
    }])
    .expect("the device opens");
    block
        .start_queue(layout, Some(gate.hook()))
        .expect("the worker starts");
    let mut devices = Devices::new([(
        DEVICE_WINDOW_BASE,
        Device {
            device_id: DEVICE_ID,
            features: block.features(),
            queue_count: 1,
            queue_size: QUEUE_SIZE,
        },
    )]);
    devices.install_block(0, block);
    devices.attach_memory(memory.clone());

    // The driver startup the machine's own boot would have done: negotiate the
    // one queue, then mark the driver present.
    for (offset, value) in [
        (0x030, 0),
        (0x038, u32::from(layout.size)),
        (0x080, (layout.descriptor & 0xffff_ffff) as u32),
        (0x084, (layout.descriptor >> 32) as u32),
        (0x090, (layout.driver & 0xffff_ffff) as u32),
        (0x094, (layout.driver >> 32) as u32),
        (0x0a0, (layout.device & 0xffff_ffff) as u32),
        (0x0a4, (layout.device >> 32) as u32),
        (0x044, 1),
        (0x070, STATUS_DRIVER_OK),
    ] {
        devices
            .store(DEVICE_WINDOW_BASE + offset, 4, value)
            .expect("the driver startup store");
    }

    // The driver store makes the worker serve the first readiness and stop in
    // the gate, which is entered after the job's used entry is published.
    devices
        .store(DEVICE_WINDOW_BASE + 0x050, 4, 0)
        .expect("the first notify is served");
    gate.wait_until_arrived(1);
    assert_eq!(
        used_index(&memory, layout),
        1,
        "the worker published the first job and is held in the hook"
    );

    // The driver publishes the second readiness while the worker is held, so
    // the vCPU's store below is what hands that job to the queue.
    publish_flush(&memory, layout, 2);

    // A real vCPU stores to the same register again. The run loop's handler
    // serves the store and returns with the used index still at one: the
    // second job is queued and the worker has not reached it.
    let mut vcpu = vm.create_vcpu(0).expect("the vCPU is created");
    vcpu.set_register(Register::Pc, GUEST_RAM_BASE)
        .expect("the entry point");
    vcpu.set_register(Register::Pstate, PSTATE_EL1H_MASKED)
        .expect("the entry state");
    vcpu.run().expect("the vCPU runs the store");
    let exit = vcpu.exit();
    assert_eq!(
        ExitClass::of(&exit),
        ExitClass::DataAbort,
        "the store to the notify register faults to the run loop"
    );
    assert!(
        data_abort_is_write(exit.exception.syndrome),
        "the exit carries the store's write syndrome"
    );
    assert_eq!(data_abort_width(exit.exception.syndrome), 4);
    assert_eq!(
        exit.exception.physical_address,
        DEVICE_WINDOW_BASE + 0x050,
        "the fault names the notify register"
    );

    let mut psci = Psci::new(1);
    let mut sysregs = NoSystemRegisters;
    let handler = ExitHandler::new(1);
    let mut system = System::new(&mut psci, &mut devices, &mut sysregs);
    let action = handler
        .handle(0, &exit, &mut vcpu, &mut system)
        .expect("the run loop serves the store");
    assert_eq!(
        action,
        ExitAction::Resume,
        "a notify returns to the guest without waiting for the worker"
    );
    assert_eq!(
        used_index(&memory, layout),
        1,
        "the exit returned with the job the store queued still unserved"
    );

    // Releasing the worker lets it finish the held job and serve the one the
    // vCPU queued, so the second used entry is the proof that the store above
    // handed the queue a job the worker then served.
    gate.pass();
    gate.pass();
    let deadline = Instant::now() + WAIT;
    while used_index(&memory, layout) != 2 {
        assert!(
            Instant::now() < deadline,
            "the job the vCPU queued was served once the gate let it through"
        );
        thread::sleep(Duration::from_millis(1));
    }
    assert_eq!(
        devices.pump_completions(),
        vec![0],
        "each published report raises the block window's line"
    );
}

/// The exit a guest's four-byte store to `address` produces, as the library
/// reports a stage-2 fault: `ESR_EL2.EC` names the abort, the instruction
/// syndrome is valid, and the access is a write of four bytes through `X0`.
fn notify_exit(address: u64) -> VcpuExit {
    const EC_DATAABORT_STAGE2: u64 = 0x25;
    const ISV: u64 = 1 << 24;
    const IS_WRITE: u64 = 1 << 6;
    const SIZE_4_BYTES: u64 = 2 << 22;
    const REGISTER_X0: u64 = 0 << 16;
    VcpuExit {
        reason: ExitReason::Exception,
        exception: Exception {
            syndrome: (EC_DATAABORT_STAGE2 << 26) | ISV | IS_WRITE | SIZE_4_BYTES | REGISTER_X0,
            virtual_address: address,
            physical_address: address,
        },
    }
}

/// A vCPU that does not run: the handler path needs a context, and this one
/// answers the registers the notify store's exit names. It records what the
/// handler writes, so the caller can require that `PC` advanced past the
/// store.
#[derive(Debug, Default)]
struct RecordingVcpu {
    exit: Option<VcpuExit>,
    writes: Vec<(Register, u64)>,
}

impl ExitContext for RecordingVcpu {
    fn run(&mut self) -> std::result::Result<(), HvError> {
        Err(HvError::Unsupported {
            call: "hv_vcpu_run",
        })
    }

    fn exit(&self) -> VcpuExit {
        self.exit.expect("the caller set the exit")
    }

    fn get_register(&mut self, _register: Register) -> std::result::Result<u64, HvError> {
        Ok(0)
    }

    fn set_register(&mut self, register: Register, value: u64) -> std::result::Result<(), HvError> {
        self.writes.push((register, value));
        Ok(())
    }

    fn get_system_register(
        &mut self,
        _register: SystemRegister,
    ) -> std::result::Result<u64, HvError> {
        Ok(0)
    }

    fn vtimer_offset(&mut self) -> std::result::Result<u64, HvError> {
        Ok(0)
    }

    fn request_exit(&mut self) -> std::result::Result<(), HvError> {
        Ok(())
    }
}

/// The same contract as [`exit_returns_before_the_worker_serves_the_job`],
/// driven without a VM: the run loop's exit handler serves a stage-2 store to
/// the notify register over a device whose worker the gate holds, so the check
/// that the store returns with the job unserved runs on every host.
///
/// It is called from [`vmm_block_async`] rather than registered as its own
/// test, because the skip path leaves the process from that test and would cut
/// a concurrently running one short.
fn the_notify_store_returns_before_the_worker_serves_the_job() {
    let directory = tempfile::tempdir().expect("a temporary directory");
    let path = directory.path().join("flush.img");
    fs::write(&path, vec![0x5a_u8; 4 << 20]).expect("the image");
    let memory = guest_memory();
    let layout = layout();
    place_flush(&memory, layout, BUFFER_AREA);

    let gate = Arc::new(CompletionGate::default());
    let mut block = BlockDevice::new(vec![Image {
        path,
        read_only: false,
    }])
    .expect("the device opens");
    block
        .start_queue(layout, Some(gate.hook()))
        .expect("the worker starts");
    let mut devices = Devices::new([(
        DEVICE_WINDOW_BASE,
        Device {
            device_id: DEVICE_ID,
            features: block.features(),
            queue_count: 1,
            queue_size: QUEUE_SIZE,
        },
    )]);
    devices.install_block(0, block);
    devices.attach_memory(memory.clone());

    for (offset, value) in [
        (0x030, 0),
        (0x038, u32::from(layout.size)),
        (0x080, (layout.descriptor & 0xffff_ffff) as u32),
        (0x084, (layout.descriptor >> 32) as u32),
        (0x090, (layout.driver & 0xffff_ffff) as u32),
        (0x094, (layout.driver >> 32) as u32),
        (0x0a0, (layout.device & 0xffff_ffff) as u32),
        (0x0a4, (layout.device >> 32) as u32),
        (0x044, 1),
        (0x070, STATUS_DRIVER_OK),
    ] {
        devices
            .store(DEVICE_WINDOW_BASE + offset, 4, value)
            .expect("the driver startup store");
    }

    // Readiness one is served and the worker stops in the gate; readiness two
    // is published while it is held, so the handler's store below queues it.
    publish_flush(&memory, layout, 1);
    devices
        .store(DEVICE_WINDOW_BASE + 0x050, 4, 0)
        .expect("the first notify is served");
    gate.wait_until_arrived(1);
    assert_eq!(used_index(&memory, layout), 1);
    publish_flush(&memory, layout, 2);

    let mut vcpu = RecordingVcpu {
        exit: Some(notify_exit(DEVICE_WINDOW_BASE + 0x050)),
        writes: Vec::new(),
    };
    let mut psci = Psci::new(1);
    let mut sysregs = NoSystemRegisters;
    let mut system = System::new(&mut psci, &mut devices, &mut sysregs);
    let action = ExitHandler::new(1)
        .handle(
            0,
            &notify_exit(DEVICE_WINDOW_BASE + 0x050),
            &mut vcpu,
            &mut system,
        )
        .expect("the run loop serves the store");
    assert_eq!(
        action,
        ExitAction::Resume,
        "a notify returns to the guest without waiting for the worker"
    );
    assert_eq!(
        used_index(&memory, layout),
        1,
        "the store returned with the job it queued still unserved"
    );
    assert_eq!(
        vcpu.writes,
        [(Register::Pc, 4)],
        "the handler resumes past the store it served"
    );

    gate.pass();
    gate.pass();
    let deadline = Instant::now() + WAIT;
    while used_index(&memory, layout) != 2 {
        assert!(
            Instant::now() < deadline,
            "the job the store queued was served once the gate let it through"
        );
        thread::sleep(Duration::from_millis(1));
    }
}
