// SPDX-License-Identifier: GPL-2.0-or-later
//! `vmm-wfi-threshold`: a deadline inside the measured park cost spins, and
//! one outside it parks.
//!
//! The test runs on a host whose hypervisor answers `hv_vm_create`. It
//! measures the park cost of that host, arms the guest's virtual timer with a
//! compare value inside that cost and asserts the wait made no park round
//! trip, then arms one outside it and asserts the wait parked. The counter,
//! the offset and both timer registers are the host's own, so the branch the
//! run loop takes is decided by the measured cost rather than a value the test
//! supplies.
//!
//! A host whose `hv_vm_create` answers `HV_UNSUPPORTED` or `HV_DENIED` prints
//! that code and leaves with status 0 before libtest prints a verdict, which
//! is what the runner reads as a skip; any other failure panics, which the
//! harness reports as the failure it is.

use std::time::Duration;

use hvf_sys::time::Instant;
use hvf_sys::{HvError, SystemRegister, Vcpu, Vm};
use vmm::vtimer::{CNTV_CTL_ENABLE, VirtualTimer, Wake};

/// The two `hv_return_t` answers that mean this host has no hypervisor.
fn skip_on_unavailable(error: &HvError) -> ! {
    let code = match error {
        HvError::Unsupported { .. } => "HV_UNSUPPORTED (0xfae9400f)",
        HvError::Denied { .. } => "HV_DENIED (0xfae94007)",
        other => panic!("the host has a hypervisor but the call failed: {other}"),
    };
    println!("vmm_wfi_threshold: SKIP: hv_vm_create answered {code}");
    std::process::exit(0)
}

/// Programs the guest's virtual timer to fire `ticks` ahead of the counter.
fn arm_timer(vcpu: &Vcpu, ticks: u64) {
    let offset = vcpu.vtimer_offset().expect("the host reports its offset");
    let counter = VirtualTimer::guest_counter(Instant::now(), offset);
    vcpu.set_system_register(SystemRegister::CntvCvalEl0, counter.saturating_add(ticks))
        .expect("the compare value is written");
    vcpu.set_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
        .expect("the control word is written");
}

#[test]
fn vmm_wfi_threshold() {
    let vm = match Vm::create() {
        Ok(vm) => vm,
        Err(error) => skip_on_unavailable(&error),
    };
    let vcpu = match vm.create_vcpu(0) {
        Ok(vcpu) => vcpu,
        Err(error) => skip_on_unavailable(&error),
    };
    let timer = VirtualTimer::measured().expect("the host measures its own park cost");
    let timebase = timer.timebase();
    let cost = timer.park_cost().ticks().get().max(1);

    // A deadline inside the measured cost: the wait spins and never parks.
    arm_timer(&vcpu, cost / 2);
    let inside = timer
        .wait(0, &vcpu, &|| false)
        .expect("the wait inside the cost is made");
    assert_eq!(inside, Wake::Expired);
    assert_eq!(
        timer.round_trips(),
        0,
        "a deadline {} ticks ahead of a {} tick park cost must not park",
        cost / 2,
        cost
    );

    // A deadline outside it, by at least a millisecond so the park is not
    // decided by the few microseconds the setup takes: the wait parks.
    let above = cost
        .saturating_mul(64)
        .max(timebase.to_ticks(Duration::from_millis(1)));
    arm_timer(&vcpu, above);
    let outside = timer
        .wait(0, &vcpu, &|| false)
        .expect("the wait outside the cost is made");
    assert_eq!(outside, Wake::Expired);
    assert_eq!(
        timer.round_trips(),
        1,
        "a deadline {} ticks ahead of a {} tick park cost must park once",
        above,
        cost
    );
}
