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

/// Publishes one flush request on the available ring.
fn write_flush(memory: &GuestMemoryMmap<()>) {
    let layout = layout();
    let status_at = BUFFER_AREA + 0x1000;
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
            address: status_at,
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
    let mut available = [0_u8; 6];
    available[2..4].copy_from_slice(&1_u16.to_le_bytes());
    available[4..6].copy_from_slice(&0_u16.to_le_bytes());
    write_guest(memory, layout.driver, &available);
}

/// The check-hvf test: the queueing thread leaves the exit before the worker's
/// `fsync` returns.
///
/// The image holds more data than the host flushes inside the call that queues
/// the request, so a `kick` that waited for the flush would take as long as the
/// flush does. The test measures the queueing call's own latency against the
/// whole service the worker reported, and names the thread the `fsync` ran on.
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
    fs::write(&path, vec![0x5a_u8; 64 << 20]).expect("the image");
    let mut device = BlockDevice::new(Image {
        path,
        read_only: false,
    })
    .expect("the device opens");
    device.start_queue(layout()).expect("the worker starts");
    let queue = device.queue().expect("the queue");
    assert_ne!(
        queue.thread(),
        thread::current().id(),
        "the worker is a thread of its own"
    );

    let memory = guest_memory();
    write_flush(&memory);
    let queued = Instant::now();
    queue.kick(memory).expect("the flush is queued");
    let kick_latency = queued.elapsed();
    assert_eq!(
        queue.flush_count(),
        0,
        "the queueing call returned before the worker flushed"
    );

    let completion = queue
        .wait_for(1, Duration::from_secs(30))
        .expect("the flush completes")
        .remove(0);
    let service = queued.elapsed();
    assert!(completion.flushed, "the flush ran on the worker");
    assert_eq!(
        completion.thread,
        queue.thread(),
        "the fsync ran on the queue's worker, never on the queueing thread"
    );
    assert_eq!(queue.flush_count(), 1);
    assert!(
        kick_latency < service,
        "the queueing call took {kick_latency:?} of the {service:?} the worker needed"
    );
}
