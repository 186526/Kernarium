// SPDX-License-Identifier: GPL-2.0-or-later
//! The `check-hvf` test `vmm-boot-protocol`: the loader places a synthetic
//! `ET_DYN` aarch64 image and the tree the guest boots against, and the first
//! vCPU's registers carry the entry, the tree address and the exception state
//! the boot protocol names.
//!
//! `vmm_boot_protocol` is the name `run_vmm_test.py` dispatches. On a host
//! whose `hv_vm_create` answers `HV_UNSUPPORTED` or `HV_DENIED` it prints that
//! code and leaves the process before the harness reports, which is the only
//! skip path the runner accepts, so this target holds that one test. The
//! placement and the tree are checked with no VM by `boot_placement.rs`.

mod boot_support;

use std::process;

use hvf_sys::{HvError, Register};
use vmm::loader::EntryRegisters;
use vmm::machine::{Machine, MachineConfig};

use boot_support::{RAM_SIZE, check_placement};

/// The skip path: the host has no hypervisor, so the body reports the code and
/// leaves before the harness prints a verdict.
fn leave_if_the_host_has_no_hypervisor(error: &HvError) -> ! {
    match error {
        HvError::Unsupported { call } => {
            println!("vmm-boot-protocol: {call} answered HV_UNSUPPORTED (0xfae9_400f)");
            process::exit(0);
        }
        HvError::Denied { call, code } => {
            println!("vmm-boot-protocol: {call} answered HV_DENIED ({code:#x})");
            process::exit(0);
        }
        HvError::Failed { call, code } => {
            panic!("{call} failed with {code:#x}, which is not a host limitation")
        }
        HvError::NoHandle { call } => {
            panic!("{call} succeeded but answered with no handle, which is not a host limitation")
        }
    }
}

fn machine() -> Machine {
    let config = MachineConfig {
        guest_ram_bytes: RAM_SIZE,
        vcpu_count: 2,
        ..MachineConfig::default()
    };
    match Machine::create(config) {
        Ok(machine) => machine,
        // Only the two documented answers mean the host cannot carry a VM.
        Err(vmm::Error::Hypervisor(error)) => leave_if_the_host_has_no_hypervisor(&error),
        Err(other) => panic!("the machine could not be built: {other}"),
    }
}

/// The `check-hvf` check: the placement, then the registers the boot protocol
/// sets, written to and read back from a real vCPU.
#[test]
fn vmm_boot_protocol() {
    let layout = check_placement();

    // The VM the registers belong to. A host that cannot create one leaves on
    // its documented skip path before any register is claimed.
    let machine = machine();
    assert_eq!(machine.vcpus().len(), 2);

    let registers = EntryRegisters::for_layout(&layout);
    let vcpu = &machine.vcpus()[0];
    for (register, value) in [
        (Register::Pc, registers.pc),
        (Register::X(0), registers.x0),
        (Register::X(1), registers.x1),
        (Register::X(2), registers.x2),
        (Register::X(3), registers.x3),
        (Register::Pstate, registers.pstate),
    ] {
        vcpu.set_register(register, value)
            .unwrap_or_else(|error| panic!("{register:?} could not be written: {error}"));
    }
    for (register, value) in [
        (Register::Pc, registers.pc),
        (Register::X(0), registers.x0),
        (Register::X(3), registers.x3),
        (Register::Pstate, registers.pstate),
    ] {
        let read_back = vcpu
            .get_register(register)
            .unwrap_or_else(|error| panic!("{register:?} could not be read: {error}"));
        assert_eq!(read_back, value, "{register:?} did not keep its value");
    }

    eprintln!(
        "vmm-boot-protocol: image at {:#x}, tree at {:#x} in X0, entry {:#x}",
        layout.base, layout.fdt_address, layout.entry
    );
}
