// SPDX-License-Identifier: GPL-2.0-or-later
//! The PSCI calls a standard arm64 guest makes through `HVC`.
//!
//! A guest at EL1 reaches PSCI with `HVC`, and `X0` holds the function id the
//! kernel's `PSCI_VERSION`, `PSCI_FEATURES`, `CPU_ON`, `CPU_OFF`,
//! `SYSTEM_OFF`, `SYSTEM_RESET` and `MIGRATE_INFO_TYPE` share. The
//! implementation answers both the SMC32 and the SMC64 numbering of each call,
//! because the kernel's choice depends on the conduit its device tree names.
//!
//! A reply carries the value the guest reads in `X0` and the step the run loop
//! takes next, so a call that changes the machine's power state does not have
//! to be inferred from the value it returned.

/// `PSCI_RET_SUCCESS`.
pub const PSCI_RET_SUCCESS: i64 = 0;
/// `PSCI_RET_NOT_SUPPORTED`.
pub const PSCI_RET_NOT_SUPPORTED: i64 = -1;
/// `PSCI_RET_INVALID_PARAMETERS`.
pub const PSCI_RET_INVALID_PARAMETERS: i64 = -2;
/// `PSCI_RET_DENIED`.
pub const PSCI_RET_DENIED: i64 = -3;
/// `PSCI_RET_ALREADY_ON`.
pub const PSCI_RET_ALREADY_ON: i64 = -4;
/// `PSCI_RET_ON_PENDING`.
pub const PSCI_RET_ON_PENDING: i64 = -5;
/// `PSCI_RET_INTERNAL_FAILURE`.
pub const PSCI_RET_INTERNAL_FAILURE: i64 = -6;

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

/// `PSCI_MIGRATE_INFO_TYPE`'s answer on a host with no trusted OS: a
/// multiprocessor guest, and migration not required.
pub const MIGRATE_INFO_TYPE_MULTIPROCESSOR: i64 = 2;

/// Whether a vCPU is powered on.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CpuState {
    /// The vCPU is running or parked on behalf of a running guest.
    On,
    /// `CPU_OFF` powered the vCPU down; only `CPU_ON` starts it again.
    Off,
}

/// The step the run loop takes after a call.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PsciAction {
    /// Re-enter the guest with the reply's value in `X0`.
    Continue,
    /// Start the vCPU `mpidr` names at `entry`, with `context_id` in its `X0`.
    CpuOn {
        /// The `MPIDR` affinity the guest asked for.
        mpidr: u64,
        /// The address the target vCPU starts at.
        entry: u64,
        /// The value the target vCPU reads in `X0`.
        context_id: u64,
    },
    /// The calling vCPU powered itself down and waits to be started again.
    CpuOff,
    /// The guest asked the machine to power off.
    PowerOff,
    /// The guest asked the machine to restart.
    Restart,
}

/// What a PSCI call did.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PsciReply {
    /// The value the guest reads in `X0`.
    pub value: i64,
    /// The step the run loop takes after the call.
    pub action: PsciAction,
}

impl PsciReply {
    /// A reply carrying one value and no change of state.
    pub fn value(value: i64) -> Self {
        PsciReply {
            value,
            action: PsciAction::Continue,
        }
    }

    /// A reply carrying one value and the step that follows it.
    pub fn acting(value: i64, action: PsciAction) -> Self {
        PsciReply { value, action }
    }

    /// The reply for a call this monitor does not implement.
    pub fn not_supported() -> Self {
        PsciReply::value(PSCI_RET_NOT_SUPPORTED)
    }
}

/// The PSCI handler one machine keeps.
#[derive(Debug)]
pub struct Psci {
    cpus: Vec<CpuState>,
}

impl Default for Psci {
    fn default() -> Self {
        Psci::new(1)
    }
}

impl Psci {
    /// The handler for a machine of `vcpu_count` vCPUs, with the boot vCPU on
    /// and every other one off.
    pub fn new(vcpu_count: u32) -> Self {
        Psci {
            cpus: (0..vcpu_count)
                .map(|index| {
                    if index == 0 {
                        CpuState::On
                    } else {
                        CpuState::Off
                    }
                })
                .collect(),
        }
    }

    /// How many of the guest's `X1` to `X3` a call reads, so the run loop
    /// fetches no argument the call ignores.
    pub fn argument_count(function: u64) -> usize {
        match function {
            smc32::FEATURES => 1,
            smc32::CPU_ON | smc64::CPU_ON => 3,
            _ => 0,
        }
    }

    /// The power state of vCPU `index`, or `None` when the machine has no such
    /// vCPU.
    pub fn state(&self, index: u32) -> Option<CpuState> {
        self.cpus.get(index as usize).copied()
    }

    /// Answers one call. `caller` is the index of the vCPU that made it, and
    /// `arguments` are the guest's `X1` to `X3` with the unread ones zero.
    pub fn call(&mut self, caller: u32, function: u64, arguments: [u64; 3]) -> PsciReply {
        match function {
            smc32::VERSION => PsciReply::value(VERSION_0_2),
            smc32::FEATURES => self.features(arguments[0]),
            smc32::CPU_ON | smc64::CPU_ON => self.cpu_on(arguments),
            smc32::CPU_OFF | smc64::CPU_OFF => self.cpu_off(caller),
            smc32::SYSTEM_OFF => PsciReply::acting(PSCI_RET_SUCCESS, PsciAction::PowerOff),
            smc32::SYSTEM_RESET => PsciReply::acting(PSCI_RET_SUCCESS, PsciAction::Restart),
            smc32::MIGRATE_INFO_TYPE => PsciReply::value(MIGRATE_INFO_TYPE_MULTIPROCESSOR),
            _ => PsciReply::not_supported(),
        }
    }

    /// Whether a function id is one this handler serves, which is what
    /// `PSCI_FEATURES` reports.
    fn is_implemented(function: u64) -> bool {
        matches!(
            function,
            smc32::VERSION
                | smc32::FEATURES
                | smc32::CPU_ON
                | smc64::CPU_ON
                | smc32::CPU_OFF
                | smc64::CPU_OFF
                | smc32::SYSTEM_OFF
                | smc32::SYSTEM_RESET
                | smc32::MIGRATE_INFO_TYPE
        )
    }

    /// Answers `PSCI_FEATURES` for the function id the guest named.
    fn features(&self, function: u64) -> PsciReply {
        PsciReply::value(if Self::is_implemented(function) {
            PSCI_RET_SUCCESS
        } else {
            PSCI_RET_NOT_SUPPORTED
        })
    }

    /// Starts the vCPU `arguments[0]` names: `X1` is the target's `MPIDR`,
    /// `X2` its entry address and `X3` the value it reads in `X0`.
    fn cpu_on(&mut self, arguments: [u64; 3]) -> PsciReply {
        let [mpidr, entry, context_id] = arguments;
        let target = match self.target_index(mpidr) {
            Some(target) => target,
            None => return PsciReply::value(PSCI_RET_INVALID_PARAMETERS),
        };
        match self.cpus[target] {
            CpuState::On => PsciReply::value(PSCI_RET_ALREADY_ON),
            CpuState::Off => {
                self.cpus[target] = CpuState::On;
                PsciReply::acting(
                    PSCI_RET_SUCCESS,
                    PsciAction::CpuOn {
                        mpidr,
                        entry,
                        context_id,
                    },
                )
            }
        }
    }

    /// Powers the calling vCPU down.
    fn cpu_off(&mut self, caller: u32) -> PsciReply {
        match self.cpus.get_mut(caller as usize) {
            Some(state) => {
                *state = CpuState::Off;
                PsciReply::acting(PSCI_RET_SUCCESS, PsciAction::CpuOff)
            }
            None => PsciReply::value(PSCI_RET_INVALID_PARAMETERS),
        }
    }

    /// The vCPU index an `MPIDR` names, or `None` when the machine carries no
    /// such vCPU. The tree gives each vCPU an `MPIDR` of its own index, so
    /// only `Aff0` is implemented and every higher affinity must read zero.
    fn target_index(&self, mpidr: u64) -> Option<usize> {
        if mpidr & !0xff != 0 {
            return None;
        }
        let index = (mpidr & 0xff) as usize;
        (index < self.cpus.len()).then_some(index)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unknown_function_is_not_supported_rather_than_successful() {
        let mut psci = Psci::new(1);
        let reply = psci.call(0, 0x8400_00ff, [0; 3]);
        assert_eq!(reply.value, PSCI_RET_NOT_SUPPORTED);
        assert_eq!(reply.action, PsciAction::Continue);
    }

    #[test]
    fn the_version_call_answers_the_version_it_implements() {
        let mut psci = Psci::new(1);
        assert_eq!(psci.call(0, smc32::VERSION, [0; 3]).value, VERSION_0_2);
    }

    #[test]
    fn the_return_codes_carry_the_values_uapi_linux_psci_h_names() {
        assert_eq!(PSCI_RET_SUCCESS, 0);
        assert_eq!(PSCI_RET_NOT_SUPPORTED, -1);
        assert_eq!(PSCI_RET_INVALID_PARAMETERS, -2);
        assert_eq!(PSCI_RET_DENIED, -3);
        assert_eq!(PSCI_RET_ALREADY_ON, -4);
        assert_eq!(PSCI_RET_ON_PENDING, -5);
        assert_eq!(PSCI_RET_INTERNAL_FAILURE, -6);
    }

    #[test]
    fn features_reports_success_for_each_implemented_call_and_not_supported_otherwise() {
        let mut psci = Psci::new(1);
        for function in [
            smc32::VERSION,
            smc32::FEATURES,
            smc32::CPU_ON,
            smc64::CPU_ON,
            smc32::CPU_OFF,
            smc64::CPU_OFF,
            smc32::SYSTEM_OFF,
            smc32::SYSTEM_RESET,
            smc32::MIGRATE_INFO_TYPE,
        ] {
            assert_eq!(
                psci.call(0, smc32::FEATURES, [function, 0, 0]).value,
                PSCI_RET_SUCCESS,
                "{function:#x} is implemented"
            );
        }
        assert_eq!(
            psci.call(0, smc32::FEATURES, [0x8400_0040, 0, 0]).value,
            PSCI_RET_NOT_SUPPORTED
        );
    }

    #[test]
    fn both_numberings_of_cpu_on_start_the_target_it_names() {
        for function in [smc32::CPU_ON, smc64::CPU_ON] {
            let mut psci = Psci::new(2);
            let reply = psci.call(0, function, [1, 0x8000_0000, 7]);
            assert_eq!(reply.value, PSCI_RET_SUCCESS);
            assert_eq!(
                reply.action,
                PsciAction::CpuOn {
                    mpidr: 1,
                    entry: 0x8000_0000,
                    context_id: 7
                }
            );
            assert_eq!(psci.state(1), Some(CpuState::On));
        }
    }

    #[test]
    fn a_target_that_is_on_or_not_implemented_is_refused() {
        let mut psci = Psci::new(2);
        assert_eq!(
            psci.call(0, smc32::CPU_ON, [0, 0x8000_0000, 0]).value,
            PSCI_RET_ALREADY_ON
        );
        assert_eq!(
            psci.call(0, smc32::CPU_ON, [2, 0x8000_0000, 0]).value,
            PSCI_RET_INVALID_PARAMETERS
        );
        assert_eq!(
            psci.call(0, smc32::CPU_ON, [1 << 8, 0x8000_0000, 0]).value,
            PSCI_RET_INVALID_PARAMETERS
        );
    }

    #[test]
    fn cpu_off_powers_the_caller_down_and_cpu_on_starts_it_again() {
        let mut psci = Psci::new(2);
        let reply = psci.call(1, smc32::CPU_OFF, [0; 3]);
        assert_eq!(reply.value, PSCI_RET_SUCCESS);
        assert_eq!(reply.action, PsciAction::CpuOff);
        assert_eq!(psci.state(1), Some(CpuState::Off));

        // The same call under the SMC64 numbering leaves the vCPU off as well.
        assert_eq!(
            psci.call(0, smc64::CPU_OFF, [0; 3]).action,
            PsciAction::CpuOff
        );
        assert_eq!(psci.state(0), Some(CpuState::Off));

        assert_eq!(
            psci.call(0, smc32::CPU_ON, [1, 0x8000_0000, 0]).action,
            PsciAction::CpuOn {
                mpidr: 1,
                entry: 0x8000_0000,
                context_id: 0
            }
        );
    }

    #[test]
    fn the_machine_power_calls_name_the_end_they_ask_for() {
        let mut psci = Psci::new(1);
        assert_eq!(
            psci.call(0, smc32::SYSTEM_OFF, [0; 3]),
            PsciReply::acting(PSCI_RET_SUCCESS, PsciAction::PowerOff)
        );
        assert_eq!(
            psci.call(0, smc32::SYSTEM_RESET, [0; 3]),
            PsciReply::acting(PSCI_RET_SUCCESS, PsciAction::Restart)
        );
    }

    #[test]
    fn migrate_info_reports_a_multiprocessor_with_no_trusted_os() {
        let mut psci = Psci::new(2);
        assert_eq!(
            psci.call(0, smc32::MIGRATE_INFO_TYPE, [0; 3]).value,
            MIGRATE_INFO_TYPE_MULTIPROCESSOR
        );
    }

    #[test]
    fn each_call_reads_only_the_arguments_it_uses() {
        assert_eq!(Psci::argument_count(smc32::VERSION), 0);
        assert_eq!(Psci::argument_count(smc32::FEATURES), 1);
        assert_eq!(Psci::argument_count(smc32::CPU_ON), 3);
        assert_eq!(Psci::argument_count(smc64::CPU_ON), 3);
        assert_eq!(Psci::argument_count(smc32::CPU_OFF), 0);
        assert_eq!(Psci::argument_count(smc32::SYSTEM_OFF), 0);
        assert_eq!(Psci::argument_count(0x8400_00ff), 0);
    }
}
