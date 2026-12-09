// SPDX-License-Identifier: GPL-2.0-or-later
//! The hypervisor boundary: the VM, its vCPUs, and what a vCPU returns with.
//!
//! The hypervisor is one callable library on macOS and a decompiled one on an
//! iOS device, and the two do not carry the same calls. Every method below is
//! therefore shaped by the answer it gives, not by the library it reaches: a
//! call the selected backend does not carry answers
//! [`Error::Unsupported`], which is the value `HV_UNSUPPORTED` carries.

use std::fmt;

use bitflags::bitflags;

/// Which backend this build selected, from the target triple in `build.rs`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Backend {
    /// `Hypervisor.framework` on macOS.
    Hypervisor,
    /// The decompiled hypervisor library on an iOS device.
    IosLibrary,
    /// Every hypervisor call answers [`Error::Unsupported`].
    Stub,
}

impl Backend {
    /// The backend's name, for a log line or a test.
    pub fn name(self) -> &'static str {
        match self {
            Backend::Hypervisor => "hypervisor",
            Backend::IosLibrary => "ios-library",
            Backend::Stub => "stub",
        }
    }
}

#[cfg(hvf_backend = "hypervisor")]
/// The backend this build selected.
pub const BACKEND: Backend = Backend::Hypervisor;
#[cfg(hvf_backend = "ios-library")]
/// The backend this build selected.
pub const BACKEND: Backend = Backend::IosLibrary;
#[cfg(hvf_backend = "stub")]
/// The backend this build selected.
pub const BACKEND: Backend = Backend::Stub;

/// `hv_return_t` for success.
pub const HV_SUCCESS: u64 = 0;
/// `hv_return_t` for a call this backend does not carry.
pub const HV_UNSUPPORTED: u64 = 0xfae9_400f;
/// `hv_return_t` for a call the host refused.
pub const HV_DENIED: u64 = 0xfae9_4007;

/// A hypervisor call that did not succeed.
///
/// The two documented codes carry their own variants; any other non-zero
/// `hv_return_t` keeps its raw value and the call's name in [`Error::Failed`].
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Error {
    /// `HV_UNSUPPORTED`: this backend or this host does not carry the call.
    Unsupported {
        /// The C call that answered it.
        call: &'static str,
    },
    /// `HV_DENIED`: the host refused the call.
    Denied {
        /// The C call that answered it.
        call: &'static str,
        /// The raw `hv_return_t`.
        code: u64,
    },
    /// Any other non-zero `hv_return_t`.
    Failed {
        /// The C call that answered it.
        call: &'static str,
        /// The raw `hv_return_t`.
        code: u64,
    },
}

impl Error {
    /// Maps a raw `hv_return_t` to the variant that carries it.
    pub fn from_return_code(call: &'static str, code: u64) -> Self {
        match code {
            HV_UNSUPPORTED => Error::Unsupported { call },
            HV_DENIED => Error::Denied { call, code },
            _ => Error::Failed { call, code },
        }
    }

    /// Whether this error means the call does not exist on this backend, which
    /// is the one condition a caller may treat as "not available here".
    pub fn is_unsupported(&self) -> bool {
        matches!(self, Error::Unsupported { .. })
    }
}

impl fmt::Display for Error {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Unsupported { call } => {
                write!(formatter, "{call} is not supported by this host")
            }
            Error::Denied { call, code } => {
                write!(formatter, "{call} was denied ({code:#x})")
            }
            Error::Failed { call, code } => {
                write!(formatter, "{call} failed ({code:#x})")
            }
        }
    }
}

impl std::error::Error for Error {}

/// Why `hv_vcpu_run` returned.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum ExitReason {
    /// The run was ended by `hv_vcpus_exit`.
    Canceled,
    /// The guest's virtual timer reached its deadline.
    VtimerActivated,
    /// The guest took a synchronous exception the host must handle.
    Exception,
    /// The library reported a reason this build does not know.
    #[default]
    Unknown,
}

/// The exception a run returned with, as `ESR_EL2`, `FAR_EL2` and `HPFAR_EL2`
/// carry it.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Exception {
    /// `ESR_EL2`: the exception class is bits 31:26.
    pub syndrome: u64,
    /// `FAR_EL2`: the guest virtual address, which is diagnostic for a
    /// stage-2 data abort because MMIO decoding uses the faulting IPA.
    pub virtual_address: u64,
    /// `HPFAR_EL2`: the guest physical address of a stage-2 fault.
    pub physical_address: u64,
}

/// The record `hv_vcpu_create` writes through and `hv_vcpu_run` fills.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct VcpuExit {
    /// Why the run returned.
    pub reason: ExitReason,
    /// The exception the run returned with; zero for every other reason.
    pub exception: Exception,
}

/// A general-purpose register the run loop reads or writes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Register {
    /// `X0` to `X30`.
    X(u8),
    /// The program counter.
    Pc,
    /// `PSTATE`.
    Pstate,
}

/// A system register the run loop reads or writes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SystemRegister {
    /// `CNTV_CVAL_EL0`, the virtual timer's compare value.
    CntvCvalEl0,
    /// `CNTV_CTL_EL0`, the virtual timer's control word.
    CntvCtlEl0,
}

/// The interrupt a vCPU is told to take before its next run.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InterruptType {
    /// Sets `HCR_EL2.VI`.
    Irq,
    /// Sets `HCR_EL2.VF`.
    Fiq,
}

bitflags! {
    /// The access a guest RAM mapping grants.
    #[derive(Clone, Copy, Debug, Eq, PartialEq)]
    pub struct MemoryFlags: u32 {
        /// The guest may read the range.
        const READ = 1;
        /// The guest may write the range.
        const WRITE = 2;
        /// The guest may execute the range.
        const EXECUTE = 4;
    }
}

/// A guest RAM range as the hypervisor maps it.
#[derive(Clone, Copy, Debug)]
pub struct GuestRamRegion {
    /// The guest physical address the range starts at.
    pub guest_address: u64,
    /// The host address of the same range.
    pub host_address: *mut u8,
    /// The range's length, a whole number of host pages.
    pub length: usize,
    /// The access the mapping grants.
    pub flags: MemoryFlags,
}

/// The VM. Creating it is what makes the host's hypervisor carry a guest.
#[derive(Debug)]
pub struct Vm {
    released: bool,
}

impl Vm {
    /// Creates the VM.
    pub fn create() -> Result<Self, Error> {
        Err(Error::Unsupported {
            call: "hv_vm_create",
        })
    }

    /// Maps one guest RAM range.
    pub fn map(&self, _region: GuestRamRegion) -> Result<(), Error> {
        Err(Error::Unsupported { call: "hv_vm_map" })
    }

    /// Removes one guest RAM mapping.
    pub fn unmap(&self, _region: GuestRamRegion) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_vm_unmap",
        })
    }

    /// The number of vCPUs this host can carry.
    pub fn max_vcpu_count() -> Result<u32, Error> {
        Err(Error::Unsupported {
            call: "hv_vm_get_max_vcpu_count",
        })
    }

    /// Creates one vCPU of this VM.
    pub fn create_vcpu(&self, index: u32) -> Result<Vcpu, Error> {
        Ok(Vcpu {
            index,
            exit: VcpuExit::default(),
        })
    }
}

impl Drop for Vm {
    fn drop(&mut self) {
        self.released = true;
    }
}

/// One vCPU. Its methods run on the thread that calls [`Vcpu::run`], which is
/// the owning vCPU thread: the interrupt injection is the caller's thread by
/// the library's contract.
#[derive(Debug)]
pub struct Vcpu {
    index: u32,
    exit: VcpuExit,
}

impl Vcpu {
    /// The vCPU's index within its VM.
    pub fn index(&self) -> u32 {
        self.index
    }

    /// The record the last run filled.
    pub fn exit(&self) -> &VcpuExit {
        &self.exit
    }

    /// Runs the guest until it exits.
    pub fn run(&mut self) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_vcpu_run",
        })
    }

    /// Reads a general-purpose register.
    pub fn get_register(&self, _register: Register) -> Result<u64, Error> {
        Err(Error::Unsupported {
            call: "hv_vcpu_get_reg",
        })
    }

    /// Writes a general-purpose register.
    pub fn set_register(&self, _register: Register, _value: u64) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_vcpu_set_reg",
        })
    }

    /// Reads a system register.
    pub fn get_system_register(&self, _register: SystemRegister) -> Result<u64, Error> {
        Err(Error::Unsupported {
            call: "hv_vcpu_get_sys_reg",
        })
    }

    /// Writes a system register.
    pub fn set_system_register(&self, _register: SystemRegister, _value: u64) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_vcpu_set_sys_reg",
        })
    }

    /// Records an interrupt for the next run.
    pub fn set_pending_interrupt(&self, _interrupt: InterruptType) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_vcpu_set_pending_interrupt",
        })
    }

    /// Masks or unmasks the virtual timer's exit.
    pub fn set_vtimer_mask(&self, _masked: bool) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_vcpu_set_vtimer_mask",
        })
    }

    /// The host's `CNTVOFF_EL2`, which maps the host counter onto the guest's.
    pub fn vtimer_offset(&self) -> Result<u64, Error> {
        Err(Error::Unsupported {
            call: "hv_vcpu_get_vtimer_offset",
        })
    }

    /// Ends the vCPU's run, which is how a notification reaches a vCPU that is
    /// inside `hv_vcpu_run`.
    pub fn request_exit(&self) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_vcpus_exit",
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_two_documented_codes_have_their_own_variants() {
        assert_eq!(
            Error::from_return_code("hv_vm_create", HV_UNSUPPORTED),
            Error::Unsupported {
                call: "hv_vm_create"
            }
        );
        assert!(Error::from_return_code("hv_vm_create", HV_UNSUPPORTED).is_unsupported());
        assert_eq!(
            Error::from_return_code("hv_vm_create", HV_DENIED),
            Error::Denied {
                call: "hv_vm_create",
                code: HV_DENIED
            }
        );
        assert!(!Error::from_return_code("hv_vm_create", HV_DENIED).is_unsupported());
    }

    #[test]
    fn any_other_code_keeps_its_raw_value() {
        let error = Error::from_return_code("hv_vcpu_run", 0xfae9_4002);
        assert_eq!(
            error,
            Error::Failed {
                call: "hv_vcpu_run",
                code: 0xfae9_4002
            }
        );
        assert!(error.to_string().contains("0xfae94002"));
    }

    #[test]
    fn this_build_names_its_backend() {
        assert!(["hypervisor", "ios-library", "stub"].contains(&BACKEND.name()));
    }
}
