// SPDX-License-Identifier: GPL-2.0-or-later
//! The check-hvf test `vmm-block-async`.
//!
//! `tests/integration/hvf/run_vmm_test.py` runs `vmm_block_async` with
//! `--exact` and `--nocapture`. The body makes every assertion that needs no
//! VM first, so a host with no hypervisor still proves the asynchronous
//! contract before the gate. A host whose hypervisor answers `HV_UNSUPPORTED`
//! or `HV_DENIED` cannot create a VM; the body prints the code and leaves with
//! status zero before the harness reports, which the runner reads as "skipped"
//! rather than "failed". The device semantics themselves are covered by the
//! unit tests in `block.rs` and `net.rs`, so this target holds only the
//! function the runner names.

use std::fs;
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

use hvf_sys::file::{Command, RecordedCall};
use hvf_sys::{HvError, Vm};
use vm_memory::{GuestAddress, GuestMemoryBackend, GuestMemoryMmap};
use vmm::block::{
    BlockDevice, CompletionHook, Descriptor, Image, QueueLayout, RequestHeader, RequestType,
};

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

/// Places the one flush chain every readiness in this test publishes.
fn place_flush(memory: &GuestMemoryMmap<()>) {
    let header = RequestHeader {
        request_type: RequestType::Flush,
        sector: 0,
    };
    write_guest(memory, BUFFER_AREA, &header.encode());
    let chain = [
        Descriptor {
            address: BUFFER_AREA,
            length: RequestHeader::SIZE as u32,
            flags: NEXT,
            next: 1,
        },
        Descriptor {
            address: BUFFER_AREA + 0x1000,
            length: 1,
            flags: WRITE,
            next: 0,
        },
    ];
    for (position, descriptor) in chain.iter().enumerate() {
        write_guest(
            memory,
            DESCRIPTOR_TABLE + position as u64 * Descriptor::SIZE as u64,
            &descriptor.encode(),
        );
    }
}

/// Publishes readiness number `published`, counting from one: the driver's
/// available index rises by one and the ring names the flush chain's head.
fn publish_flush(memory: &GuestMemoryMmap<()>, published: u16) {
    let layout = layout();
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
/// still runs and reports the asynchronous contract. The VM is then created on
/// a host that has one, because the check is named for a real vCPU's
/// `QueueNotify` exit: that exit reaches the device through the same kick this
/// body exercises, so it must return before the worker's `fsync` as well. A
/// host whose hypervisor answers HV_UNSUPPORTED or HV_DENIED prints the code
/// and leaves with status zero, which the runner reads as skipped.
#[test]
fn vmm_block_async() {
    // Every assertion here holds without a VM, so a host without a hypervisor
    // still proves the contract, and a broken one fails the check instead of
    // being skipped.
    async_contract_without_a_vm();

    // A host whose hypervisor answers HV_UNSUPPORTED or HV_DENIED cannot
    // create a VM; the body prints the code and leaves with status zero before
    // the harness reports, which the runner reads as skipped rather than
    // failed.
    match Vm::create() {
        Ok(_) => {}
        Err(HvError::Unsupported { .. }) => {
            println!("{HV_UNSUPPORTED:#010x}");
            std::process::exit(0)
        }
        Err(HvError::Denied { code, .. }) => {
            println!("{code:#010x}");
            std::process::exit(0)
        }
        Err(other) => panic!("the VM could not be created: {other}"),
    }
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
    place_flush(&memory);
    // The worker stops in the hook after its first report, so the second
    // readiness is published and queued while it is held: the first report is
    // still unread, and the kick returns anyway.
    publish_flush(&memory, 1);
    queue.kick(memory.clone()).expect("the readiness is queued");
    gate.wait_until_arrived(1);
    publish_flush(&memory, 2);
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
    publish_flush(&memory, 3);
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
