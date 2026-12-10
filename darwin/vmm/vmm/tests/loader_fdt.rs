// SPDX-License-Identifier: GPL-2.0-or-later
//! The `check-hvf` test `vmm-boot-protocol`: the loader places a synthetic
//! `ET_DYN` aarch64 image and the tree the guest boots against, and the
//! registers the boot protocol sets name the entry, the tree address and the
//! exception state the layout carries.
//!
//! `vmm_boot_protocol` is the name `run_vmm_test.py` dispatches. On a host
//! whose `hv_vm_create` answers `HV_UNSUPPORTED` or `HV_DENIED` it prints that
//! code and leaves the process before the harness reports, which is the only
//! skip path the runner accepts, so this target holds that one test. The
//! placement and the tree are checked with no VM by `boot_placement.rs`; the
//! write of the registers into a live vCPU is `run_loop.rs`'s.

mod boot_support;

use std::process;

use hvf_sys::HvError;
use vmm::loader::{EntryRegisters, PSTATE_EL1H_MASKED};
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
/// sets.
///
/// The placement is the loader's own output and the registers are the values
/// the layout dictates. Writing those values into a live vCPU belongs to the
/// machine's carrier, which creates the vCPU on its own thread; the
/// `run_loop` target exercises that step, and this one asserts the placement
/// and the register values the layout names.
#[test]
fn vmm_boot_protocol() {
    let layout = check_placement();

    // The VM the registers belong to. A host that cannot create one leaves on
    // its documented skip path before any register is claimed.
    let machine = machine();
    assert_eq!(machine.vcpu_count(), 2);

    // The placement the loader reports: the entry lies inside the first
    // segment's destination, and the tree lies outside every destination.
    let first = &layout.placements[0];
    assert!(
        layout.entry >= first.guest_address
            && layout.entry < first.guest_address + first.copy_size + first.zero_size,
        "the entry {:#x} is outside the first placement at {:#x}",
        layout.entry,
        first.guest_address
    );
    assert!(
        layout.placements.iter().all(|placement| {
            layout.fdt_address < placement.guest_address
                || layout.fdt_address
                    >= placement.guest_address + placement.copy_size + placement.zero_size
        }),
        "the tree at {:#x} overlaps a placement",
        layout.fdt_address
    );

    // The registers the boot protocol sets for that layout.
    let registers = EntryRegisters::for_layout(&layout);
    assert_eq!(registers.pc, layout.entry, "PC names the entry point");
    assert_eq!(registers.x0, layout.fdt_address, "X0 names the tree");
    assert_eq!(registers.x1, 0, "X1 is zero as the boot protocol requires");
    assert_eq!(registers.x2, 0, "X2 is zero as the boot protocol requires");
    assert_eq!(registers.x3, 0, "X3 is zero as the boot protocol requires");
    assert_eq!(
        registers.pstate, PSTATE_EL1H_MASKED,
        "PSTATE is EL1h with DAIF masked"
    );
    assert_eq!(registers.pstate & 0b1111, 0b0101, "the mode is EL1h");
    assert_eq!(
        (registers.pstate >> 6) & 0xf,
        0xf,
        "every interrupt is masked"
    );

    eprintln!(
        "vmm-boot-protocol: image at {:#x}, tree at {:#x} in X0, entry {:#x}",
        layout.base, layout.fdt_address, layout.entry
    );
}
