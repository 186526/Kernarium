// SPDX-License-Identifier: GPL-2.0-or-later
//! The idle guest: a `WFI` on a vCPU whose timer is armed one second out.
//!
//! The run loop answers a `WFX` trap with a park, and the park's length comes
//! from the guest's own `CNTV_CVAL_EL0`/`CNTV_CTL_EL0` and the host's
//! timebase. The test delivers the trap through [`ExitHandler::handle`] and
//! requires the wait to cover the guest's deadline instead of the unarmed
//! bound. It runs that twice: against a scripted vCPU, which every host can
//! do, and against a real vCPU whose timer registers this process programs,
//! which a host without a hypervisor skips.
//!
//! A `WFE` with no peer vCPU in its cluster waits for a line exactly as `WFI`
//! does, so both park. One whose cluster carries a peer is completed at once:
//! a peer sets its event register without trapping, and only a further run can
//! observe it.
//!
//! The park's idle cost is what the plan's check measures, but no host CPU
//! measurement exists on this side of the loop: `hvf-sys` exposes no
//! `getrusage` and `vmm` carries no `libc`, so the run loop that would sit in
//! the park is `machine.rs`'s. The assertion here is the wait the loop is
//! given, and the CPU time check belongs to the run loop once it carries a
//! park.
//!
//! A host whose hypervisor answers `hv_vm_create` with `HV_UNSUPPORTED` or
//! `HV_DENIED` has no VM to arm, so the body prints the code and leaves with
//! status 0 before the harness reports; `run_vmm_test.py` reads that as CTest's
//! skip.

use std::time::Duration;

use hvf_sys::time::{Instant, ParkCost, Ticks, Timebase};
use hvf_sys::{Exception, ExitReason, HvError, Register, SystemRegister, VcpuExit, Vm};
use vmm::exit::{
    EC_WFX, ExitAction, ExitContext, ExitHandler, System, SystemRegisterHost, WFX_TRAP_IS_WFE,
};
use vmm::psci::Psci;
use vmm::virtio_mmio::{Device, Devices};
use vmm::vtimer::{CNTV_CTL_ENABLE, Park, VirtualTimer};

/// The wait an idle vCPU must be given when its guest armed a timer one second
/// out: the timer's own deadline, not the unarmed bound the handler falls back
/// on.
const IDLE_WAIT: Duration = Duration::from_millis(500);

/// The second the guest arms its timer for.
const IDLE_SECOND: Duration = Duration::from_secs(1);

/// Where the scripted vCPU's `PC` sits, so the advance the handler makes is
/// visible in its recorded writes.
const SCRIPTED_PC: u64 = 0x4000;

#[test]
fn vmm_idle_wfi() {
    idle_wfi_scripted();
    println!(
        "vmm_idle_wfi: the scripted WFI and the WFE with no peer park for at least {IDLE_WAIT:?}; a WFE with a peer runs again"
    );
    // The same wait against a real vCPU, whose timer registers this process
    // programs. A host with no hypervisor cannot build one.
    idle_wfi_on_a_real_vcpu();
}

/// The park decision on a vCPU that needs nothing from the hypervisor.
fn idle_wfi_scripted() {
    let mut wfi = ScriptedVcpu::default()
        .with_register(Register::Pc, SCRIPTED_PC)
        .with_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
        .with_system_register(SystemRegister::CntvCvalEl0, idle_deadline());
    let action = wait_for(
        &ExitHandler::new(1).with_timer(timer()),
        0,
        &mut wfi,
        wfi_exit(),
    );
    assert_park(action, "the scripted WFI");
    // The handler reads `PC` and the two timer registers, and writes back only
    // the `PC` it advanced.
    assert_eq!(wfi.reads, [Register::Pc]);
    assert_eq!(
        wfi.system_reads,
        [SystemRegister::CntvCtlEl0, SystemRegister::CntvCvalEl0]
    );
    assert_eq!(wfi.writes, [Register::Pc]);
    assert_eq!(wfi.register(Register::Pc), SCRIPTED_PC + 4);

    let mut wfe = ScriptedVcpu::default()
        .with_register(Register::Pc, SCRIPTED_PC)
        .with_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
        .with_system_register(SystemRegister::CntvCvalEl0, idle_deadline());
    let action = wait_for(
        &ExitHandler::new(1).with_timer(timer()),
        0,
        &mut wfe,
        wfe_exit(),
    );
    assert_park(action, "the scripted WFE with no peer");

    // With a powered-on peer in its cluster the event can be set without a
    // trap, so the vCPU runs again rather than waiting on a timer it need not
    // reach.
    let mut psci = Psci::new(2);
    psci.call(0, vmm::psci::smc32::CPU_ON, [1, 0x8000_0000, 0]);
    let mut peer = ScriptedVcpu::default().with_register(Register::Pc, SCRIPTED_PC);
    let action = wait_for_in(
        &ExitHandler::new(2).with_timer(timer()),
        0,
        &mut peer,
        wfe_exit(),
        &mut psci,
    );
    assert_eq!(
        action,
        ExitAction::Resume,
        "a WFE with a peer in its cluster runs again"
    );
    assert_eq!(peer.writes, [Register::Pc]);
    assert!(
        peer.system_reads.is_empty(),
        "the completed WFE reads no timer register: {:?}",
        peer.system_reads
    );
}

/// The park a WFI and a WFE with no peer take on a real vCPU.
fn idle_wfi_on_a_real_vcpu() {
    let vm = match Vm::create() {
        Ok(vm) => vm,
        Err(error) => skip_on_unavailable(&error),
    };
    let mut vcpu = match vm.create_vcpu(0) {
        Ok(vcpu) => vcpu,
        Err(error) => skip_on_unavailable(&error),
    };
    let timer = match resident_timer() {
        Ok(timer) => timer,
        Err(vmm::Error::Hypervisor(error)) => skip_on_unavailable(&error),
        Err(other) => panic!("the host's timer cannot be measured: {other}"),
    };
    let offset = match vcpu.vtimer_offset() {
        Ok(offset) => offset,
        Err(error) => skip_on_unavailable(&error),
    };
    let counter = VirtualTimer::guest_counter(Instant::now(), offset);
    let deadline = counter.saturating_add(timebase().to_ticks(IDLE_SECOND));
    vcpu.set_system_register(SystemRegister::CntvCvalEl0, deadline)
        .expect("the vCPU takes the timer's compare value");
    vcpu.set_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
        .expect("the vCPU takes the timer's control word");

    // The handler starts every vCPU `Exited`, so the run that follows takes no
    // state transition and reports no line of its own.
    let handler = ExitHandler::new(1).with_timer(timer);
    let mut psci = Psci::new(1);
    let mut devices = Devices::new(Vec::<(u64, Device)>::new());
    let mut sysregs = NoSystemRegisters;
    let mut system = System::new(&mut psci, &mut devices, &mut sysregs);
    for (what, exit) in [("the WFI", wfi_exit()), ("the WFE", wfe_exit())] {
        let action = handler
            .handle(0, &exit, &mut vcpu, &mut system)
            .expect("the armed timer serves the wait");
        assert_park(action, what);
    }
}

/// The host's timebase and measured park cost, or the reason `hvf-sys` could
/// not answer.
fn resident_timer() -> Result<VirtualTimer, vmm::Error> {
    let timebase = Timebase::read()?;
    VirtualTimer::new(timebase, ParkCost::measure(timebase)?)
}

/// The scripted host's timebase: 24 MHz, one tick of 125/3 ns, so a second is
/// 24 000 000 ticks.
fn timebase() -> Timebase {
    Timebase::new(24_000_000, 125, 3)
}

/// The timer a scripted vCPU parks against, whose park cost is far below the
/// idle second so the wait is a park rather than a spin.
fn timer() -> VirtualTimer {
    VirtualTimer::new(timebase(), ParkCost::new(Ticks::new(10_000)))
        .expect("the host can build a virtual timer's condition")
}

/// The counter ticks spanning the idle second a scripted guest arms. The
/// guest's compare value is a reading of its own counter, not an offset, so the
/// deadline is this much past the counter the process reads now. An absolute
/// deadline would be in the past on any host whose counter began at boot.
fn idle_ticks() -> u64 {
    timebase().to_ticks(IDLE_SECOND)
}

/// The compare value a scripted guest programs for an idle second: the current
/// counter plus the second's ticks.
fn idle_deadline() -> u64 {
    Instant::now().ticks().saturating_add(idle_ticks())
}

fn wait_for<C: ExitContext>(
    handler: &ExitHandler,
    caller: u32,
    context: &mut C,
    exit: VcpuExit,
) -> ExitAction {
    wait_for_in(handler, caller, context, exit, &mut Psci::new(1))
}

/// The same, against a PSCI state the caller owns, so a test can power a peer
/// on or off before the trap arrives.
fn wait_for_in<C: ExitContext>(
    handler: &ExitHandler,
    caller: u32,
    context: &mut C,
    exit: VcpuExit,
    psci: &mut Psci,
) -> ExitAction {
    let mut devices = Devices::new(Vec::<(u64, Device)>::new());
    let mut sysregs = NoSystemRegisters;
    let mut system = System::new(psci, &mut devices, &mut sysregs);
    handler
        .handle(caller, &exit, context, &mut system)
        .expect("the armed timer serves the wait")
}

fn assert_park(action: ExitAction, what: &str) {
    match action {
        ExitAction::Park {
            wait: Park::Wait(wait),
        } => assert!(
            wait >= IDLE_WAIT,
            "{what} lasts {wait:?}, shorter than the guest's idle second"
        ),
        other => panic!("{what} took another branch: {other:?}"),
    }
}

fn wfi_exit() -> VcpuExit {
    wait_exit(0)
}

fn wfe_exit() -> VcpuExit {
    wait_exit(WFX_TRAP_IS_WFE)
}

fn wait_exit(extra_bits: u64) -> VcpuExit {
    VcpuExit {
        reason: ExitReason::Exception,
        exception: Exception {
            syndrome: (EC_WFX << 26) | extra_bits,
            ..Default::default()
        },
    }
}

fn skip_on_unavailable(error: &HvError) -> ! {
    let code = match error {
        HvError::Unsupported { .. } => "HV_UNSUPPORTED (0xfae9400f)",
        HvError::Denied { .. } => "HV_DENIED (0xfae94007)",
        other => panic!("the real vCPU cannot be built: {other}"),
    };
    println!("vmm_idle_wfi: SKIP: hv_vm_create answered {code}");
    std::process::exit(0);
}

/// A vCPU whose registers and system registers are scripted, which records
/// every access the handler made.
#[derive(Default)]
struct ScriptedVcpu {
    registers: Vec<(Register, u64)>,
    system_registers: Vec<(SystemRegister, u64)>,
    reads: Vec<Register>,
    writes: Vec<Register>,
    system_reads: Vec<SystemRegister>,
}

impl ScriptedVcpu {
    fn with_register(mut self, register: Register, value: u64) -> Self {
        self.registers.push((register, value));
        self
    }

    fn with_system_register(mut self, register: SystemRegister, value: u64) -> Self {
        self.system_registers.push((register, value));
        self
    }

    fn register(&self, register: Register) -> u64 {
        self.registers
            .iter()
            .rev()
            .find(|(held, _)| *held == register)
            .map(|(_, value)| *value)
            .unwrap_or(0)
    }
}

impl ExitContext for ScriptedVcpu {
    fn run(&mut self) -> Result<(), HvError> {
        Ok(())
    }

    fn exit(&self) -> &VcpuExit {
        unreachable!("the scripted vCPU runs nothing")
    }

    fn get_register(&mut self, register: Register) -> Result<u64, HvError> {
        self.reads.push(register);
        Ok(self.register(register))
    }

    fn set_register(&mut self, register: Register, value: u64) -> Result<(), HvError> {
        self.writes.push(register);
        self.registers.retain(|(held, _)| *held != register);
        self.registers.push((register, value));
        Ok(())
    }

    fn get_system_register(&mut self, register: SystemRegister) -> Result<u64, HvError> {
        self.system_reads.push(register);
        Ok(self
            .system_registers
            .iter()
            .rev()
            .find(|(held, _)| *held == register)
            .map(|(_, value)| *value)
            .unwrap_or(0))
    }

    fn vtimer_offset(&mut self) -> Result<u64, HvError> {
        Ok(0)
    }

    fn request_exit(&mut self) -> Result<(), HvError> {
        Ok(())
    }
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
