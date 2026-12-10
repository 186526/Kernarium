// SPDX-License-Identifier: GPL-2.0-or-later
//! The check-hvf test `vmm-block-async`.
//!
//! `tests/integration/hvf/run_vmm_test.py` runs `vmm_block_async` with
//! `--exact` and `--nocapture`. A host whose hypervisor answers
//! `HV_UNSUPPORTED` or `HV_DENIED` cannot create a VM; the body prints the code
//! and leaves with status zero before the harness reports, which the runner
//! reads as "skipped" rather than "failed". The device semantics themselves are
//! covered by the unit tests in `block.rs` and `net.rs`, so this target holds
//! only the function the runner names.

use std::fs;
use std::thread;
use std::time::{Duration, Instant};

use hvf_sys::file::{Command, RecordedCall};
use hvf_sys::{HvError, Vm};
use vm_memory::{GuestAddress, GuestMemoryBackend, GuestMemoryMmap};
use vmm::block::{BlockDevice, Descriptor, Image, QueueLayout, RequestHeader, RequestType};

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

/// Waits, with a hard bound, until the worker has flushed `count` readinesses.
///
/// The worker raises its flush count before it reports the readiness, so a
/// count of two against a one-slot report channel means the worker is blocked
/// on the second report and cannot serve a third job.
fn wait_until_flushed(device: &BlockDevice, count: usize) {
    let queue = device.queue().expect("the queue");
    let deadline = Instant::now() + WAIT;
    while queue.flush_count() < count {
        assert!(
            Instant::now() < deadline,
            "the worker flushed {} of {count} readinesses in {WAIT:?}",
            queue.flush_count()
        );
        thread::sleep(Duration::from_millis(1));
    }
}

/// The check-hvf test: queueing a readiness never waits for the worker.
///
/// The worker reports one completion at a time, so it blocks once two
/// readinesses are served and neither report has been read. The test reaches
/// that state, kicks a third readiness, and requires the kick to return while
/// the worker is blocked on the second report. Every readiness then reports
/// from the worker's own thread.
#[test]
fn vmm_block_async() {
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
    device
        .start_queue(layout(), None)
        .expect("the worker starts");
    let queue = device.queue().expect("the queue");
    assert_ne!(
        queue.thread(),
        thread::current().id(),
        "the worker is a thread of its own"
    );

    let memory = guest_memory();
    place_flush(&memory);
    // One readiness at a time, so no job can see two published entries: the
    // first report is buffered, and the second is what the worker blocks on.
    for published in 1..=2 {
        publish_flush(&memory, published);
        queue.kick(memory.clone()).expect("the readiness is queued");
        wait_until_flushed(&device, usize::from(published));
    }

    publish_flush(&memory, 3);
    queue.kick(memory.clone()).expect("the readiness is queued");
    assert_eq!(
        queue.flush_count(),
        2,
        "the kick returned while the worker was blocked on its second report"
    );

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
