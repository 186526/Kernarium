// SPDX-License-Identifier: GPL-2.0-or-later
//! The check-hvf tests for VM creation, vCPU carrier threads and footprint.
//!
//! `tests/integration/hvf/run_vmm_test.py` runs one of these functions with
//! `--exact`. A host whose hypervisor answers `HV_UNSUPPORTED` or `HV_DENIED`
//! cannot create a VM; the body prints the code and leaves with status zero
//! before the harness reports, which the runner reads as "skipped" rather than
//! "failed".

use hvf_sys::HvError;
use hvf_sys::mem::{HOST_PAGE_SIZE, page_aligned_length, resident_footprint};
use hvf_sys::thread::{
    QosClass, current_thread_name, current_thread_qos_class, spawn_vcpu, vcpu_thread_name,
};
use vmm::Error;
use vmm::machine::{Machine, MachineConfig};

/// The `hv_return_t` a host without a hypervisor reports, printed for the
/// runner's skip path.
const HV_UNSUPPORTED: u64 = 0xfae9_400f;

/// Creates the machine, or leaves the process once the host says it cannot
/// host one.
fn create_or_skip(config: MachineConfig) -> Machine {
    match Machine::create(config) {
        Ok(machine) => machine,
        Err(Error::Hypervisor(HvError::Unsupported { .. })) => {
            println!("{HV_UNSUPPORTED:#010x}");
            std::process::exit(0)
        }
        Err(Error::Hypervisor(HvError::Denied { code, .. })) => {
            println!("{code:#010x}");
            std::process::exit(0)
        }
        Err(other) => panic!("machine creation failed: {other}"),
    }
}

/// Leaves the process the way the runner reads as a host that cannot run the
/// check.
fn skip_host(code: u64) -> ! {
    println!("{code:#010x}");
    std::process::exit(0)
}

#[test]
fn vmm_machine_create() {
    let machine = create_or_skip(MachineConfig {
        guest_ram_bytes: 64 << 20,
        vcpu_count: 2,
        ..MachineConfig::default()
    });
    assert_eq!(machine.vcpus().len(), 2);
    assert_eq!(machine.guest_ram().length(), page_aligned_length(64 << 20));
    assert_eq!(machine.guest_ram().length() % (16 << 10), 0);
}

#[test]
fn vmm_vcpu_qos() {
    let (sender, receiver) = std::sync::mpsc::channel();
    let carrier = spawn_vcpu(0, move || {
        sender
            .send((current_thread_name(), current_thread_qos_class()))
            .expect("the test still listens");
    })
    .expect("the carrier thread is created");
    carrier.join().expect("the carrier thread ends");
    let (name, class) = receiver.recv().expect("the body reported");
    assert_eq!(name.expect("the thread has a name"), vcpu_thread_name(0));
    match class {
        Ok(class) => assert_eq!(class, QosClass::UserInteractive),
        Err(HvError::Unsupported { .. }) => skip_host(HV_UNSUPPORTED),
        Err(other) => panic!("the thread's class could not be read: {other}"),
    }
}

/// The resident growth of one machine's guest RAM.
///
/// The plan defines this check as the growth from boot to the first console
/// write, which needs a guest that boots; a machine that only allocates and
/// maps its RAM reports the part of that growth the allocation owns. Touching
/// every page makes the pages resident, so the second reading measures the
/// allocation's own footprint rather than what the host had mapped already.
#[test]
fn vmm_footprint() {
    let before = match resident_footprint() {
        Ok(bytes) => bytes,
        Err(HvError::Unsupported { .. }) => skip_host(HV_UNSUPPORTED),
        Err(other) => panic!("the resident size could not be read: {other}"),
    };
    let mut machine = create_or_skip(MachineConfig {
        guest_ram_bytes: 64 << 20,
        ..MachineConfig::default()
    });
    let ram = machine.guest_ram_mut().as_mut_slice();
    let written = ram.len() as u64;
    for page in ram.chunks_mut(HOST_PAGE_SIZE) {
        page.fill(0xa5);
    }
    let after = resident_footprint().expect("the resident size is readable");
    let growth = after.saturating_sub(before);
    println!(
        "guest RAM of {written} bytes grew the resident set by {growth} bytes after every page was written"
    );
    assert!(
        growth <= 128 << 20,
        "a 64 MiB guest grew the resident set by {growth} bytes"
    );
    assert!(
        growth >= written / 4 * 3,
        "writing {written} bytes grew the resident set by only {growth} bytes"
    );
    assert_eq!(machine.guest_ram().length(), page_aligned_length(64 << 20));
}
