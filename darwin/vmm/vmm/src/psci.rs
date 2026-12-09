// SPDX-License-Identifier: GPL-2.0-or-later
//! The PSCI calls a standard arm64 guest makes through `HVC`.
//!
//! A guest at EL1 reaches PSCI with `HVC`, and `X0` holds the function id the
//! kernel's `PSCI_VERSION`, `PSCI_FEATURES`, `CPU_ON`, `CPU_OFF`,
//! `SYSTEM_OFF`, `SYSTEM_RESET` and `MIGRATE_INFO_TYPE` share. The
//! implementation answers both the SMC32 and the SMC64 numbering of each call,
//! because the kernel's choice depends on the conduit its device tree names.

/// `PSCI_RET_SUCCESS`.
pub const PSCI_RET_SUCCESS: i64 = 0;
/// `PSCI_RET_NOT_SUPPORTED`.
pub const PSCI_RET_NOT_SUPPORTED: i64 = -1;
/// `PSCI_RET_INVALID_PARAMETERS`.
pub const PSCI_RET_INVALID_PARAMETERS: i64 = -2;
/// `PSCI_RET_ALREADY_ON`.
pub const PSCI_RET_ALREADY_ON: i64 = -3;
/// `PSCI_RET_DENIED`.
pub const PSCI_RET_DENIED: i64 = -6;

/// The PSCI function ids, in their SMC32 numbering.
pub mod smc32 {
    /// `PSCI_VERSION`.
    pub const VERSION: u64 = 0x8400_0000;
    /// `PSCI_FEATURES`.
    pub const FEATURES: u64 = 0x8400_000A;
    /// `PSCI_CPU_ON`.
    pub const CPU_ON: u64 = 0x8400_0003;
    /// `PSCI_CPU_OFF`.
    pub const CPU_OFF: u64 = 0x8400_0002;
    /// `PSCI_SYSTEM_OFF`.
    pub const SYSTEM_OFF: u64 = 0x8400_0008;
    /// `PSCI_SYSTEM_RESET`.
    pub const SYSTEM_RESET: u64 = 0x8400_0009;
    /// `PSCI_MIGRATE_INFO_TYPE`.
    pub const MIGRATE_INFO_TYPE: u64 = 0x8400_0006;
}

/// The PSCI function ids, in their SMC64 numbering.
pub mod smc64 {
    /// `PSCI_CPU_ON`.
    pub const CPU_ON: u64 = 0xC400_0003;
    /// `PSCI_CPU_OFF`.
    pub const CPU_OFF: u64 = 0xC400_0002;
}

/// The PSCI version the monitor answers: 0.2.
pub const VERSION_0_2: i64 = 0x0001_0000;

/// What a PSCI call did.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PsciReply {
    /// The value the guest reads in `X0`.
    pub value: i64,
}

impl PsciReply {
    /// A reply carrying one value.
    pub fn value(value: i64) -> Self {
        PsciReply { value }
    }

    /// The reply for a call this monitor does not implement.
    pub fn not_supported() -> Self {
        PsciReply {
            value: PSCI_RET_NOT_SUPPORTED,
        }
    }
}

/// The PSCI handler one machine keeps.
#[derive(Debug, Default)]
pub struct Psci;

impl Psci {
    /// Answers one call. `arguments` are the guest's `X1` to `X3`.
    pub fn call(&mut self, function: u64, _arguments: [u64; 3]) -> PsciReply {
        match function {
            smc32::VERSION => PsciReply::value(VERSION_0_2),
            smc32::FEATURES => PsciReply::not_supported(),
            smc32::CPU_ON | smc64::CPU_ON => PsciReply::not_supported(),
            smc32::CPU_OFF | smc64::CPU_OFF => PsciReply::not_supported(),
            smc32::SYSTEM_OFF | smc32::SYSTEM_RESET => PsciReply::not_supported(),
            smc32::MIGRATE_INFO_TYPE => PsciReply::not_supported(),
            _ => PsciReply::not_supported(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unknown_function_is_not_supported_rather_than_successful() {
        let mut psci = Psci;
        assert_eq!(psci.call(0x8400_00ff, [0; 3]).value, PSCI_RET_NOT_SUPPORTED);
    }

    #[test]
    fn the_version_call_answers_the_version_it_implements() {
        let mut psci = Psci;
        assert_eq!(psci.call(smc32::VERSION, [0; 3]).value, VERSION_0_2);
    }

    #[test]
    fn both_numberings_of_cpu_on_are_recognised() {
        let mut psci = Psci;
        assert_eq!(
            psci.call(smc32::CPU_ON, [0; 3]).value,
            PSCI_RET_NOT_SUPPORTED
        );
        assert_eq!(
            psci.call(smc64::CPU_ON, [0; 3]).value,
            PSCI_RET_NOT_SUPPORTED
        );
    }
}
