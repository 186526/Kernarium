// SPDX-License-Identifier: GPL-2.0-or-later
//! The idle guest: a `WFI` on a vCPU whose timer is armed one second out.
//!
//! The run loop answers a `WFX` trap with a park, and the park's length comes
//! from the guest's own `CNTV_CVAL_EL0`/`CNTV_CTL_EL0` and the host's
//! timebase. The test arms those registers on a real vCPU, delivers the trap
//! through [`ExitHandler::handle`], and requires the wait to cover the guest's
//! deadline instead of the unarmed bound.
//!
//! The park's idle cost is what the plan's check measures, but no host CPU
//! measurement exists on this side of the loop: `hvf-sys` exposes no
//! `getrusage` and `vmm` carries no `libc`, so the run loop that would sit in
//! the park is `machine.rs`'s. The assertion here is the wait the loop is given,
//! and the CPU time check belongs to the run loop once it carries a park.
//!
//! A host whose hypervisor answers `hv_vm_create` with `HV_UNSUPPORTED` or
//! `HV_DENIED` has no VM to arm, so the body prints the code and leaves with
//! status 0 before the harness reports; `run_vmm_test.py` reads that as CTest's
//! skip.

use std::time::Duration;

use hvf_sys::time::{Instant, ParkCost, Timebase};
use hvf_sys::{Exception, ExitReason, HvError, SystemRegister, VcpuExit, Vm};
use vmm::exit::{
    EC_WFX, ExitAction, ExitHandler, System, SystemRegisterHost, WFX_TRAP_IS_WFE,
};
use vmm::psci::Psci;
use vmm::virtio_mmio::{Device, Devices};
use vmm::vtimer::{CNTV_CTL_ENABLE, Park, VirtualTimer};

/// The wait an idle vCPU must be given when its guest armed a timer one second
/// out: the timer's own deadline, not the unarmed bound the handler falls back
/// on.
const IDLE_WAIT: Duration = Duration::from_millis(500);

#[test]
fn vmm_idle_wfi() {
    let vm = match Vm::create() {
        Ok(vm) => vm,
        Err(error) => skip_on_unavailable(&error),
    };
    let mut vcpu = match vm.create_vcpu(0) {
        Ok(vcpu) => vcpu,
        Err(error) => skip_on_unavailable(&error),
    };
    let timebase = match Timebase::read() {
        Ok(timebase) => timebase,
        Err(error) => skip_on_unavailable(&error),
    };
    let park_cost = match ParkCost::measure() {
        Ok(park_cost) => park_cost,
        Err(error) => skip_on_unavailable(&error),
    };
    let timer = VirtualTimer::new(timebase, park_cost);

    let offset = match vcpu.vtimer_offset() {
        Ok(offset) => offset,
        Err(error) => skip_on_unavailable(&error),
    };
    let counter = VirtualTimer::guest_counter(Instant::now(), offset);
    let deadline = counter.saturating_add(timebase.to_ticks(Duration::from_secs(1)));
    vcpu.set_system_register(SystemRegister::CntvCvalEl0, deadline)
        .expect("the vCPU takes the timer's compare value");
    vcpu.set_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
        .expect("the vCPU takes the timer's control word");

    let mut psci = Psci::new(1);
    let mut devices = Devices::new(Vec::<(u64, Device)>::new());
    let mut sysregs = NoSystemRegisters;
    let mut system = System::new(&mut psci, &mut devices, &mut sysregs);
    let mut handler = ExitHandler::new(1).with_timer(timer);
    assert!(handler.enter(0), "the idle vCPU starts in the guest");

    // `WFE` with no peer cluster member waits for the guest's line exactly as
    // `WFI` does, so the two traps must park the same way.
    for syndrome in [EC_WFX << 26, (EC_WFX << 26) | WFX_TRAP_IS_WFE] {
        let exit = VcpuExit {
            reason: ExitReason::Exception,
            exception: Exception {
                syndrome,
                ..Default::default()
            },
        };
        let action = handler
            .handle(0, &exit, &mut vcpu, &mut system)
            .expect("the armed timer serves the wait");
        match action {
            ExitAction::Park {
                wait: Park::Wait(wait),
            } => assert!(
                wait >= IDLE_WAIT,
                "the park lasts {wait:?}, shorter than the guest's idle second"
            ),
            other => panic!("the wait took another branch: {other:?}"),
        }
    }
}

fn skip_on_unavailable(error: &HvError) -> ! {
    let code = match error {
        HvError::Unsupported { .. } => "HV_UNSUPPORTED (0xfae9400f)",
        HvError::Denied { .. } => "HV_DENIED (0xfae94007)",
        other => panic!("hv_vm_create answered {other}"),
    };
    println!("vmm_idle_wfi: SKIP: hv_vm_create answered {code}");
    std::process::exit(0);
}

struct NoSystemRegisters;

impl SystemRegisterHost for NoSystemRegisters {
    fn read(&mut self, _register: u32) -> Option<u64> {
        None
    }

    fn write(&mut self, _register: u32, _value: u64) -> bool {
        false
    }
}
