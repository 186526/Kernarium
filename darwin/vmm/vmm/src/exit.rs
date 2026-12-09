// SPDX-License-Identifier: GPL-2.0-or-later
//! What the run loop does with each reason a vCPU stops.
//!
//! `hv_vcpu_run` answers one exit at a time, and the record it leaves says why.
//! The classes here are the ones a standard arm64 guest produces: an `HVC` for
//! PSCI, a stage-2 data abort for MMIO, a `WFX` for WFE and WFI, a trapped
//! system register for the CPU interface, and the timer and cancel reasons the
//! library reports on its own.

use hvf_sys::{ExitReason, VcpuExit};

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

/// What the run loop does after a handler returns.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ExitAction {
    /// Re-enter the guest.
    Resume,
    /// Park the vCPU until something wakes it, with the ticks left until the
    /// guest's timer deadline when one is armed.
    Park {
        /// The ticks until the deadline, or `None` when no timer is armed and
        /// the park lasts until a notification or a stop.
        deadline_ticks: Option<u64>,
    },
    /// End the run, with the reason the guest gave.
    End(crate::RunEnd),
}

/// The handler one vCPU's run loop keeps for its exits.
#[derive(Debug, Default)]
pub struct ExitHandler;

impl ExitHandler {
    /// The class of the exit the vCPU just returned with.
    pub fn classify(exit: &VcpuExit) -> ExitClass {
        ExitClass::of(exit)
    }
}

#[cfg(test)]
mod tests {
    use hvf_sys::Exception;

    use super::*;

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
}
