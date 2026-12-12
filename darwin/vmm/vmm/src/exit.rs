// SPDX-License-Identifier: GPL-2.0-or-later
//! What the run loop does with each reason a vCPU stops.
//!
//! `hv_vcpu_run` answers one exit at a time, and the record it leaves says why.
//! The classes here are the ones a standard arm64 guest produces: an `HVC` for
//! PSCI, a stage-2 data abort for MMIO, a `WFX` for WFE and WFI, a trapped
//! system register for the CPU interface, and the timer and cancel reasons the
//! library reports on its own.
//!
//! One step of the loop is: [`ExitHandler::enter`], `hv_vcpu_run`, then
//! [`ExitHandler::exited`] with [`ExitHandler::handle`] on the record the run
//! left. The handler reaches the vCPU through [`ExitContext`], which is what
//! lets the read and write set of each exit class be asserted without a
//! hypervisor: only the accessors a handler calls reach the vCPU.
//!
//! The handler also keeps one state per vCPU. A line that arrives for a vCPU
//! inside `hv_vcpu_run` ends that run with `hv_vcpus_exit`; a line for a parked
//! vCPU is recorded, and its condition signalled, so that wait returns; a line
//! for an idle vCPU is recorded and observed by its next run, which costs no
//! hypervisor call.
//!
//! Two callers reach that state: a carrier's exit loop, through
//! [`ExitContext`], and the thread that watches the call descriptors, through
//! [`WakeTarget`]. Both record the vCPU's pending bit, which is why it is
//! atomic: the watch sets it while a carrier clears it on its way into
//! `hv_vcpu_run`. The bits live in [`PendingLines`], which a park predicate
//! reads without the handler's lock.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use hvf_sys::time::Instant;
use hvf_sys::{ExitReason, HvError, Register, SystemRegister, Vcpu, VcpuExit};

use crate::machine::RunEnd;
use crate::psci::{CpuState, Psci, PsciAction};
use crate::virtio_mmio::{AccessError, Completion, Devices, Served};
use crate::vtimer::{
    CNTV_CTL_ENABLE, CNTV_CTL_IMASK, Park, TimerRegisters, UNARMED_TIMER_PARK, VirtualTimer,
};

/// `ESR_EL2.EC` for `SVC` from a lower exception level.
pub const EC_SVC64: u64 = 0x15;
/// `ESR_EL2.EC` for `HVC` from a lower exception level.
pub const EC_AA64_HVC: u64 = 0x16;
/// `ESR_EL2.EC` for a trapped `MSR`/`MRS`.
pub const EC_SYSTEMREGISTERTRAP: u64 = 0x18;
/// `ESR_EL2.EC` for a data abort from a lower exception level.
pub const EC_DATAABORT: u64 = 0x24;
/// `ESR_EL2.EC` for a data abort with a stage-2 fault.
pub const EC_DATAABORT_STAGE2: u64 = 0x25;
/// `ESR_EL2.EC` for `WFE` or `WFI`.
pub const EC_WFX: u64 = 0x01;
/// `ESR_EL2.EC` for a trapped instruction the guest should not have run.
pub const EC_UNKNOWN: u64 = 0x00;

/// `ESR_EL2.ISS` bit 0 of a `WFX` trap: the trap came from `WFE`.
pub const WFX_TRAP_IS_WFE: u64 = 1 << 0;

/// Whether a `WFX` trap came from `WFE` rather than `WFI`.
pub fn wait_is_wfe(syndrome: u64) -> bool {
    syndrome & WFX_TRAP_IS_WFE != 0
}

/// `ESR_EL2.ISS.ISV` of a data abort: the instruction syndrome is valid, so
/// the access can be emulated.
pub const DABORT_ISS_ISV: u64 = 1 << 24;
/// `ESR_EL2.ISS.SSE` of a data abort: the load sign-extends its result.
pub const DABORT_ISS_SSE: u64 = 1 << 21;
/// `ESR_EL2.ISS.CM` of a data abort: the abort is a cache-maintenance access.
pub const DABORT_ISS_CM: u64 = 1 << 8;

/// `ESR_EL2.ISS` shift of a data abort's transfer register number.
pub const DABORT_ISS_SRT_SHIFT: u64 = 16;

/// The shift of an `MSR`/`MRS` system-register encoding's `op0`.
pub const SYSREG_OP0_SHIFT: u64 = 20;
/// The shift of an `MSR`/`MRS` system-register encoding's `op2`.
pub const SYSREG_OP2_SHIFT: u64 = 17;
/// The shift of an `MSR`/`MRS` system-register encoding's `op1`.
pub const SYSREG_OP1_SHIFT: u64 = 14;
/// The shift of an `MSR`/`MRS` system-register encoding's `CRn`.
pub const SYSREG_CRN_SHIFT: u64 = 10;
/// The shift of an `MSR`/`MRS` system-register encoding's `CRm`.
pub const SYSREG_CRM_SHIFT: u64 = 1;

/// The field mask of an `MSR`/`MRS` system-register encoding.
pub const SYSREG_MASK: u64 = sysreg(0b11, 0b111, 0b1111, 0b1111, 0b111);

/// The `MSR`/`MRS` encoding of one system register, as `ESR_EL2.ISS` carries
/// it in a trapped access.
pub const fn sysreg(op0: u64, op1: u64, crn: u64, crm: u64, op2: u64) -> u64 {
    (op0 << SYSREG_OP0_SHIFT)
        | (op2 << SYSREG_OP2_SHIFT)
        | (op1 << SYSREG_OP1_SHIFT)
        | (crn << SYSREG_CRN_SHIFT)
        | (crm << SYSREG_CRM_SHIFT)
}

/// The exit classes the run loop dispatches on.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ExitClass {
    /// An `HVC`, which is how the guest calls PSCI.
    Hvc,
    /// A stage-2 data abort, whose faulting address names an MMIO window or
    /// an unmapped page.
    DataAbort,
    /// A `WFE` or `WFI`, which parks the vCPU rather than spinning it.
    WaitForEventOrInterrupt,
    /// A trapped system register, which is the CPU interface's path.
    SystemRegisterTrap,
    /// The guest's virtual timer reached its deadline.
    VirtualTimer,
    /// The run was ended by `hv_vcpus_exit`.
    Canceled,
    /// A reason this build does not dispatch on.
    Unknown(u64),
}

impl ExitClass {
    /// The class an exit record names.
    pub fn of(exit: &VcpuExit) -> Self {
        match exit.reason {
            ExitReason::Exception => Self::of_exception(exit.exception.syndrome),
            ExitReason::VtimerActivated => ExitClass::VirtualTimer,
            ExitReason::Canceled => ExitClass::Canceled,
            ExitReason::Unknown => ExitClass::Unknown(exit.exception.syndrome),
        }
    }

    /// The class an exception class names.
    pub fn of_exception(syndrome: u64) -> Self {
        match exception_class(syndrome) {
            EC_AA64_HVC => ExitClass::Hvc,
            EC_DATAABORT | EC_DATAABORT_STAGE2 => ExitClass::DataAbort,
            EC_WFX => ExitClass::WaitForEventOrInterrupt,
            EC_SYSTEMREGISTERTRAP => ExitClass::SystemRegisterTrap,
            other => ExitClass::Unknown(other),
        }
    }
}

/// The exception class an `ESR_EL2` value carries in bits 31:26.
pub fn exception_class(syndrome: u64) -> u64 {
    (syndrome >> 26) & 0x3f
}

/// Whether a data abort's syndrome says the abort is a write.
pub fn data_abort_is_write(syndrome: u64) -> bool {
    (syndrome >> 6) & 1 == 1
}

/// The access width a data abort reports, in bytes, as bits 23:22 encode it.
pub fn data_abort_width(syndrome: u64) -> usize {
    1 << ((syndrome >> 22) & 0x3)
}

/// Whether a data abort carries the instruction syndrome its emulation needs.
pub fn data_abort_has_syndrome(syndrome: u64) -> bool {
    syndrome & DABORT_ISS_ISV != 0
}

/// Whether a data abort's load sign-extends its result to the register width.
pub fn data_abort_is_sign_extending(syndrome: u64) -> bool {
    syndrome & DABORT_ISS_SSE != 0
}

/// Whether a data abort names a cache-maintenance access, which moves no
/// data and only advances the instruction.
pub fn data_abort_is_cache_maintenance(syndrome: u64) -> bool {
    syndrome & DABORT_ISS_CM != 0
}

/// The register a data abort's access transfers through, where 31 names the
/// zero register.
pub fn data_abort_register(syndrome: u64) -> u8 {
    ((syndrome >> DABORT_ISS_SRT_SHIFT) & 0x1f) as u8
}

/// Whether a trapped system register is read by the guest's `MRS`.
pub fn system_register_trap_is_read(syndrome: u64) -> bool {
    syndrome & 1 != 0
}

/// The general-purpose register a trapped system register access transfers
/// through, where 31 names the zero register.
pub fn system_register_trap_register(syndrome: u64) -> u8 {
    ((syndrome >> 5) & 0x1f) as u8
}

/// The `MSR`/`MRS` encoding of the system register a trap names.
pub fn system_register_trap_number(syndrome: u64) -> u32 {
    (syndrome & SYSREG_MASK) as u32
}

/// What the run loop does after a handler returns.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ExitAction {
    /// Re-enter the guest.
    Resume,
    /// Park the vCPU until a line arrives, the guest's timer expires or the
    /// run loop is asked to stop.
    Park {
        /// How long the park waits, as `vtimer` decides it.
        wait: Park,
    },
    /// The vCPU powered itself down and waits for `PSCI_CPU_ON`.
    Off,
    /// A device notified one of its queues. The run loop raises the SPI the
    /// device's window states; one assertion covers every queue that notified
    /// since the last run.
    Notify {
        /// The index of the device that notified.
        device: usize,
    },
    /// A device cleared the last bit of its interrupt status, so the line the
    /// run loop raised may be lowered.
    Lower {
        /// The index of the device that acknowledged.
        device: usize,
    },
    /// Start the vCPU `mpidr` names at `entry`, with `context_id` in its `X0`.
    Start {
        /// The `MPIDR` affinity the guest asked for.
        mpidr: u64,
        /// The address the target vCPU starts at.
        entry: u64,
        /// The value the target vCPU reads in `X0`.
        context_id: u64,
    },
    /// End the run, with the reason the guest gave.
    End(RunEnd),
}

/// One vCPU's place in the run loop.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum VcpuState {
    /// The vCPU is inside `hv_vcpu_run`.
    InGuest,
    /// The vCPU has returned from its run and is not parked.
    Exited,
    /// The vCPU waits on its condition for a line or a deadline.
    Parked,
}

/// What the run loop does for a line that arrived for a vCPU.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Wake {
    /// The vCPU is inside `hv_vcpu_run`: end the run with `hv_vcpus_exit`.
    RequestExit,
    /// The vCPU is parked: signal its condition. No `hv_vcpus_exit` is sent.
    WakeParked,
    /// The vCPU has already returned from its run: the line waits for its
    /// next run.
    Deferred,
}

/// Why an exit could not be carried out.
#[derive(Debug, thiserror::Error)]
pub enum ExitFault {
    /// A hypervisor call answered something other than success.
    #[error(transparent)]
    Hypervisor(#[from] HvError),
    /// The guest's data abort carries no instruction syndrome, so the access
    /// cannot be emulated.
    #[error("the guest's data abort carries no instruction syndrome")]
    NoSyndrome,
    /// The device transport refused the access.
    #[error("the guest's {width}-byte access at {address:#x} failed: {source}")]
    Device {
        /// The faulting guest physical address.
        address: u64,
        /// The access width in bytes.
        width: usize,
        /// What the transport answered.
        #[source]
        source: AccessError,
    },
    /// The access names a device's configuration space, which the device
    /// itself answers.
    #[error("device {device} answers its configuration space at offset {offset:#x}")]
    DeviceConfig {
        /// The index of the device behind the window.
        device: usize,
        /// The offset inside the configuration space.
        offset: u64,
    },
    /// The transport answered with a completion the run loop cannot act on.
    #[error("the transport answered {completion:?}, which this access cannot carry")]
    UnexpectedCompletion {
        /// What the transport answered.
        completion: Completion,
    },
    /// The monitor carries no implementation of the trapped register.
    #[error("the monitor carries no system register {register:#x}")]
    UnknownSystemRegister {
        /// The `MSR`/`MRS` encoding the trap named.
        register: u32,
    },
    /// The exception class is one this build does not handle.
    #[error("the guest took an exception class this build does not handle: {exception_class:#x}")]
    Unhandled {
        /// The `ESR_EL2.EC` value.
        exception_class: u64,
    },
}

/// The vCPU calls an exit handler makes.
///
/// The production implementation is [`Vcpu`]; a test supplies a recording one
/// so the read and write set of each exit class is asserted without a
/// hypervisor.
pub trait ExitContext {
    /// Runs the guest until it exits.
    fn run(&mut self) -> Result<(), HvError>;

    /// The record the last run filled.
    fn exit(&self) -> VcpuExit;

    /// Reads a general-purpose register.
    fn get_register(&mut self, register: Register) -> Result<u64, HvError>;

    /// Writes a general-purpose register.
    fn set_register(&mut self, register: Register, value: u64) -> Result<(), HvError>;

    /// Reads a system register.
    fn get_system_register(&mut self, register: SystemRegister) -> Result<u64, HvError>;

    /// The host's `CNTVOFF_EL2`, which maps the host counter onto the guest's.
    fn vtimer_offset(&mut self) -> Result<u64, HvError>;

    /// Ends the vCPU's run, which is how a line reaches a vCPU that is inside
    /// `hv_vcpu_run`.
    fn request_exit(&mut self) -> Result<(), HvError>;
}

/// The vCPU calls an exit handler makes for a line that arrives from outside
/// the carrier's own loop.
///
/// [`ExitContext`] carries the calls a handler makes on the vCPU whose exit it
/// is carrying out; this carries the two that reach another vCPU, which is
/// what the thread watching the call descriptors has. A test supplies a
/// recording implementation so the wake a readiness causes is asserted without
/// a hypervisor; the run supplies the machine's identifiers and timer.
pub trait WakeTarget {
    /// Ends vCPU `index`'s run, which is how a line reaches a vCPU that is
    /// inside `hv_vcpu_run`.
    fn request_exit(&mut self, index: u32) -> crate::Result<()>;

    /// Signals the condition vCPU `index` parks on, which is how a line
    /// reaches a parked vCPU without a hypervisor call.
    fn signal_park(&mut self, index: u32) -> crate::Result<()>;
}

impl ExitContext for Vcpu {
    fn run(&mut self) -> Result<(), HvError> {
        Vcpu::run(self)
    }

    fn exit(&self) -> VcpuExit {
        Vcpu::exit(self)
    }

    fn get_register(&mut self, register: Register) -> Result<u64, HvError> {
        Vcpu::get_register(self, register)
    }

    fn set_register(&mut self, register: Register, value: u64) -> Result<(), HvError> {
        Vcpu::set_register(self, register, value)
    }

    fn get_system_register(&mut self, register: SystemRegister) -> Result<u64, HvError> {
        Vcpu::get_system_register(self, register)
    }

    fn vtimer_offset(&mut self) -> Result<u64, HvError> {
        Vcpu::vtimer_offset(self)
    }

    fn request_exit(&mut self) -> Result<(), HvError> {
        Vcpu::request_exit(self)
    }
}

/// The system registers the CPU interface traps, as the interrupt controller
/// that owns them implements them.
pub trait SystemRegisterHost {
    /// The value a trapped read of `register` returns, or `None` when the
    /// monitor does not carry the register.
    fn read(&mut self, register: u32) -> Option<u64>;

    /// Records a trapped write of `value` to `register`, answering whether the
    /// monitor carries the register.
    fn write(&mut self, register: u32, value: u64) -> bool;
}

/// The parts of the machine an exit handler reaches beyond its own vCPU.
pub struct System<'a> {
    /// The PSCI handler, which owns each vCPU's power state.
    pub psci: &'a mut Psci,
    /// The device windows a data abort decodes against.
    pub devices: &'a mut Devices,
    /// The interrupt controller's trapped register set.
    pub sysregs: &'a mut dyn SystemRegisterHost,
}

impl<'a> System<'a> {
    /// The machine state an exit handler serves.
    pub fn new(
        psci: &'a mut Psci,
        devices: &'a mut Devices,
        sysregs: &'a mut dyn SystemRegisterHost,
    ) -> Self {
        System {
            psci,
            devices,
            sysregs,
        }
    }
}

/// The pending bits one run records lines in.
///
/// The watch thread sets a vCPU's bit, the carrier clears it on its way into
/// `hv_vcpu_run`, and the park predicate reads it. The bits are atomic and
/// are read without the handler's mutex on purpose: the predicate runs under a
/// timer condition's mutex, and `ExitHandler::serve` takes the handler's mutex
/// and then signals that condition. A predicate that took the handler's mutex
/// would close that lock cycle, so it reads these bits directly instead.
#[derive(Debug)]
pub(crate) struct PendingLines(Vec<AtomicBool>);

impl PendingLines {
    /// The bits for a machine of `vcpu_count` vCPUs, none of them set.
    pub(crate) fn new(vcpu_count: u32) -> Self {
        PendingLines((0..vcpu_count).map(|_| AtomicBool::new(false)).collect())
    }

    /// Records a line for vCPU `index`.
    pub(crate) fn record(&self, index: u32) {
        self.0[index as usize].fetch_or(true, Ordering::AcqRel);
    }

    /// Clears the bit for vCPU `index` and answers whether a line waited.
    pub(crate) fn take(&self, index: u32) -> bool {
        self.0[index as usize].swap(false, Ordering::AcqRel)
    }

    /// Whether a line is recorded for vCPU `index`.
    pub(crate) fn waiting(&self, index: u32) -> Option<bool> {
        self.0
            .get(index as usize)
            .map(|pending| pending.load(Ordering::Acquire))
    }
}

/// The handler one vCPU's run loop keeps for its exits.
#[derive(Debug)]
pub struct ExitHandler {
    states: Vec<VcpuState>,
    pending: Arc<PendingLines>,
    timer: Option<Arc<VirtualTimer>>,
}

impl Default for ExitHandler {
    fn default() -> Self {
        ExitHandler::new(1)
    }
}

impl ExitHandler {
    /// The handler for a machine of `vcpu_count` vCPUs. Every vCPU starts
    /// `Exited`, so a line recorded before the first run waits for it.
    pub fn new(vcpu_count: u32) -> Self {
        ExitHandler {
            states: vec![VcpuState::Exited; vcpu_count as usize],
            pending: Arc::new(PendingLines::new(vcpu_count)),
            timer: None,
        }
    }

    /// The same handler, recording its lines in `pending`.
    ///
    /// A machine shares the bits with the thread watching the call
    /// descriptors, which reads them from the park predicate without taking
    /// this handler's mutex.
    pub(crate) fn with_pending(mut self, pending: Arc<PendingLines>) -> Self {
        self.pending = pending;
        self
    }

    /// The same handler, deciding its parks against the host timer it is
    /// given.
    ///
    /// A machine passes the one timer its stop path wakes, so a park and a stop
    /// share a condition; a caller that passes a timer of its own gets a park
    /// that only its own wake requests end.
    pub fn with_timer(mut self, timer: impl Into<Arc<VirtualTimer>>) -> Self {
        self.timer = Some(timer.into());
        self
    }

    /// The class of the exit the vCPU just returned with.
    pub fn classify(exit: &VcpuExit) -> ExitClass {
        ExitClass::of(exit)
    }

    /// The power state of vCPU `index`.
    pub fn state(&self, index: u32) -> Option<VcpuState> {
        self.states.get(index as usize).copied()
    }

    /// Whether a line recorded for vCPU `index` waits for its next run.
    pub fn pending(&self, index: u32) -> Option<bool> {
        self.pending.waiting(index)
    }

    /// Records that vCPU `index` is about to enter `hv_vcpu_run`, and answers
    /// whether a line waits to be observed by that run. The GIC model owns the
    /// line; the loop injects it before the run when this answers true.
    ///
    /// The bit is cleared with a swap against the watch thread's fetch-or, so
    /// a line recorded as this vCPU enters its run is either observed by that
    /// run or reported to the next `enter`, and never lost between the two.
    pub fn enter(&mut self, index: u32) -> bool {
        self.states[index as usize] = VcpuState::InGuest;
        self.pending.take(index)
    }

    /// Records that vCPU `index` has returned from `hv_vcpu_run`.
    pub fn exited(&mut self, index: u32) {
        self.states[index as usize] = VcpuState::Exited;
    }

    /// Records that vCPU `index` is parked on its condition.
    pub fn park(&mut self, index: u32) {
        self.states[index as usize] = VcpuState::Parked;
    }

    /// Records that vCPU `index` has been signalled out of a park and will run
    /// again.
    pub fn wake(&mut self, index: u32) {
        self.states[index as usize] = VcpuState::Exited;
    }

    /// Records a line for vCPU `index` and answers what its state calls for.
    ///
    /// The bit is set before the state is read, which is the order a wake
    /// needs: a carrier that enters `hv_vcpu_run` between the two sees the bit
    /// in its own [`enter`](Self::enter) and injects the line before the run
    /// rather than after it.
    fn record(&self, index: u32) -> Wake {
        self.pending.record(index);
        match self.states[index as usize] {
            VcpuState::InGuest => Wake::RequestExit,
            VcpuState::Parked => Wake::WakeParked,
            VcpuState::Exited => Wake::Deferred,
        }
    }

    /// Records a line for vCPU `index` and wakes it.
    ///
    /// A vCPU inside `hv_vcpu_run` ends that run here with `hv_vcpus_exit`. A
    /// parked one is answered [`Wake::WakeParked`] so the caller signals its
    /// condition, and an idle one gets [`Wake::Deferred`]: both observe the
    /// line on their next run, which costs no hypervisor call.
    pub fn notify<C: ExitContext>(
        &mut self,
        index: u32,
        context: &mut C,
    ) -> Result<Wake, ExitFault> {
        let wake = self.record(index);
        if wake == Wake::RequestExit {
            context.request_exit()?;
        }
        Ok(wake)
    }

    /// Records a line for vCPU `index` and wakes it through `target`.
    ///
    /// This is [`notify`](Self::notify) for a caller that reaches another
    /// vCPU rather than the one whose exit it is carrying out, which is the
    /// thread watching the call descriptors. The recording is the same, so a
    /// readiness and an in-flight exit cannot both claim the same line. A
    /// parked target has its condition signalled and an idle one is left for
    /// its next run, which is [`Wake::Deferred`].
    ///
    /// The bit is what the park predicate reads, so signalling a parked vCPU
    /// here ends its wait. The line the vCPU injects before its next run is
    /// asserted separately, by the caller: a device with a `virtio,mmio`
    /// window records it through [`Gic::assert_line`](crate::gic::Gic::assert_line)
    /// the way `notify_device` does. A vhost-user front end has no window and
    /// no interrupt number yet, so a call it delivers records only this bit
    /// and the carrier resumes without a line; the device attachment owns
    /// giving that front end a window and an interrupt number.
    ///
    /// The caller holds this handler's lock across the call. No path takes the
    /// condition's mutex or the GIC's and then this one, so a park signal made
    /// here cannot close a cycle against the carrier that is inside
    /// [`VirtualTimer::wait`](crate::vtimer::VirtualTimer::wait).
    pub fn serve<C: WakeTarget>(&mut self, index: u32, target: &mut C) -> crate::Result<Wake> {
        let wake = self.record(index);
        match wake {
            Wake::RequestExit => target.request_exit(index)?,
            Wake::WakeParked => target.signal_park(index)?,
            Wake::Deferred => {}
        }
        Ok(wake)
    }

    /// Whether some other vCPU of this one's cluster is powered on, and so can
    /// set this vCPU's event register. The tree gives each vCPU an `MPIDR`
    /// equal to its own index (`fdt.rs`), so every vCPU carries `Aff1` zero
    /// and the whole machine is one cluster.
    ///
    /// A vCPU that `PSCI_CPU_OFF` powered down is no peer: it runs nothing and
    /// sets no event, so a `WFE` that resumed on its account would trap again
    /// on the next run and spin the host core.
    fn has_peer_in_cluster(&self, caller: u32, psci: &Psci) -> bool {
        (0..self.states.len() as u32)
            .any(|index| index != caller && psci.state(index) == Some(CpuState::On))
    }

    /// Carries out the exit vCPU `caller` just returned with.
    pub fn handle<C: ExitContext>(
        &self,
        caller: u32,
        exit: &VcpuExit,
        context: &mut C,
        system: &mut System<'_>,
    ) -> Result<ExitAction, ExitFault> {
        match ExitClass::of(exit) {
            ExitClass::Hvc => Self::hvc(caller, context, system.psci),
            ExitClass::DataAbort => Self::data_abort(exit, context, system.devices),
            ExitClass::WaitForEventOrInterrupt => {
                self.wait_for_event(caller, exit, context, system.psci)
            }
            ExitClass::SystemRegisterTrap => Self::system_register(exit, context, system.sysregs),
            // The timer's own line and the mask that lets it arrive are the
            // timer model's; the loop re-enters the guest either way.
            ExitClass::VirtualTimer | ExitClass::Canceled => Ok(ExitAction::Resume),
            ExitClass::Unknown(class) => Err(ExitFault::Unhandled {
                exception_class: class,
            }),
        }
    }

    /// Answers a PSCI call. `X0` carries the function id and `X1` to `X3` the
    /// arguments the call reads. An `HVC` is not a trap the guest resumes, so
    /// `PC` is left where the run left it, past the instruction.
    fn hvc<C: ExitContext>(
        caller: u32,
        context: &mut C,
        psci: &mut Psci,
    ) -> Result<ExitAction, ExitFault> {
        let function = context.get_register(Register::X(0))?;
        let mut arguments = [0u64; 3];
        for (index, argument) in arguments
            .iter_mut()
            .enumerate()
            .take(Psci::argument_count(function))
        {
            *argument = context.get_register(Register::X(index as u8 + 1))?;
        }
        let reply = psci.call(caller, function, arguments);
        Ok(match reply.action {
            PsciAction::Continue => {
                context.set_register(Register::X(0), reply.value as u64)?;
                ExitAction::Resume
            }
            PsciAction::CpuOn {
                mpidr,
                entry,
                context_id,
            } => {
                context.set_register(Register::X(0), reply.value as u64)?;
                ExitAction::Start {
                    mpidr,
                    entry,
                    context_id,
                }
            }
            PsciAction::CpuOff => ExitAction::Off,
            PsciAction::PowerOff => ExitAction::End(RunEnd::PowerOff),
            PsciAction::Restart => ExitAction::End(RunEnd::Restart),
        })
    }

    /// Serves one stage-2 data abort from the device windows.
    fn data_abort<C: ExitContext>(
        exit: &VcpuExit,
        context: &mut C,
        devices: &mut Devices,
    ) -> Result<ExitAction, ExitFault> {
        let syndrome = exit.exception.syndrome;
        if data_abort_is_cache_maintenance(syndrome) {
            advance_pc(context)?;
            return Ok(ExitAction::Resume);
        }
        if !data_abort_has_syndrome(syndrome) {
            return Err(ExitFault::NoSyndrome);
        }
        let address = exit.exception.physical_address;
        let width = data_abort_width(syndrome);
        let target = data_abort_register(syndrome);
        if data_abort_is_write(syndrome) {
            let value = if target == 31 {
                0
            } else {
                context.get_register(Register::X(target))?
            };
            let served = devices
                .store(address, width, value as u32)
                .map_err(|source| ExitFault::Device {
                    address,
                    width,
                    source,
                })?;
            // The store is served, so the guest resumes past it whatever the
            // loop does with the line: a queue notification is not a retried
            // access.
            let action = Self::completion_action(served)?;
            advance_pc(context)?;
            return Ok(action);
        } else {
            let served = devices
                .load(address, width)
                .map_err(|source| ExitFault::Device {
                    address,
                    width,
                    source,
                })?;
            let value = match served.completion {
                Completion::Value(value) => value,
                Completion::DeviceConfig { offset } => {
                    return Err(ExitFault::DeviceConfig {
                        device: served.device,
                        offset,
                    });
                }
                completion => return Err(ExitFault::UnexpectedCompletion { completion }),
            };
            let value = if data_abort_is_sign_extending(syndrome) {
                sign_extend(value, width)
            } else {
                value
            };
            if target != 31 {
                context.set_register(Register::X(target), value)?;
            }
        }
        advance_pc(context)?;
        Ok(ExitAction::Resume)
    }

    /// Turns what a device answered a store into the action the loop takes.
    ///
    /// A queue notification for a device with no queue behind it and the
    /// acknowledge that retires a raised line both name the device, so the loop
    /// can raise or lower that device's SPI. A notification a device took is
    /// answered by the device's own line once its entries are published, and
    /// every other completion is a plain record the guest resumes from.
    fn completion_action(served: Served) -> Result<ExitAction, ExitFault> {
        Ok(match served.completion {
            Completion::Recorded | Completion::Handed { .. } => ExitAction::Resume,
            Completion::Notified { .. } => ExitAction::Notify {
                device: served.device,
            },
            Completion::Lowered => ExitAction::Lower {
                device: served.device,
            },
            Completion::DeviceConfig { offset } => {
                return Err(ExitFault::DeviceConfig {
                    device: served.device,
                    offset,
                });
            }
            completion => return Err(ExitFault::UnexpectedCompletion { completion }),
        })
    }

    /// Parks a `WFI`, and a `WFE` with no running peer to signal it.
    ///
    /// A `WFE` whose cluster carries another powered-on vCPU is completed at
    /// once, which its architecture permits: the peer sets this vCPU's event
    /// register without trapping, so the only way to observe the event is to
    /// run again, and the park would instead hold the vCPU until the guest's
    /// timer. A `WFE` with no such peer can never be signalled, so it waits for
    /// a line exactly as `WFI` does. Either wait completes only when the vCPU
    /// runs again, so the park is what keeps the host core from spinning.
    fn wait_for_event<C: ExitContext>(
        &self,
        caller: u32,
        exit: &VcpuExit,
        context: &mut C,
        psci: &Psci,
    ) -> Result<ExitAction, ExitFault> {
        advance_pc(context)?;
        if wait_is_wfe(exit.exception.syndrome) && self.has_peer_in_cluster(caller, psci) {
            return Ok(ExitAction::Resume);
        }
        let Some(timer) = self.timer.as_ref() else {
            return Ok(ExitAction::Park {
                wait: Park::Bounded(UNARMED_TIMER_PARK),
            });
        };
        let control = context.get_system_register(SystemRegister::CntvCtlEl0)?;
        // A timer the guest disabled or masked arms no line this wait can end
        // on, so the park is bounded and the registers are read again after.
        if control & (CNTV_CTL_ENABLE | CNTV_CTL_IMASK) != CNTV_CTL_ENABLE {
            return Ok(ExitAction::Park {
                wait: Park::Bounded(UNARMED_TIMER_PARK),
            });
        }
        let registers = TimerRegisters {
            compare_value: context.get_system_register(SystemRegister::CntvCvalEl0)?,
            control,
        };
        let counter = VirtualTimer::guest_counter(Instant::now(), context.vtimer_offset()?);
        // A deadline that has already passed is a line the guest takes as soon
        // as it runs again, so there is nothing to wait for.
        if registers.is_asserting_at(counter) {
            return Ok(ExitAction::Resume);
        }
        Ok(ExitAction::Park {
            wait: timer.park(registers, counter),
        })
    }

    /// Serves one trapped `MSR`/`MRS` from the interrupt controller.
    fn system_register<C: ExitContext>(
        exit: &VcpuExit,
        context: &mut C,
        sysregs: &mut dyn SystemRegisterHost,
    ) -> Result<ExitAction, ExitFault> {
        let syndrome = exit.exception.syndrome;
        let register = system_register_trap_number(syndrome);
        let target = system_register_trap_register(syndrome);
        if system_register_trap_is_read(syndrome) {
            let value = sysregs
                .read(register)
                .ok_or(ExitFault::UnknownSystemRegister { register })?;
            if target != 31 {
                context.set_register(Register::X(target), value)?;
            }
        } else {
            let value = if target == 31 {
                0
            } else {
                context.get_register(Register::X(target))?
            };
            if !sysregs.write(register, value) {
                return Err(ExitFault::UnknownSystemRegister { register });
            }
        }
        advance_pc(context)?;
        Ok(ExitAction::Resume)
    }
}

/// Advances `PC` past the instruction the guest trapped on.
fn advance_pc<C: ExitContext>(context: &mut C) -> Result<(), ExitFault> {
    let pc = context.get_register(Register::Pc)?;
    context.set_register(Register::Pc, pc.wrapping_add(4))?;
    Ok(())
}

/// `value` sign-extended from its low `width` bytes, which is what a
/// sign-extending load into an `X` register writes.
fn sign_extend(value: u64, width: usize) -> u64 {
    let bits = (width as u32) * 8;
    if bits >= 64 {
        return value;
    }
    let shift = 64 - bits;
    ((value << shift) as i64 >> shift) as u64
}

#[cfg(test)]
mod tests {
    use hvf_sys::Exception;
    use hvf_sys::hv::Error as HvFault;
    use hvf_sys::time::{ParkCost, Ticks, Timebase};

    use vm_memory::{Bytes, GuestAddress, GuestMemoryMmap};

    use super::*;
    use crate::block::{self, BlockDevice};
    use crate::net;
    use crate::virtio_mmio::{
        CONFIG_OFFSET, Device, INTERRUPT_CONFIG_CHANGE, INTERRUPT_USED_RING, MAGIC_VALUE,
        STATUS_DRIVER_OK, Served,
    };

    const WINDOW: u64 = 0x0a00_0000;

    fn exception(syndrome: u64) -> VcpuExit {
        VcpuExit {
            reason: ExitReason::Exception,
            exception: Exception {
                syndrome,
                virtual_address: 0,
                physical_address: 0,
            },
        }
    }

    fn data_abort(syndrome: u64, address: u64) -> VcpuExit {
        VcpuExit {
            reason: ExitReason::Exception,
            exception: Exception {
                syndrome: (EC_DATAABORT_STAGE2 << 26) | syndrome,
                virtual_address: 0,
                physical_address: address,
            },
        }
    }

    fn devices() -> Devices {
        Devices::new([(
            WINDOW,
            Device {
                device_id: 2,
                features: 0,
                queue_count: 1,
                queue_size: 256,
            },
        )])
    }

    const NET_MAC: [u8; 6] = [0x02, 0, 0, 0, 0, 4];

    /// A network provider the test drives without the device layer.
    #[derive(Clone, Debug, Default)]
    struct TestPackets {
        state: std::sync::Arc<std::sync::Mutex<PacketState>>,
    }

    #[derive(Debug, Default)]
    struct PacketState {
        pending: Vec<Vec<u8>>,
        written: Vec<Vec<u8>>,
        /// The writes the provider accepts before it refuses with `EAGAIN`,
        /// or `None` when it never refuses.
        write_limit: Option<usize>,
    }

    impl TestPackets {
        fn queue(&self, frame: Vec<u8>) {
            self.state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .pending
                .push(frame);
        }

        fn refuse_after(&self, writes: usize) {
            self.state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .write_limit = Some(writes);
        }

        fn written(&self) -> Vec<Vec<u8>> {
            self.state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .written
                .clone()
        }
    }

    impl net::Packets for TestPackets {
        fn open(&self) -> crate::Result<(net_sys::MacAddress, u32)> {
            Ok((net_sys::MacAddress::new(NET_MAC), 1500))
        }

        fn irq_fd(&self) -> crate::Result<i32> {
            Ok(9)
        }

        fn read(&self, buffer: &mut [u8]) -> crate::Result<usize> {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.pending.is_empty() {
                return Ok(0);
            }
            let frame = state.pending.remove(0);
            let length = frame.len().min(buffer.len());
            buffer[..length].copy_from_slice(&frame[..length]);
            Ok(length)
        }

        fn write(&self, frame: &[u8]) -> crate::Result<()> {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state
                .write_limit
                .is_some_and(|limit| state.written.len() >= limit)
            {
                return Err(crate::Error::Io(std::io::Error::from_raw_os_error(11)));
            }
            state.written.push(frame.to_vec());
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

    /// A vCPU whose registers, system registers and run exits are scripted,
    /// and which records every access a handler made.
    #[derive(Default)]
    struct Recorder {
        scripted: Vec<VcpuExit>,
        current: Option<VcpuExit>,
        registers: Vec<(Register, u64)>,
        system_registers: Vec<(SystemRegister, u64)>,
        reads: Vec<Register>,
        writes: Vec<Register>,
        system_reads: Vec<SystemRegister>,
        runs: usize,
        exits_requested: usize,
        vtimer_offset: u64,
    }

    impl Recorder {
        fn new(exit: VcpuExit) -> Self {
            Recorder {
                scripted: vec![exit],
                ..Recorder::default()
            }
        }

        fn with_register(mut self, register: Register, value: u64) -> Self {
            self.registers.push((register, value));
            self
        }

        fn with_system_register(mut self, register: SystemRegister, value: u64) -> Self {
            self.system_registers.push((register, value));
            self
        }

        fn value(&self, register: Register) -> Option<u64> {
            self.registers
                .iter()
                .rev()
                .find(|(held, _)| *held == register)
                .map(|(_, value)| *value)
        }
    }

    impl ExitContext for Recorder {
        fn run(&mut self) -> Result<(), HvFault> {
            self.runs += 1;
            self.current = Some(self.scripted.remove(0));
            Ok(())
        }

        fn exit(&self) -> VcpuExit {
            *self
                .current
                .as_ref()
                .expect("the run filled the exit record")
        }

        fn get_register(&mut self, register: Register) -> Result<u64, HvFault> {
            self.reads.push(register);
            Ok(self.value(register).unwrap_or(0))
        }

        fn set_register(&mut self, register: Register, value: u64) -> Result<(), HvFault> {
            self.writes.push(register);
            self.registers.retain(|(held, _)| *held != register);
            self.registers.push((register, value));
            Ok(())
        }

        fn get_system_register(&mut self, register: SystemRegister) -> Result<u64, HvFault> {
            self.system_reads.push(register);
            Ok(self
                .system_registers
                .iter()
                .rev()
                .find(|(held, _)| *held == register)
                .map(|(_, value)| *value)
                .unwrap_or(0))
        }

        fn vtimer_offset(&mut self) -> Result<u64, HvFault> {
            Ok(self.vtimer_offset)
        }

        fn request_exit(&mut self) -> Result<(), HvFault> {
            self.exits_requested += 1;
            Ok(())
        }
    }

    fn timer() -> VirtualTimer {
        VirtualTimer::new(
            Timebase::new(24_000_000, 125, 3),
            ParkCost::new(Ticks::new(10_000)),
        )
        .expect("the host can build a virtual timer's condition")
    }

    /// One second in the test timebase's ticks: 24 MHz, 125/3 ns per tick.
    const IDLE_TICKS: u64 = 24_000_000;

    /// A `CNTV_CVAL_EL0` value `ticks` after the counter the handler reads
    /// next. A guest programs its own counter's reading, so a fixed value is a
    /// deadline in the past on any host whose counter did not start at zero.
    fn deadline_in(ticks: u64) -> u64 {
        Instant::now().ticks().saturating_add(ticks)
    }

    #[test]
    fn each_exception_class_the_guest_produces_has_its_own_exit_class() {
        assert_eq!(ExitClass::of(&exception(EC_AA64_HVC << 26)), ExitClass::Hvc);
        assert_eq!(
            ExitClass::of(&exception(EC_DATAABORT_STAGE2 << 26)),
            ExitClass::DataAbort
        );
        assert_eq!(
            ExitClass::of(&exception(EC_WFX << 26)),
            ExitClass::WaitForEventOrInterrupt
        );
        assert_eq!(
            ExitClass::of(&exception(EC_SYSTEMREGISTERTRAP << 26)),
            ExitClass::SystemRegisterTrap
        );
    }

    #[test]
    fn the_timer_and_cancel_reasons_are_not_exceptions() {
        let timer = VcpuExit {
            reason: ExitReason::VtimerActivated,
            ..VcpuExit::default()
        };
        let canceled = VcpuExit {
            reason: ExitReason::Canceled,
            ..VcpuExit::default()
        };
        assert_eq!(ExitClass::of(&timer), ExitClass::VirtualTimer);
        assert_eq!(ExitClass::of(&canceled), ExitClass::Canceled);
    }

    #[test]
    fn a_data_aborts_direction_and_width_come_from_its_syndrome() {
        let write_of_eight_bytes = (EC_DATAABORT_STAGE2 << 26) | (0b011 << 22) | (1 << 6);
        assert!(data_abort_is_write(write_of_eight_bytes));
        assert_eq!(data_abort_width(write_of_eight_bytes), 8);

        let read_of_four = (EC_DATAABORT_STAGE2 << 26) | (0b010 << 22);
        assert!(!data_abort_is_write(read_of_four));
        assert_eq!(data_abort_width(read_of_four), 4);
    }

    #[test]
    fn a_class_this_build_does_not_dispatch_on_keeps_its_code() {
        assert_eq!(
            ExitClass::of(&exception(EC_UNKNOWN << 26)),
            ExitClass::Unknown(EC_UNKNOWN)
        );
    }

    #[test]
    fn a_system_register_encoding_round_trips_through_its_fields() {
        let icc_iar1 = sysreg(3, 0, 12, 12, 0);
        assert_eq!(system_register_trap_number(icc_iar1), icc_iar1 as u32);
        assert_eq!(icc_iar1 & SYSREG_MASK, icc_iar1);
        let syndrome = (EC_SYSTEMREGISTERTRAP << 26) | 1 | (7 << 5) | icc_iar1;
        assert!(system_register_trap_is_read(syndrome));
        assert_eq!(system_register_trap_register(syndrome), 7);
        assert_eq!(system_register_trap_number(syndrome), icc_iar1 as u32);
    }

    #[test]
    fn an_hvc_reads_x0_alone_when_the_call_takes_no_argument() {
        let exit = exception(EC_AA64_HVC << 26);
        let mut context = Recorder::new(exit).with_register(Register::X(0), 0x8400_0000);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the call is served");

        assert_eq!(action, ExitAction::Resume);
        assert_eq!(context.reads, [Register::X(0)]);
        assert_eq!(context.writes, [Register::X(0)]);
        assert_eq!(context.value(Register::X(0)), Some(0x0001_0000));
        // An HVC is not a trap the guest resumes, so the handler left PC alone.
        assert!(!context.reads.contains(&Register::Pc));
        assert!(!context.writes.contains(&Register::Pc));
    }

    #[test]
    fn an_hvc_cpu_on_reads_its_three_arguments_and_starts_the_target() {
        let exit = exception(EC_AA64_HVC << 26);
        let mut context = Recorder::new(exit)
            .with_register(Register::X(0), 0xC400_0003)
            .with_register(Register::X(1), 1)
            .with_register(Register::X(2), 0x8000_0000)
            .with_register(Register::X(3), 9);
        let mut psci = Psci::new(2);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(2)
            .handle(1, &exit, &mut context, &mut system)
            .expect("the call is served");

        assert_eq!(
            context.reads,
            [
                Register::X(0),
                Register::X(1),
                Register::X(2),
                Register::X(3)
            ]
        );
        assert_eq!(context.writes, [Register::X(0)]);
        assert_eq!(
            action,
            ExitAction::Start {
                mpidr: 1,
                entry: 0x8000_0000,
                context_id: 9
            }
        );
    }

    #[test]
    fn a_psci_call_that_takes_the_vcpu_down_writes_no_register() {
        for (function, expected) in [
            (0x8400_0002_u64, ExitAction::Off),
            (0x8400_0008, ExitAction::End(RunEnd::PowerOff)),
            (0x8400_0009, ExitAction::End(RunEnd::Restart)),
        ] {
            let exit = exception(EC_AA64_HVC << 26);
            let mut context = Recorder::new(exit).with_register(Register::X(0), function);
            let mut psci = Psci::new(1);
            let mut devices = devices();
            let mut sysregs = NoSystemRegisters;
            let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

            let action = ExitHandler::new(1)
                .handle(0, &exit, &mut context, &mut system)
                .expect("the call is served");

            assert_eq!(action, expected);
            assert!(context.writes.is_empty(), "{function:#x} wrote a register");
        }
    }

    #[test]
    fn a_device_load_writes_the_target_register_and_advances_pc() {
        let syndrome = DABORT_ISS_ISV | (0b010 << 22) | (3 << 16);
        let exit = data_abort(syndrome, WINDOW);
        let mut context = Recorder::new(exit).with_register(Register::Pc, 0x4000_0100);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the load is served");

        assert_eq!(action, ExitAction::Resume);
        // The load reads nothing but PC, writes the register it loaded into and
        // PC.
        assert_eq!(context.reads, [Register::Pc]);
        assert_eq!(context.writes, [Register::X(3), Register::Pc]);
        assert_eq!(context.value(Register::X(3)), Some(u64::from(MAGIC_VALUE)));
        assert_eq!(context.value(Register::Pc), Some(0x4000_0104));
    }

    #[test]
    fn a_signed_device_load_sign_extends_its_result() {
        // `DeviceFeatures` with the top bit set, which a sign-extending load
        // turns into a negative 64-bit value.
        let syndrome = DABORT_ISS_ISV | DABORT_ISS_SSE | (0b010 << 22) | (3 << 16);
        let exit = data_abort(syndrome, WINDOW + 0x010);
        let mut context = Recorder::new(exit).with_register(Register::Pc, 0);
        let mut psci = Psci::new(1);
        let mut devices = Devices::new([(
            WINDOW,
            Device {
                device_id: 2,
                features: 1 << 31,
                queue_count: 1,
                queue_size: 256,
            },
        )]);
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the load is served");

        assert_eq!(context.value(Register::X(3)), Some(0xffff_ffff_8000_0000));
    }

    #[test]
    fn a_device_store_reads_its_source_register_and_advances_pc() {
        let syndrome = DABORT_ISS_ISV | (0b010 << 22) | (1 << 6) | (2 << 16);
        let exit = data_abort(syndrome, WINDOW + 0x030);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000_0200)
            .with_register(Register::X(2), 0);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the store is served");

        assert_eq!(action, ExitAction::Resume);
        assert_eq!(context.reads, [Register::X(2), Register::Pc]);
        // Only PC moves: a store writes no general-purpose register back.
        assert_eq!(context.writes, [Register::Pc]);
    }

    /// The transport a driver has negotiated and started, which is the state a
    /// queue notify must be written in.
    fn ready_devices() -> Devices {
        let mut devices = devices();
        for (offset, value) in [
            (0x030, 0),
            (0x038, 256),
            (0x044, 1),
            (0x070, STATUS_DRIVER_OK),
        ] {
            devices
                .store(WINDOW + offset, 4, value)
                .expect("the driver startup store");
        }
        devices
    }

    #[test]
    fn a_queue_notify_store_advances_pc_before_the_loop_raises_the_line() {
        // A virtio driver writes `QueueNotify` and must resume past it: the
        // store was served, so leaving PC on it would trap the same address
        // forever.
        let syndrome = DABORT_ISS_ISV | (0b010 << 22) | (1 << 6) | (2 << 16);
        let exit = data_abort(syndrome, WINDOW + 0x050);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000_0200)
            .with_register(Register::X(2), 0);
        let mut psci = Psci::new(1);
        let mut devices = ready_devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the notify is served");

        assert_eq!(action, ExitAction::Notify { device: 0 });
        assert_eq!(context.value(Register::Pc), Some(0x4000_0204));
    }

    /// A block device over one temporary image, its window at `WINDOW`, and
    /// the guest memory its worker reads the rings through.
    ///
    /// The image and the memory outlive the device, so the test returns the
    /// directory that holds the image and the memory the ring was placed in.
    fn block_devices() -> (Devices, GuestMemoryMmap<()>, tempfile::TempDir) {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("block.img");
        std::fs::write(&path, vec![0_u8; 4 << 20]).expect("the image");
        let device = BlockDevice::new(vec![block::Image {
            path,
            read_only: false,
        }])
        .expect("the device opens");
        let memory =
            GuestMemoryMmap::from_ranges(&[(GuestAddress(0), 4 << 20)]).expect("guest memory");
        let mut devices = devices();
        devices.install_block(0, device);
        devices.attach_memory(memory.clone());
        (devices, memory, directory)
    }

    /// The startup stores a virtio driver writes before it notifies a queue:
    /// the queue size, its ready flag, its three ring addresses and
    /// `DRIVER_OK`. The rings point at the addresses `layout` names.
    fn start_block_driver(devices: &mut Devices, layout: block::QueueLayout) {
        for (offset, value) in [
            (0x030, 0),
            (0x038, u32::from(layout.size)),
            (0x044, 1),
            (0x080, layout.descriptor as u32),
            (0x084, (layout.descriptor >> 32) as u32),
            (0x090, layout.driver as u32),
            (0x094, (layout.driver >> 32) as u32),
            (0x0a0, layout.device as u32),
            (0x0a4, (layout.device >> 32) as u32),
            (0x070, STATUS_DRIVER_OK),
        ] {
            devices
                .store(WINDOW + offset, 4, value)
                .expect("the driver startup store");
        }
    }

    #[test]
    fn a_queue_notify_store_reaches_the_block_device_through_the_handler() {
        // The handler is the only path a guest store takes, so the entry the
        // worker publishes must appear when the store goes through
        // `ExitHandler::handle` rather than straight into `Devices::store`.
        let (mut devices, memory, _directory) = block_devices();
        let layout = block::QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        };
        start_block_driver(&mut devices, layout);
        // One flush request: a header descriptor, then the status byte the
        // device writes.
        let header = block::RequestHeader {
            request_type: block::RequestType::Flush,
            sector: 0,
        };
        let chain = [
            block::Descriptor {
                address: 0x10_0000,
                length: block::RequestHeader::SIZE as u32,
                flags: block::DESCRIPTOR_NEXT,
                next: 1,
            },
            block::Descriptor {
                address: 0x11_0000,
                length: 1,
                flags: block::DESCRIPTOR_WRITE,
                next: 0,
            },
        ];
        Bytes::write(&memory, &header.encode(), GuestAddress(0x10_0000))
            .expect("the request header");
        for (index, descriptor) in chain.iter().enumerate() {
            Bytes::write(
                &memory,
                &descriptor.encode(),
                GuestAddress(layout.descriptor + index as u64 * block::Descriptor::SIZE as u64),
            )
            .expect("the descriptor");
        }
        Bytes::write(
            &memory,
            &1_u16.to_le_bytes(),
            GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        Bytes::write(
            &memory,
            &0_u16.to_le_bytes(),
            GuestAddress(layout.driver + 4),
        )
        .expect("the available ring");

        let syndrome = DABORT_ISS_ISV | (0b010 << 22) | (1 << 6) | (2 << 16);
        let exit = data_abort(syndrome, WINDOW + 0x050);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000_0200)
            .with_register(Register::X(2), 0);
        let mut psci = Psci::new(1);
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the notify is served");

        assert_eq!(action, ExitAction::Resume);
        assert_eq!(context.value(Register::Pc), Some(0x4000_0204));
        // The device took the notification, so the line it advertises belongs
        // to the device's worker and is raised when the entry exists; a line
        // raised here would be acknowledged before its entry is readable.
        assert_eq!(
            system
                .devices
                .transport(0)
                .expect("the block transport")
                .interrupt_status(),
            0
        );
        // The worker publishes the entry after the handler returned, so the
        // test waits for it, with a deadline, rather than reading it straight
        // away. The completion itself is left for the pump to drain, because a
        // report is what tells the pump the line is now due.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        let mut used = [0_u8; 2];
        loop {
            Bytes::read(&memory, &mut used, GuestAddress(layout.device + 2))
                .expect("the used index");
            if u16::from_le_bytes(used) == 1 {
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "the worker did not publish a used entry within ten seconds"
            );
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        // The pump the run loop drives answers the window whose entry is
        // readable, and that answer is what raises the line.
        assert_eq!(devices.pump_completions(), [0]);
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .interrupt_status(),
            INTERRUPT_USED_RING
        );
    }

    #[test]
    fn a_configuration_load_through_the_handler_answers_the_devices_capacity() {
        // The configuration space of a block window is answered by the device,
        // so the load reaches the target register as the eight bytes
        // `block::Config` encodes instead of the `DeviceConfig` fault the run
        // loop raises for a device with no answer.
        let (mut devices, _memory, _directory) = block_devices();
        let syndrome = DABORT_ISS_ISV | (0b010 << 22) | (3 << 16);
        let exit = data_abort(syndrome, WINDOW + CONFIG_OFFSET);
        let mut context = Recorder::new(exit).with_register(Register::Pc, 0x4000_0100);
        let mut psci = Psci::new(1);
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the load is served");

        assert_eq!(action, ExitAction::Resume);
        let capacity = (4_u64 << 20) / block::SECTOR_SIZE;
        assert_eq!(
            context.value(Register::X(3)),
            Some(u64::from_le_bytes(capacity.to_le_bytes()))
        );
        assert_eq!(context.value(Register::Pc), Some(0x4000_0104));
    }

    /// The two windows a network device is reached through, with the device
    /// behind the second one and the guest memory it reads its rings through.
    const NET_WINDOW: u64 = 0x0a00_0200;

    fn net_devices(provider: &TestPackets) -> (Devices, GuestMemoryMmap<()>) {
        let memory =
            GuestMemoryMmap::from_ranges(&[(GuestAddress(0), 4 << 20)]).expect("guest memory");
        let mut devices = Devices::new([
            (
                WINDOW,
                Device {
                    device_id: 2,
                    features: 0,
                    queue_count: 1,
                    queue_size: 256,
                },
            ),
            (
                NET_WINDOW,
                Device {
                    device_id: net::DEVICE_ID,
                    features: net::FEATURE_MAC | net::FEATURE_STATUS | net::FEATURE_VERSION_1,
                    queue_count: net::QUEUE_COUNT,
                    queue_size: net::QUEUE_SIZE,
                },
            ),
        ]);
        devices.install_net(
            1,
            crate::net::NetDevice::with_config(
                provider.clone(),
                net::Config {
                    mac: net_sys::MacAddress::new(NET_MAC),
                    status: net::STATUS_LINK_UP,
                },
            ),
        );
        devices.attach_memory(memory.clone());
        (devices, memory)
    }

    /// The startup stores one net queue is driven through before its notify.
    fn start_net_driver(devices: &mut Devices, queue: u32, layout: &block::QueueLayout) {
        for (offset, value) in [
            (0x030, queue),
            (0x038, u32::from(layout.size)),
            (0x080, layout.descriptor as u32),
            (0x084, (layout.descriptor >> 32) as u32),
            (0x090, layout.driver as u32),
            (0x094, (layout.driver >> 32) as u32),
            (0x0a0, layout.device as u32),
            (0x0a4, (layout.device >> 32) as u32),
            (0x044, 1),
            (0x070, STATUS_DRIVER_OK),
        ] {
            devices
                .store(NET_WINDOW + offset, 4, value)
                .expect("the driver startup store");
        }
    }

    #[test]
    fn a_receive_notify_through_the_handler_returns_the_buffer_with_its_frame() {
        // The notify is a store like any other, so the used entry its drain
        // publishes must appear when the store goes through the handler and
        // the guest must resume past it.
        let provider = TestPackets::default();
        provider.queue(vec![0x77_u8; 64]);
        let (mut devices, memory) = net_devices(&provider);
        let layout = block::QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        };
        let descriptor = block::Descriptor {
            address: 0x10_0000,
            length: 2048,
            flags: block::DESCRIPTOR_WRITE,
            next: 0,
        };
        vm_memory::Bytes::write(
            &memory,
            &descriptor.encode(),
            GuestAddress(layout.descriptor),
        )
        .expect("the descriptor");
        vm_memory::Bytes::write(
            &memory,
            &1_u16.to_le_bytes(),
            GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        vm_memory::Bytes::write(
            &memory,
            &0_u16.to_le_bytes(),
            GuestAddress(layout.driver + 4),
        )
        .expect("the available ring");
        start_net_driver(&mut devices, net::RX_QUEUE, &layout);

        let syndrome = DABORT_ISS_ISV | (0b010 << 22) | (1 << 6) | (2 << 16);
        let exit = data_abort(syndrome, NET_WINDOW + 0x050);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000_0200)
            .with_register(Register::X(2), u64::from(net::RX_QUEUE));
        let mut psci = Psci::new(1);
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the notify is served");

        assert_eq!(action, ExitAction::Resume);
        assert_eq!(context.value(Register::Pc), Some(0x4000_0204));
        let mut used = [0_u8; 2];
        vm_memory::Bytes::read(&memory, &mut used, GuestAddress(layout.device + 2))
            .expect("the used index");
        assert_eq!(u16::from_le_bytes(used), 1, "the entry is published");
        assert_eq!(devices.pump_completions(), [1]);
        assert_eq!(
            devices
                .transport(1)
                .expect("the net transport")
                .interrupt_status(),
            INTERRUPT_USED_RING
        );
    }

    #[test]
    fn a_transmit_notify_through_the_handler_reaches_the_provider() {
        let provider = TestPackets::default();
        let (mut devices, memory) = net_devices(&provider);
        let layout = block::QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        };
        let mut frame = vec![0_u8; net::FrameHeader::SIZE];
        frame.extend([0x33_u8; 60]);
        vm_memory::Bytes::write(&memory, &frame, GuestAddress(0x10_0000)).expect("the frame");
        let descriptor = block::Descriptor {
            address: 0x10_0000,
            length: frame.len() as u32,
            flags: 0,
            next: 0,
        };
        vm_memory::Bytes::write(
            &memory,
            &descriptor.encode(),
            GuestAddress(layout.descriptor),
        )
        .expect("the descriptor");
        vm_memory::Bytes::write(
            &memory,
            &1_u16.to_le_bytes(),
            GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        vm_memory::Bytes::write(
            &memory,
            &0_u16.to_le_bytes(),
            GuestAddress(layout.driver + 4),
        )
        .expect("the available ring");
        start_net_driver(&mut devices, net::TX_QUEUE, &layout);

        let syndrome = DABORT_ISS_ISV | (0b010 << 22) | (1 << 6) | (2 << 16);
        let exit = data_abort(syndrome, NET_WINDOW + 0x050);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000_0200)
            .with_register(Register::X(2), u64::from(net::TX_QUEUE));
        let mut psci = Psci::new(1);
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the notify is served");

        assert_eq!(action, ExitAction::Resume);
        assert_eq!(provider.written(), [vec![0x33_u8; 60]]);
        assert_eq!(devices.pump_completions(), [1]);
    }

    #[test]
    fn a_transmit_refusal_through_the_handler_keeps_the_run_alive_and_publishes_completed_entries()
    {
        // A congested provider answers `-EAGAIN` to the second frame. The
        // refusal must stop the batch and leave the guest resumable: the first
        // frame is published, its line is raised, and the refused chain stays
        // at the head of the next readiness instead of ending the run.
        let provider = TestPackets::default();
        provider.refuse_after(1);
        let (mut devices, memory) = net_devices(&provider);
        let layout = block::QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        };
        for (head, address) in [(0_u16, 0x10_0000_u64), (1, 0x10_1000)] {
            let mut frame = vec![0_u8; net::FrameHeader::SIZE];
            frame.extend([0x33_u8; 60]);
            vm_memory::Bytes::write(&memory, &frame, GuestAddress(address)).expect("the frame");
            let descriptor = block::Descriptor {
                address,
                length: frame.len() as u32,
                flags: 0,
                next: 0,
            };
            vm_memory::Bytes::write(
                &memory,
                &descriptor.encode(),
                GuestAddress(layout.descriptor + u64::from(head) * block::Descriptor::SIZE as u64),
            )
            .expect("the descriptor");
        }
        vm_memory::Bytes::write(
            &memory,
            &2_u16.to_le_bytes(),
            GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        for head in 0_u16..2 {
            vm_memory::Bytes::write(
                &memory,
                &head.to_le_bytes(),
                GuestAddress(layout.driver + 4 + u64::from(head) * 2),
            )
            .expect("the available ring");
        }
        start_net_driver(&mut devices, net::TX_QUEUE, &layout);

        let syndrome = DABORT_ISS_ISV | (0b010 << 22) | (1 << 6) | (2 << 16);
        let exit = data_abort(syndrome, NET_WINDOW + 0x050);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000_0200)
            .with_register(Register::X(2), u64::from(net::TX_QUEUE));
        let mut psci = Psci::new(1);
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("a refused frame does not fault the access");

        assert_eq!(action, ExitAction::Resume, "the run continues");
        assert_eq!(context.value(Register::Pc), Some(0x4000_0204));
        assert_eq!(
            provider.written(),
            [vec![0x33_u8; 60]],
            "only the accepted frame reached the network"
        );
        let mut used = [0_u8; 2];
        vm_memory::Bytes::read(&memory, &mut used, GuestAddress(layout.device + 2))
            .expect("the used index");
        assert_eq!(
            u16::from_le_bytes(used),
            1,
            "the accepted frame's entry is published"
        );
        assert_eq!(devices.pump_completions(), [1]);
        assert_eq!(
            devices
                .transport(1)
                .expect("the net transport")
                .interrupt_status(),
            INTERRUPT_USED_RING,
            "the guest learns the accepted frame returned"
        );
    }

    #[test]
    fn a_net_configuration_load_answers_the_devices_bytes_instead_of_a_fault() {
        // A window with a network device behind it answers its configuration
        // space itself, so the load must reach the target register and never
        // become the `DeviceConfig` fault the run loop has no answer for.
        let provider = TestPackets::default();
        let (mut devices, _memory) = net_devices(&provider);
        let syndrome = DABORT_ISS_ISV | (0b011 << 22) | (3 << 16);
        let exit = data_abort(syndrome, NET_WINDOW + CONFIG_OFFSET);
        let mut context = Recorder::new(exit).with_register(Register::Pc, 0x4000_0100);
        let mut psci = Psci::new(1);
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the load is served");

        assert_eq!(action, ExitAction::Resume);
        let expected = net::Config {
            mac: net_sys::MacAddress::new(NET_MAC),
            status: net::STATUS_LINK_UP,
        }
        .encode();
        assert_eq!(
            context.value(Register::X(3)),
            Some(u64::from_le_bytes(expected))
        );
        assert_eq!(context.value(Register::Pc), Some(0x4000_0104));
    }

    #[test]
    fn an_acknowledge_that_lowers_a_line_advances_pc_too() {
        let syndrome = DABORT_ISS_ISV | (0b010 << 22) | (1 << 6) | (2 << 16);
        let exit = data_abort(syndrome, WINDOW + 0x064);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000_0200)
            .with_register(Register::X(2), u64::from(INTERRUPT_CONFIG_CHANGE));
        let mut psci = Psci::new(1);
        let mut devices = devices();
        devices
            .transport_mut(0)
            .expect("the block transport")
            .raise(INTERRUPT_CONFIG_CHANGE);
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the acknowledge is served");

        assert_eq!(action, ExitAction::Lower { device: 0 });
        assert_eq!(context.value(Register::Pc), Some(0x4000_0204));
    }

    #[test]
    fn a_queue_notification_asks_the_loop_to_raise_that_device_line() {
        assert_eq!(
            ExitHandler::completion_action(Served {
                device: 2,
                completion: Completion::Notified { queue: 1 },
            })
            .expect("a notification is a served access"),
            ExitAction::Notify { device: 2 }
        );
    }

    #[test]
    fn the_acknowledge_that_clears_a_device_status_asks_for_its_line_to_drop() {
        assert_eq!(
            ExitHandler::completion_action(Served {
                device: 0,
                completion: Completion::Lowered,
            })
            .expect("a lowered line is a served access"),
            ExitAction::Lower { device: 0 }
        );
    }

    #[test]
    fn a_recorded_store_resumes_the_guest() {
        assert_eq!(
            ExitHandler::completion_action(Served {
                device: 0,
                completion: Completion::Recorded,
            })
            .expect("a recorded store is a served access"),
            ExitAction::Resume
        );
    }

    #[test]
    fn a_cache_maintenance_access_only_advances_pc() {
        let exit = data_abort(DABORT_ISS_CM, WINDOW);
        let mut context = Recorder::new(exit).with_register(Register::Pc, 0x10);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the access is served");

        assert_eq!(action, ExitAction::Resume);
        assert_eq!(context.reads, [Register::Pc]);
        assert_eq!(context.writes, [Register::Pc]);
    }

    #[test]
    fn a_data_abort_without_a_syndrome_is_refused_before_any_register_is_read() {
        let exit = data_abort(0, WINDOW);
        let mut context = Recorder::new(exit);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let fault = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect_err("the access cannot be emulated");

        assert!(matches!(fault, ExitFault::NoSyndrome));
        assert!(context.reads.is_empty());
    }

    #[test]
    fn an_access_outside_every_window_names_the_transport_failure() {
        let syndrome = DABORT_ISS_ISV | (0b010 << 22);
        let exit = data_abort(syndrome, 0x1000);
        let mut context = Recorder::new(exit);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let fault = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect_err("no window covers the access");

        match fault {
            ExitFault::Device {
                address,
                width,
                source,
            } => {
                assert_eq!(address, 0x1000);
                assert_eq!(width, 4);
                assert!(matches!(source, AccessError::Unmapped));
            }
            fault => panic!("the access failed for another reason: {fault}"),
        }
    }

    #[test]
    fn a_wfi_parks_on_the_guests_timer_and_reads_only_what_it_needs() {
        let exit = exception(EC_WFX << 26);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000)
            .with_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
            .with_system_register(SystemRegister::CntvCvalEl0, deadline_in(IDLE_TICKS));
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .with_timer(timer())
            .handle(0, &exit, &mut context, &mut system)
            .expect("the wait is served");

        assert!(
            matches!(action, ExitAction::Park { wait: Park::Wait(wait) } if wait > std::time::Duration::ZERO),
            "the wait took another branch: {action:?}"
        );
        assert_eq!(context.reads, [Register::Pc]);
        assert_eq!(
            context.system_reads,
            [SystemRegister::CntvCtlEl0, SystemRegister::CntvCvalEl0]
        );
        // The instruction completes when the vCPU wakes, so PC moved past it.
        assert_eq!(context.writes, [Register::Pc]);
        assert_eq!(context.value(Register::Pc), Some(0x4004));
    }

    #[test]
    fn a_wfe_with_no_peer_to_signal_it_parks_like_a_wfi() {
        let exit = exception((EC_WFX << 26) | WFX_TRAP_IS_WFE);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0)
            .with_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
            .with_system_register(SystemRegister::CntvCvalEl0, deadline_in(IDLE_TICKS));
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .with_timer(timer())
            .handle(0, &exit, &mut context, &mut system)
            .expect("the wait is served");

        assert!(matches!(action, ExitAction::Park { .. }));
        assert_eq!(context.writes, [Register::Pc]);
    }

    #[test]
    fn a_wfe_with_a_peer_in_its_cluster_runs_again_instead_of_parking() {
        let exit = exception((EC_WFX << 26) | WFX_TRAP_IS_WFE);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000)
            .with_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
            .with_system_register(SystemRegister::CntvCvalEl0, deadline_in(IDLE_TICKS));
        let mut psci = Psci::new(2);
        // The peer is started, so it can set this vCPU's event register.
        psci.call(0, crate::psci::smc32::CPU_ON, [1, 0x8000_0000, 0]);
        assert_eq!(psci.state(1), Some(CpuState::On));
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(2)
            .with_timer(timer())
            .handle(0, &exit, &mut context, &mut system)
            .expect("the wait is served");

        assert_eq!(action, ExitAction::Resume);
        // The instruction still completes, and no timer register is read for a
        // wait that is not taken.
        assert_eq!(context.reads, [Register::Pc]);
        assert_eq!(context.writes, [Register::Pc]);
        assert!(context.system_reads.is_empty());
    }

    #[test]
    fn a_wfi_in_a_multi_vcpu_machine_still_parks() {
        let exit = exception(EC_WFX << 26);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0)
            .with_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
            .with_system_register(SystemRegister::CntvCvalEl0, deadline_in(IDLE_TICKS));
        let mut psci = Psci::new(2);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(2)
            .with_timer(timer())
            .handle(0, &exit, &mut context, &mut system)
            .expect("the wait is served");

        assert!(matches!(
            action,
            ExitAction::Park {
                wait: Park::Wait(_)
            }
        ));
    }

    #[test]
    fn a_wfe_with_its_only_peer_powered_off_parks_like_a_wfi() {
        let exit = exception((EC_WFX << 26) | WFX_TRAP_IS_WFE);
        let mut psci = Psci::new(2);
        psci.call(0, crate::psci::smc32::CPU_ON, [1, 0x8000_0000, 0]);
        assert_eq!(psci.state(1), Some(CpuState::On));

        // While the peer runs, it can set this vCPU's event register.
        let mut running = Recorder::new(exit).with_register(Register::Pc, 0x4000);
        {
            let mut devices = devices();
            let mut sysregs = NoSystemRegisters;
            let mut system = System::new(&mut psci, &mut devices, &mut sysregs);
            assert_eq!(
                ExitHandler::new(2)
                    .with_timer(timer())
                    .handle(0, &exit, &mut running, &mut system)
                    .expect("the wait is served"),
                ExitAction::Resume
            );
        }

        // Once it powers itself down nothing can set the event, so the wait
        // must be a park rather than a resume that re-traps at once.
        psci.call(1, crate::psci::smc32::CPU_OFF, [0; 3]);
        assert_eq!(psci.state(1), Some(CpuState::Off));
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x4000)
            .with_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
            .with_system_register(SystemRegister::CntvCvalEl0, deadline_in(IDLE_TICKS));
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);
        let action = ExitHandler::new(2)
            .with_timer(timer())
            .handle(0, &exit, &mut context, &mut system)
            .expect("the wait is served");

        assert!(
            matches!(
                action,
                ExitAction::Park {
                    wait: Park::Wait(_)
                }
            ),
            "an off peer can set no event, so the wait is a park: {action:?}"
        );
    }

    #[test]
    fn a_timer_the_guest_cannot_take_bounds_the_park_and_reads_only_control() {
        for control in [0, CNTV_CTL_ENABLE | CNTV_CTL_IMASK] {
            let exit = exception(EC_WFX << 26);
            let mut context = Recorder::new(exit)
                .with_register(Register::Pc, 0)
                .with_system_register(SystemRegister::CntvCtlEl0, control)
                .with_system_register(SystemRegister::CntvCvalEl0, 1);
            let mut psci = Psci::new(1);
            let mut devices = devices();
            let mut sysregs = NoSystemRegisters;
            let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

            let action = ExitHandler::new(1)
                .with_timer(timer())
                .handle(0, &exit, &mut context, &mut system)
                .expect("the wait is served");

            assert_eq!(
                action,
                ExitAction::Park {
                    wait: Park::Bounded(UNARMED_TIMER_PARK)
                }
            );
            // The compare value would be read for a deadline that can fire.
            assert_eq!(context.system_reads, [SystemRegister::CntvCtlEl0]);
        }
    }

    #[test]
    fn a_deadline_that_already_passed_leaves_the_guest_to_run() {
        let exit = exception(EC_WFX << 26);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0)
            .with_system_register(SystemRegister::CntvCtlEl0, CNTV_CTL_ENABLE)
            .with_system_register(SystemRegister::CntvCvalEl0, 0);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .with_timer(timer())
            .handle(0, &exit, &mut context, &mut system)
            .expect("the wait is served");

        assert_eq!(action, ExitAction::Resume);
    }

    #[test]
    fn a_handler_without_a_timebase_still_parks_with_the_bounded_wait() {
        let exit = exception(EC_WFX << 26);
        let mut context = Recorder::new(exit).with_register(Register::Pc, 0);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the wait is served");

        assert_eq!(
            action,
            ExitAction::Park {
                wait: Park::Bounded(UNARMED_TIMER_PARK)
            }
        );
        assert!(context.system_reads.is_empty());
    }

    /// The CPU interface register the trapped-access tests use: `ICC_IAR1_EL1`.
    const ICC_IAR1_EL1: u64 = sysreg(3, 0, 12, 12, 0);

    struct Interface(u32);

    impl SystemRegisterHost for Interface {
        fn read(&mut self, register: u32) -> Option<u64> {
            (register == ICC_IAR1_EL1 as u32).then_some(1023)
        }

        fn write(&mut self, register: u32, value: u64) -> bool {
            if register == ICC_IAR1_EL1 as u32 {
                self.0 = value as u32;
                return true;
            }
            false
        }
    }

    #[test]
    fn a_trapped_read_writes_the_target_register_and_advances_pc() {
        let syndrome = (EC_SYSTEMREGISTERTRAP << 26) | 1 | (5 << 5) | ICC_IAR1_EL1;
        let exit = exception(syndrome);
        let mut context = Recorder::new(exit).with_register(Register::Pc, 0x8000);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut interface = Interface(0);
        let mut system = System::new(&mut psci, &mut devices, &mut interface);

        let action = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the read is served");

        assert_eq!(action, ExitAction::Resume);
        assert_eq!(context.reads, [Register::Pc]);
        assert_eq!(context.writes, [Register::X(5), Register::Pc]);
        assert_eq!(context.value(Register::X(5)), Some(1023));
    }

    #[test]
    fn a_trapped_write_reads_the_source_register_and_leaves_it_alone() {
        let syndrome = (EC_SYSTEMREGISTERTRAP << 26) | (4 << 5) | ICC_IAR1_EL1;
        let exit = exception(syndrome);
        let mut context = Recorder::new(exit)
            .with_register(Register::Pc, 0x8000)
            .with_register(Register::X(4), 0x1f0);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut interface = Interface(0);
        let mut system = System::new(&mut psci, &mut devices, &mut interface);

        ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the write is served");

        assert_eq!(context.reads, [Register::X(4), Register::Pc]);
        assert_eq!(context.writes, [Register::Pc]);
        assert_eq!(interface.0, 0x1f0);
    }

    #[test]
    fn a_register_the_monitor_does_not_carry_is_reported_without_advancing_pc() {
        let syndrome = (EC_SYSTEMREGISTERTRAP << 26) | 1 | (5 << 5) | sysreg(3, 0, 0, 0, 2);
        let exit = exception(syndrome);
        let mut context = Recorder::new(exit).with_register(Register::Pc, 0);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut interface = Interface(0);
        let mut system = System::new(&mut psci, &mut devices, &mut interface);

        let fault = ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect_err("the register is not implemented");

        assert!(matches!(fault, ExitFault::UnknownSystemRegister { .. }));
        assert!(context.writes.is_empty());
    }

    #[test]
    fn a_line_for_a_running_vcpu_ends_its_run() {
        let mut handler = ExitHandler::new(2);
        let mut context = Recorder::default();
        assert_eq!(handler.state(1), Some(VcpuState::Exited));
        assert!(!handler.enter(1));
        assert_eq!(handler.state(1), Some(VcpuState::InGuest));
        assert_eq!(handler.notify(1, &mut context).unwrap(), Wake::RequestExit);
        assert_eq!(context.exits_requested, 1);
    }

    #[test]
    fn a_line_for_a_parked_vcpu_signals_it_and_sends_no_exit() {
        let mut handler = ExitHandler::new(2);
        let mut context = Recorder::default();
        handler.park(1);
        assert_eq!(handler.notify(1, &mut context).unwrap(), Wake::WakeParked);
        assert_eq!(handler.pending(1), Some(true));
        assert_eq!(context.exits_requested, 0);
    }

    #[test]
    fn a_line_for_an_idle_vcpu_waits_for_its_next_run() {
        let mut handler = ExitHandler::new(2);
        let mut context = Recorder::default();
        assert_eq!(handler.notify(0, &mut context).unwrap(), Wake::Deferred);
        assert_eq!(handler.pending(0), Some(true));
        assert_eq!(context.exits_requested, 0);
        // The run that observes the line is told, and a later one is not.
        assert!(handler.enter(0));
        assert_eq!(handler.pending(0), Some(false));
        assert!(!handler.enter(0));
    }

    #[test]
    fn a_woken_vcpu_is_ready_to_run_and_a_canceled_run_resumes() {
        let mut handler = ExitHandler::new(1);
        handler.park(0);
        handler.wake(0);
        assert_eq!(handler.state(0), Some(VcpuState::Exited));

        let exit = VcpuExit {
            reason: ExitReason::Canceled,
            ..VcpuExit::default()
        };
        let mut context = Recorder::new(exit);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);
        assert_eq!(
            handler.handle(0, &exit, &mut context, &mut system).unwrap(),
            ExitAction::Resume
        );
        assert!(context.reads.is_empty());
    }

    #[test]
    fn a_timer_exit_resumes_and_an_unknown_class_is_reported() {
        let timer = VcpuExit {
            reason: ExitReason::VtimerActivated,
            ..VcpuExit::default()
        };
        let mut context = Recorder::new(timer);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut sysregs = NoSystemRegisters;
        let mut system = System::new(&mut psci, &mut devices, &mut sysregs);
        let handler = ExitHandler::new(1);
        assert_eq!(
            handler
                .handle(0, &timer, &mut context, &mut system)
                .unwrap(),
            ExitAction::Resume
        );

        let unknown = exception(0x3f << 26);
        let fault = handler
            .handle(0, &unknown, &mut context, &mut system)
            .expect_err("the class is not handled");
        assert!(matches!(
            fault,
            ExitFault::Unhandled {
                exception_class: 0x3f
            }
        ));
    }

    #[test]
    fn a_trapped_load_from_the_zero_register_writes_no_general_register() {
        let syndrome = (EC_SYSTEMREGISTERTRAP << 26) | 1 | (31 << 5) | ICC_IAR1_EL1;
        let exit = exception(syndrome);
        let mut context = Recorder::new(exit).with_register(Register::Pc, 0);
        let mut psci = Psci::new(1);
        let mut devices = devices();
        let mut interface = Interface(0);
        let mut system = System::new(&mut psci, &mut devices, &mut interface);

        ExitHandler::new(1)
            .handle(0, &exit, &mut context, &mut system)
            .expect("the read is served");

        assert_eq!(context.writes, [Register::Pc]);
    }
}
