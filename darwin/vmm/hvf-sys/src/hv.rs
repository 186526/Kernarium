// SPDX-License-Identifier: GPL-2.0-or-later
//! The hypervisor boundary: the VM, its vCPUs, and what a vCPU returns with.
//!
//! The hypervisor is one callable library on macOS and a decompiled one on an
//! iOS device, and the two do not carry the same calls. Every method below is
//! therefore shaped by the answer it gives, not by the library it reaches: a
//! call the selected backend does not carry answers
//! [`Error::Unsupported`], which is the value `HV_UNSUPPORTED` carries.
//!
//! Two kinds of call are absent from one library or the other, so neither is
//! declared `extern "C"`: a declaration is a link-time requirement on every
//! target that builds the crate. The `hv_gic_*` calls are macOS 15.0 API that
//! the decompiled iOS library does not carry, and `hv_vm_destroy` and
//! `hv_vm_get_max_vcpu_count` are the reverse, because the pinned decompiled
//! library defines neither. Both kinds are resolved through `dlsym` instead: a
//! declaration would keep the iOS slice from linking, and would make `dyld`
//! refuse to load the binary on a macOS host older than 15.0, before any probe
//! could run. Each resolved address is kept in a [`OnceLock`], so a host that
//! answers null once is asked once.

#![deny(clippy::undocumented_unsafe_blocks)]

#[cfg(any(not(hvf_backend = "stub"), test))]
use std::ffi::CStr;
use std::ffi::c_void;
use std::fmt;
#[cfg(any(not(hvf_backend = "stub"), test))]
use std::sync::OnceLock;
use std::sync::atomic::{AtomicUsize, Ordering};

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
/// `HV_DENIED` and any other non-zero `hv_return_t` keep their raw value and
/// the call's name; `HV_UNSUPPORTED` is also reachable without a call, when
/// the selected backend does not carry one at all.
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
    /// A call that succeeded answered with no handle.
    NoHandle {
        /// The C call that answered it.
        call: &'static str,
    },
}

impl Error {
    /// Maps a non-zero raw `hv_return_t` to the variant that carries it.
    ///
    /// [`check`] calls this only for a code that is not [`HV_SUCCESS`], so a
    /// zero here stays a [`Error::Failed`] with the raw value rather than
    /// silently reading as success.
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

    /// The call that answered, so a caller can name it without matching.
    pub fn call(&self) -> &'static str {
        match self {
            Error::Unsupported { call }
            | Error::Denied { call, .. }
            | Error::Failed { call, .. }
            | Error::NoHandle { call } => call,
        }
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
            Error::NoHandle { call } => {
                write!(formatter, "{call} answered no handle")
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

/// `hv_exit_reason_t`, whose values are the order of the enumeration.
impl ExitReason {
    /// The reason a raw `hv_exit_reason_t` names.
    pub fn from_raw(raw: u32) -> Self {
        match raw {
            0 => ExitReason::Canceled,
            1 => ExitReason::Exception,
            2 => ExitReason::VtimerActivated,
            _ => ExitReason::Unknown,
        }
    }

    /// The raw `hv_exit_reason_t` this reason names.
    pub fn to_raw(self) -> u32 {
        match self {
            ExitReason::Canceled => 0,
            ExitReason::Exception => 1,
            ExitReason::VtimerActivated => 2,
            ExitReason::Unknown => 3,
        }
    }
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

/// `hv_vcpu_exit_t` as the library lays it out.
#[cfg(not(hvf_backend = "stub"))]
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
struct RawVcpuExit {
    reason: u32,
    exception: RawException,
}

/// `hv_vcpu_exit_exception_t` as the library lays it out.
#[cfg(not(hvf_backend = "stub"))]
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
struct RawException {
    syndrome: u64,
    virtual_address: u64,
    physical_address: u64,
}

#[cfg(not(hvf_backend = "stub"))]
impl RawVcpuExit {
    fn into_exit(self) -> VcpuExit {
        VcpuExit {
            reason: ExitReason::from_raw(self.reason),
            exception: Exception {
                syndrome: self.exception.syndrome,
                virtual_address: self.exception.virtual_address,
                physical_address: self.exception.physical_address,
            },
        }
    }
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

impl Register {
    /// `HV_REG_*`: `X0` to `X30` are contiguous from zero, then `PC` at 31,
    /// `FPCR` at 32, `FPSR` at 33 and `CPSR` at 34. The `FP` and `LR` aliases
    /// share the numbers of `X29` and `X30`.
    #[cfg_attr(hvf_backend = "stub", allow(dead_code))]
    fn to_raw(self) -> u32 {
        match self {
            Register::X(index) => u32::from(index),
            Register::Pc => 31,
            Register::Pstate => 34,
        }
    }
}

/// A system register the run loop reads or writes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SystemRegister {
    /// `CNTV_CVAL_EL0`, the virtual timer's compare value.
    CntvCvalEl0,
    /// `CNTV_CTL_EL0`, the virtual timer's control word.
    CntvCtlEl0,
}

impl SystemRegister {
    /// `HV_SYS_REG_*`; the two values come from `hv_vcpu_types.h`.
    #[cfg_attr(hvf_backend = "stub", allow(dead_code))]
    fn to_raw(self) -> u16 {
        match self {
            SystemRegister::CntvCtlEl0 => 0xdf19,
            SystemRegister::CntvCvalEl0 => 0xdf1a,
        }
    }
}

/// The interrupt a vCPU is told to take before its next run.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InterruptType {
    /// Sets `HCR_EL2.VI`.
    Irq,
    /// Sets `HCR_EL2.VF`.
    Fiq,
}

impl InterruptType {
    /// `HV_INTERRUPT_TYPE_*`.
    #[cfg_attr(hvf_backend = "stub", allow(dead_code))]
    fn to_raw(self) -> u32 {
        match self {
            InterruptType::Irq => 0,
            InterruptType::Fiq => 1,
        }
    }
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

#[cfg(not(hvf_backend = "stub"))]
mod ffi {
    //! The C declarations, one per call both libraries carry.
    //!
    //! `hv_gic_*`, `hv_vm_destroy` and `hv_vm_get_max_vcpu_count` are
    //! deliberately absent and resolved through `dlsym` instead: a
    //! declaration here would be a link-time requirement on a host or a
    //! library that does not carry it.

    use std::ffi::{c_char, c_void};

    use super::RawVcpuExit;

    pub type HvReturn = u64;
    pub type HvVcpu = u64;
    pub type HvIpa = u64;
    pub type HvMemoryFlags = u64;

    unsafe extern "C" {
        pub fn hv_vm_create(config: *mut c_void) -> HvReturn;
        pub fn hv_vm_map(
            address: *mut c_void,
            ipa: HvIpa,
            size: usize,
            flags: HvMemoryFlags,
        ) -> HvReturn;
        pub fn hv_vm_unmap(ipa: HvIpa, size: usize) -> HvReturn;

        pub fn hv_vcpu_create(
            vcpu: *mut HvVcpu,
            exit: *mut *mut RawVcpuExit,
            config: *mut c_void,
        ) -> HvReturn;
        pub fn hv_vcpu_run(vcpu: HvVcpu) -> HvReturn;
        pub fn hv_vcpu_destroy(vcpu: HvVcpu) -> HvReturn;
        pub fn hv_vcpu_get_reg(vcpu: HvVcpu, reg: u32, value: *mut u64) -> HvReturn;
        pub fn hv_vcpu_set_reg(vcpu: HvVcpu, reg: u32, value: u64) -> HvReturn;
        pub fn hv_vcpu_get_sys_reg(vcpu: HvVcpu, reg: u16, value: *mut u64) -> HvReturn;
        pub fn hv_vcpu_set_sys_reg(vcpu: HvVcpu, reg: u16, value: u64) -> HvReturn;
        pub fn hv_vcpus_exit(vcpus: *mut HvVcpu, count: u32) -> HvReturn;
        pub fn hv_vcpu_set_pending_interrupt(
            vcpu: HvVcpu,
            interrupt: u32,
            pending: bool,
        ) -> HvReturn;
        pub fn hv_vcpu_set_vtimer_mask(vcpu: HvVcpu, masked: bool) -> HvReturn;
        pub fn hv_vcpu_get_vtimer_offset(vcpu: HvVcpu, offset: *mut u64) -> HvReturn;
    }

    unsafe extern "C" {
        pub fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    }
}

/// The `dlsym` handle that searches every image already loaded.
///
/// `libc` carries each platform's value: `(void *)-2` on Darwin, where a null
/// handle is an ordinary `dlopen` handle that dyld rejects.
#[cfg(any(not(hvf_backend = "stub"), test))]
const RTLD_DEFAULT: *mut c_void = libc::RTLD_DEFAULT;

/// A Darwin build must not hand dyld a null handle, which is what a value
/// borrowed from glibc would be. This fails the Apple `check` targets rather
/// than only a run on a Mac.
#[cfg(all(target_vendor = "apple", any(not(hvf_backend = "stub"), test)))]
const _: () = assert!(!RTLD_DEFAULT.is_null());

/// One resolved `hv_gic_create` call.
pub type GicCreate = unsafe extern "C" fn(*mut c_void) -> u64;
/// One resolved `hv_gic_config_create` call.
pub type GicConfigCreate = unsafe extern "C" fn() -> *mut c_void;
/// One resolved `hv_gic_config_set_*_base` call.
pub type GicConfigSetBase = unsafe extern "C" fn(*mut c_void, u64) -> u64;
/// One resolved `hv_gic_set_spi` call.
pub type GicSetSpi = unsafe extern "C" fn(u32, bool) -> u64;
/// One resolved `hv_vm_destroy` call.
pub type VmDestroy = unsafe extern "C" fn() -> u64;
/// One resolved `hv_vm_get_max_vcpu_count` call.
pub type VmGetMaxVcpuCount = unsafe extern "C" fn(*mut u32) -> u64;

/// Resolves one symbol from the image that already loaded it.
#[cfg(not(hvf_backend = "stub"))]
fn resolve_symbol(name: &CStr) -> *mut c_void {
    // SAFETY: the name is NUL-terminated, and `RTLD_DEFAULT` is the platform's
    // own handle for searching every loaded image.
    unsafe { ffi::dlsym(RTLD_DEFAULT, name.as_ptr()) }
}

/// The call a name resolved to, or `None` when this library does not carry
/// it.
#[cfg(any(not(hvf_backend = "stub"), test))]
fn resolve_call<T: Copy>(resolve: impl Fn(&CStr) -> *mut c_void, name: &'static CStr) -> Option<T> {
    let address = resolve(name);
    if address.is_null() {
        return None;
    }
    // SAFETY: a function pointer has the size of a data pointer on every
    // target this crate builds for, and `T` is the signature the symbol
    // declares.
    Some(unsafe { std::mem::transmute_copy(&address) })
}

/// One call that only some libraries carry, resolved once per process.
///
/// The cache keeps a null answer, so a library that does not carry the call is
/// asked once and every later caller reads [`Error::Unsupported`] without
/// reaching `dlsym`. The resolver is a parameter so a build without the
/// library still exercises the null answer and the cache.
#[cfg(any(not(hvf_backend = "stub"), test))]
fn cached_call<'cache, T: Copy>(
    cache: &'cache OnceLock<Option<T>>,
    resolve: impl Fn(&CStr) -> *mut c_void,
    name: &'static CStr,
    call: &'static str,
) -> Result<&'cache T, Error> {
    match cache.get_or_init(|| resolve_call(resolve, name)) {
        Some(resolved) => Ok(resolved),
        None => Err(Error::Unsupported { call }),
    }
}

/// The process-wide answer for `hv_vm_destroy`.
#[cfg(not(hvf_backend = "stub"))]
static VM_DESTROY: OnceLock<Option<VmDestroy>> = OnceLock::new();

/// The process-wide answer for `hv_vm_get_max_vcpu_count`.
#[cfg(not(hvf_backend = "stub"))]
static MAX_VCPU_COUNT: OnceLock<Option<VmGetMaxVcpuCount>> = OnceLock::new();

use std::marker::PhantomData;

/// The in-kernel GICv3 configuration, which only a host that carries
/// `hv_gic_config_create` can produce.
#[cfg(not(hvf_backend = "stub"))]
#[derive(Debug)]
pub struct GicConfig {
    handle: *mut c_void,
}

#[cfg(not(hvf_backend = "stub"))]
impl GicConfig {
    /// Creates the configuration the GIC calls fill.
    pub fn create() -> Result<Self, Error> {
        let calls = GicCalls::get()?;
        // SAFETY: no argument crosses this call; a null answer means the host
        // refused to allocate a configuration.
        let handle = unsafe { (calls.config_create)() };
        if handle.is_null() {
            return Err(Error::NoHandle {
                call: "hv_gic_config_create",
            });
        }
        Ok(GicConfig { handle })
    }

    /// Places the distributor's window at a guest physical address.
    pub fn set_distributor_base(&mut self, base: u64) -> Result<(), Error> {
        let calls = GicCalls::get()?;
        // SAFETY: the handle is the live configuration this value owns, and
        // the base is a plain integer.
        check(
            "hv_gic_config_set_distributor_base",
            // SAFETY: as above.
            unsafe { (calls.config_set_distributor_base)(self.handle, base) },
        )
    }

    /// Places the redistributor's window at a guest physical address.
    pub fn set_redistributor_base(&mut self, base: u64) -> Result<(), Error> {
        let calls = GicCalls::get()?;
        // SAFETY: the handle is the live configuration this value owns, and
        // the base is a plain integer.
        check(
            "hv_gic_config_set_redistributor_base",
            // SAFETY: as above.
            unsafe { (calls.config_set_redistributor_base)(self.handle, base) },
        )
    }
}

/// The in-kernel GICv3 of a host that carries `hv_gic_create`.
#[cfg(not(hvf_backend = "stub"))]
#[derive(Debug)]
pub struct Gic;

#[cfg(not(hvf_backend = "stub"))]
impl Gic {
    /// Installs the GIC the configuration describes, between `hv_vm_create`
    /// and the first `hv_vcpu_create`.
    pub fn create(config: GicConfig) -> Result<Self, Error> {
        let calls = GicCalls::get()?;
        // SAFETY: the handle is the live configuration the caller consumed,
        // and the library copies what it needs before returning.
        check("hv_gic_create", unsafe { (calls.create)(config.handle) })?;
        Ok(Gic)
    }

    /// Raises or lowers one SPI line.
    pub fn set_spi(&self, line: u32, level: bool) -> Result<(), Error> {
        let calls = GicCalls::get()?;
        // SAFETY: both arguments are plain values.
        check("hv_gic_set_spi", unsafe { (calls.set_spi)(line, level) })
    }
}

/// The `hv_gic_*` calls a host resolved, or the null answer that says it
/// carries none of them.
#[cfg(any(not(hvf_backend = "stub"), test))]
#[derive(Debug)]
struct GicCalls {
    config_create: GicConfigCreate,
    config_set_distributor_base: GicConfigSetBase,
    config_set_redistributor_base: GicConfigSetBase,
    create: GicCreate,
    set_spi: GicSetSpi,
}

#[cfg(not(hvf_backend = "stub"))]
impl GicCalls {
    /// The calls this host carries, resolved once per process.
    ///
    /// A host that answers null for any of them takes the userspace
    /// controller path, so the first null answer is cached and reported as
    /// [`Error::Unsupported`] for every later caller.
    fn get() -> Result<&'static GicCalls, Error> {
        cached_gic_calls(&GIC_CALLS, resolve_symbol)
    }
}

/// The process-wide answer of [`resolve_all_gic_calls`], so one host is asked
/// once.
#[cfg(not(hvf_backend = "stub"))]
static GIC_CALLS: OnceLock<Option<GicCalls>> = OnceLock::new();

/// The resolved calls, or the [`Error::Unsupported`] the cache keeps after a
/// null answer.
///
/// The resolver is a parameter so that a build without the library still
/// exercises the null answer, the cache, and the error it produces.
#[cfg(any(not(hvf_backend = "stub"), test))]
fn cached_gic_calls(
    cache: &OnceLock<Option<GicCalls>>,
    resolve: impl Fn(&CStr) -> *mut c_void,
) -> Result<&GicCalls, Error> {
    match cache.get_or_init(|| resolve_all_gic_calls(resolve)) {
        Some(calls) => Ok(calls),
        None => Err(Error::Unsupported {
            call: "hv_gic_create",
        }),
    }
}

/// Resolves each `hv_gic_*` name, and answers `None` at the first null answer
/// so a host that carries only some of them is asked no further.
#[cfg(any(not(hvf_backend = "stub"), test))]
fn resolve_all_gic_calls(resolve: impl Fn(&CStr) -> *mut c_void) -> Option<GicCalls> {
    Some(GicCalls {
        create: resolve_call(&resolve, c"hv_gic_create")?,
        config_create: resolve_call(&resolve, c"hv_gic_config_create")?,
        config_set_distributor_base: resolve_call(&resolve, c"hv_gic_config_set_distributor_base")?,
        config_set_redistributor_base: resolve_call(
            &resolve,
            c"hv_gic_config_set_redistributor_base",
        )?,
        set_spi: resolve_call(&resolve, c"hv_gic_set_spi")?,
    })
}

/// The stub's GIC configuration, which no call can produce.
#[cfg(hvf_backend = "stub")]
#[derive(Debug)]
pub struct GicConfig {
    _empty: (),
}

#[cfg(hvf_backend = "stub")]
impl GicConfig {
    /// Answers that this backend does not carry the in-kernel GIC.
    pub fn create() -> Result<Self, Error> {
        Err(Error::Unsupported {
            call: "hv_gic_config_create",
        })
    }

    /// Answers that this backend does not carry the in-kernel GIC.
    pub fn set_distributor_base(&mut self, _base: u64) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_gic_config_set_distributor_base",
        })
    }

    /// Answers that this backend does not carry the in-kernel GIC.
    pub fn set_redistributor_base(&mut self, _base: u64) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_gic_config_set_redistributor_base",
        })
    }
}

/// The stub's in-kernel GIC.
#[cfg(hvf_backend = "stub")]
#[derive(Debug)]
pub struct Gic;

#[cfg(hvf_backend = "stub")]
impl Gic {
    /// Answers that this backend does not carry the in-kernel GIC.
    pub fn create(_config: GicConfig) -> Result<Self, Error> {
        Err(Error::Unsupported {
            call: "hv_gic_create",
        })
    }

    /// Answers that this backend does not carry the in-kernel GIC.
    pub fn set_spi(&self, _line: u32, _level: bool) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "hv_gic_set_spi",
        })
    }
}

/// The VM. Creating it is what makes the host's hypervisor carry a guest.
#[derive(Debug)]
pub struct Vm {
    _private: PhantomData<*mut u8>,
    /// How many `hv_vm_map` calls have succeeded.
    mapped_ranges: AtomicUsize,
}

impl Vm {
    /// Creates the VM.
    pub fn create() -> Result<Self, Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // SAFETY: a null configuration asks for the default, which is the
            // only form this mode uses.
            check("hv_vm_create", unsafe {
                ffi::hv_vm_create(std::ptr::null_mut())
            })?;
            Ok(Vm {
                _private: PhantomData,
                mapped_ranges: AtomicUsize::new(0),
            })
        }
        #[cfg(hvf_backend = "stub")]
        {
            Err(Error::Unsupported {
                call: "hv_vm_create",
            })
        }
    }

    /// Maps one guest RAM range.
    pub fn map(&self, region: GuestRamRegion) -> Result<(), Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            map_and_count(&self.mapped_ranges, || {
                // SAFETY: the caller owns `region.host_address` for
                // `region.length` bytes, and the length is a whole number of
                // host pages, which is the library's contract.
                let code = unsafe {
                    ffi::hv_vm_map(
                        region.host_address.cast(),
                        region.guest_address,
                        region.length,
                        u64::from(region.flags.bits()),
                    )
                };
                check("hv_vm_map", code)
            })
        }
        #[cfg(hvf_backend = "stub")]
        {
            let _ = region;
            map_and_count(&self.mapped_ranges, || {
                Err(Error::Unsupported { call: "hv_vm_map" })
            })
        }
    }

    /// How many guest RAM ranges this VM has mapped.
    ///
    /// This counts successful [`Vm::map`] calls and no call decrements it, so
    /// an unmapped range stays counted.
    pub fn mapped_range_count(&self) -> usize {
        self.mapped_ranges.load(Ordering::SeqCst)
    }

    /// Removes one guest RAM mapping.
    pub fn unmap(&self, region: GuestRamRegion) -> Result<(), Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // SAFETY: both arguments are plain values.
            let code = unsafe { ffi::hv_vm_unmap(region.guest_address, region.length) };
            check("hv_vm_unmap", code)
        }
        #[cfg(hvf_backend = "stub")]
        {
            let _ = region;
            Err(Error::Unsupported {
                call: "hv_vm_unmap",
            })
        }
    }

    /// The number of vCPUs this host can carry.
    pub fn max_vcpu_count() -> Result<u32, Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            let call = cached_call(
                &MAX_VCPU_COUNT,
                resolve_symbol,
                c"hv_vm_get_max_vcpu_count",
                "hv_vm_get_max_vcpu_count",
            )?;
            let mut count = 0;
            // SAFETY: the callee writes one `u32` through the pointer, which
            // is a live local for the call.
            let code = unsafe { call(&mut count) };
            check("hv_vm_get_max_vcpu_count", code)?;
            Ok(count)
        }
        #[cfg(hvf_backend = "stub")]
        {
            Err(Error::Unsupported {
                call: "hv_vm_get_max_vcpu_count",
            })
        }
    }

    /// Creates one vCPU of this VM, which the current thread then owns.
    pub fn create_vcpu(&self, index: u32) -> Result<Vcpu, Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            let mut vcpu = 0;
            let mut exit: *mut RawVcpuExit = std::ptr::null_mut();
            // SAFETY: both pointers are live locals, the configuration is the
            // default, and the call runs on the thread that owns the vCPU.
            let code = unsafe { ffi::hv_vcpu_create(&mut vcpu, &mut exit, std::ptr::null_mut()) };
            check("hv_vcpu_create", code)?;
            if exit.is_null() {
                return Err(Error::NoHandle {
                    call: "hv_vcpu_create",
                });
            }
            Ok(Vcpu { vcpu, index, exit })
        }
        #[cfg(hvf_backend = "stub")]
        {
            let _ = index;
            Err(Error::Unsupported {
                call: "hv_vcpu_create",
            })
        }
    }
}

// SAFETY: the value owns one process-wide hypervisor VM and nothing else. Its
// only mutable state is `mapped_ranges`, an atomic, and every method that
// reaches the VM takes `&self`, so moving the value to another thread moves no
// borrow with it. `hv_vm_map`, `hv_vm_unmap` and `hv_vm_destroy` are documented
// as callable from any thread of the process that created the VM.
unsafe impl Send for Vm {}

// SAFETY: as for `Send`, the VM's state is the process's and the atomic above
// is the only value a `&self` method writes. Every call a shared reference
// makes is one the library accepts from more than one thread at a time.
unsafe impl Sync for Vm {}

impl Drop for Vm {
    fn drop(&mut self) {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // A library that does not carry the call has already been asked
            // once, and nothing more can be done for the VM it leaves behind.
            if let Ok(destroy) = cached_call(
                &VM_DESTROY,
                resolve_symbol,
                c"hv_vm_destroy",
                "hv_vm_destroy",
            ) {
                // SAFETY: the process holds one VM, and this value owns it.
                check("hv_vm_destroy", unsafe { destroy() }).ok();
            }
        }
    }
}

/// One vCPU.
///
/// The library requires a vCPU to be created, run and destroyed on one thread:
/// `hv_vcpu_create` binds the vCPU to the calling thread, `hv_vcpu_run` and the
/// interrupt injection run there, and `Drop` calls `hv_vcpu_destroy` from the
/// thread that drops the value. The thread that creates a vCPU therefore owns
/// it for its whole life, which is why this type is neither `Send` nor `Sync`.
/// A machine gives each vCPU its own carrier thread, and that carrier creates
/// its vCPU, runs it and drops it.
///
/// A thread that is not the owner reaches a running vCPU through [`Vcpu::id`],
/// which carries the identifier `hv_vcpus_exit` accepts from any thread.
#[derive(Debug)]
pub struct Vcpu {
    #[cfg(not(hvf_backend = "stub"))]
    vcpu: ffi::HvVcpu,
    index: u32,
    #[cfg(not(hvf_backend = "stub"))]
    exit: *mut RawVcpuExit,
}

impl Vcpu {
    /// The vCPU's index within its VM.
    pub fn index(&self) -> u32 {
        self.index
    }

    /// The identifier another thread names this vCPU by.
    ///
    /// The value carries no borrow, so a machine keeps one per vCPU and lets a
    /// thread that does not own the vCPU end its run.
    pub fn id(&self) -> VcpuId {
        VcpuId {
            #[cfg(not(hvf_backend = "stub"))]
            vcpu: self.vcpu,
            #[cfg(hvf_backend = "stub")]
            vcpu: 0,
        }
    }

    /// The record the last run filled.
    ///
    /// The library writes through the pointer `hv_vcpu_create` returned, so a
    /// vCPU without one reports the default record.
    pub fn exit(&self) -> VcpuExit {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // SAFETY: the pointer came from `hv_vcpu_create` for this vCPU and
            // stays valid while the vCPU exists; the record is `Copy`.
            unsafe { (*self.exit).into_exit() }
        }
        #[cfg(hvf_backend = "stub")]
        {
            VcpuExit::default()
        }
    }

    /// Runs the guest until it exits.
    pub fn run(&mut self) -> Result<(), Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // SAFETY: the call runs on the thread this vCPU was created on,
            // which the caller guarantees by owning the vCPU there.
            check("hv_vcpu_run", unsafe { ffi::hv_vcpu_run(self.vcpu) })
        }
        #[cfg(hvf_backend = "stub")]
        {
            Err(Error::Unsupported {
                call: "hv_vcpu_run",
            })
        }
    }

    /// Reads a general-purpose register.
    pub fn get_register(&self, register: Register) -> Result<u64, Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            let mut value = 0;
            // SAFETY: the pointer is a live local the callee writes one `u64`
            // through.
            let code = unsafe { ffi::hv_vcpu_get_reg(self.vcpu, register.to_raw(), &mut value) };
            check("hv_vcpu_get_reg", code)?;
            Ok(value)
        }
        #[cfg(hvf_backend = "stub")]
        {
            let _ = register;
            Err(Error::Unsupported {
                call: "hv_vcpu_get_reg",
            })
        }
    }

    /// Writes a general-purpose register.
    pub fn set_register(&self, register: Register, value: u64) -> Result<(), Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // SAFETY: both arguments are plain values.
            let code = unsafe { ffi::hv_vcpu_set_reg(self.vcpu, register.to_raw(), value) };
            check("hv_vcpu_set_reg", code)
        }
        #[cfg(hvf_backend = "stub")]
        {
            let _ = (register, value);
            Err(Error::Unsupported {
                call: "hv_vcpu_set_reg",
            })
        }
    }

    /// Reads a system register.
    pub fn get_system_register(&self, register: SystemRegister) -> Result<u64, Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            let mut value = 0;
            // SAFETY: the pointer is a live local the callee writes one `u64`
            // through.
            let code =
                unsafe { ffi::hv_vcpu_get_sys_reg(self.vcpu, register.to_raw(), &mut value) };
            check("hv_vcpu_get_sys_reg", code)?;
            Ok(value)
        }
        #[cfg(hvf_backend = "stub")]
        {
            let _ = register;
            Err(Error::Unsupported {
                call: "hv_vcpu_get_sys_reg",
            })
        }
    }

    /// Writes a system register.
    pub fn set_system_register(&self, register: SystemRegister, value: u64) -> Result<(), Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // SAFETY: both arguments are plain values.
            let code = unsafe { ffi::hv_vcpu_set_sys_reg(self.vcpu, register.to_raw(), value) };
            check("hv_vcpu_set_sys_reg", code)
        }
        #[cfg(hvf_backend = "stub")]
        {
            let _ = (register, value);
            Err(Error::Unsupported {
                call: "hv_vcpu_set_sys_reg",
            })
        }
    }

    /// Records an interrupt for the next run.
    pub fn set_pending_interrupt(&self, interrupt: InterruptType) -> Result<(), Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // SAFETY: both arguments are plain values.
            let code =
                unsafe { ffi::hv_vcpu_set_pending_interrupt(self.vcpu, interrupt.to_raw(), true) };
            check("hv_vcpu_set_pending_interrupt", code)
        }
        #[cfg(hvf_backend = "stub")]
        {
            let _ = interrupt;
            Err(Error::Unsupported {
                call: "hv_vcpu_set_pending_interrupt",
            })
        }
    }

    /// Masks or unmasks the virtual timer's exit.
    pub fn set_vtimer_mask(&self, masked: bool) -> Result<(), Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // SAFETY: both arguments are plain values.
            let code = unsafe { ffi::hv_vcpu_set_vtimer_mask(self.vcpu, masked) };
            check("hv_vcpu_set_vtimer_mask", code)
        }
        #[cfg(hvf_backend = "stub")]
        {
            let _ = masked;
            Err(Error::Unsupported {
                call: "hv_vcpu_set_vtimer_mask",
            })
        }
    }

    /// The host's `CNTVOFF_EL2`, which maps the host counter onto the guest's.
    pub fn vtimer_offset(&self) -> Result<u64, Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            let mut offset = 0;
            // SAFETY: the pointer is a live local the callee writes one `u64`
            // through.
            let code = unsafe { ffi::hv_vcpu_get_vtimer_offset(self.vcpu, &mut offset) };
            check("hv_vcpu_get_vtimer_offset", code)?;
            Ok(offset)
        }
        #[cfg(hvf_backend = "stub")]
        {
            Err(Error::Unsupported {
                call: "hv_vcpu_get_vtimer_offset",
            })
        }
    }

    /// Ends the vCPU's run, which is how a notification reaches a vCPU that is
    /// inside `hv_vcpu_run`.
    pub fn request_exit(&self) -> Result<(), Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            let mut vcpu = self.vcpu;
            // SAFETY: the list holds one live vCPU identifier.
            let code = unsafe { ffi::hv_vcpus_exit(&mut vcpu, 1) };
            check("hv_vcpus_exit", code)
        }
        #[cfg(hvf_backend = "stub")]
        {
            Err(Error::Unsupported {
                call: "hv_vcpus_exit",
            })
        }
    }
}

/// One vCPU's identifier, which names it to `hv_vcpus_exit` from any thread.
///
/// A machine keeps one per vCPU so a thread that does not own the vCPU can end
/// its run. The value names the vCPU and owns nothing: it stays usable while
/// the vCPU exists, and the machine drops it no later than the vCPU.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct VcpuId {
    #[cfg_attr(hvf_backend = "stub", allow(dead_code))]
    vcpu: u64,
}

impl VcpuId {
    /// A placeholder identifier for tests that exercise the bookkeeping around
    /// published identifiers without a hypervisor. It names no vCPU, so no
    /// call may use it.
    #[doc(hidden)]
    pub fn for_test() -> Self {
        VcpuId { vcpu: 0 }
    }

    /// Ends the vCPU's run, which is how a notification reaches a vCPU that is
    /// inside `hv_vcpu_run`. A call for a vCPU that is not running is not an
    /// error: the library records the request and the next run returns at once.
    pub fn request_exit(self) -> Result<(), Error> {
        #[cfg(not(hvf_backend = "stub"))]
        {
            let mut vcpu = self.vcpu;
            // SAFETY: the list holds one live vCPU identifier, and the callee
            // only reads the list; a stale identifier is the caller's to
            // prevent, and the machine drops each identifier with its vCPU.
            let code = unsafe { ffi::hv_vcpus_exit(&mut vcpu, 1) };
            check("hv_vcpus_exit", code)
        }
        #[cfg(hvf_backend = "stub")]
        {
            Err(Error::Unsupported {
                call: "hv_vcpus_exit",
            })
        }
    }
}

impl Drop for Vcpu {
    fn drop(&mut self) {
        #[cfg(not(hvf_backend = "stub"))]
        {
            // SAFETY: this value owns the identifier `hv_vcpu_create`
            // returned, and the call runs on the thread that created it,
            // which is the thread that owns the vCPU.
            check("hv_vcpu_destroy", unsafe {
                ffi::hv_vcpu_destroy(self.vcpu)
            })
            .ok();
        }
    }
}

/// Runs one mapping call and counts it only when it succeeded.
fn map_and_count(
    mapped: &AtomicUsize,
    map: impl FnOnce() -> Result<(), Error>,
) -> Result<(), Error> {
    map()?;
    mapped.fetch_add(1, Ordering::SeqCst);
    Ok(())
}

/// Turns a raw `hv_return_t` into the result the wrappers answer.
#[cfg_attr(hvf_backend = "stub", allow(dead_code))]
fn check(call: &'static str, code: u64) -> Result<(), Error> {
    if code == HV_SUCCESS {
        Ok(())
    } else {
        Err(Error::from_return_code(call, code))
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
    fn the_two_codes_are_distinct_in_the_message_they_produce() {
        let unsupported = Error::from_return_code("hv_vm_create", HV_UNSUPPORTED);
        let denied = Error::from_return_code("hv_vm_create", HV_DENIED);
        assert_ne!(unsupported, denied);
        assert!(unsupported.to_string().contains("not supported"));
        assert!(denied.to_string().contains("denied"));
        assert!(denied.to_string().contains("0xfae94007"));
    }

    #[test]
    fn any_other_code_keeps_its_raw_value_and_the_call_name() {
        let error = Error::from_return_code("hv_vcpu_run", 0xfae9_4002);
        assert_eq!(
            error,
            Error::Failed {
                call: "hv_vcpu_run",
                code: 0xfae9_4002
            }
        );
        assert!(error.to_string().contains("0xfae94002"));
        assert!(error.to_string().contains("hv_vcpu_run"));
        assert_eq!(error.call(), "hv_vcpu_run");
    }

    #[test]
    fn success_is_not_an_error() {
        assert_eq!(check("hv_vm_create", HV_SUCCESS), Ok(()));
        assert!(check("hv_vm_create", HV_DENIED).is_err());
    }

    #[test]
    fn the_exit_reason_values_are_the_enumerations_order() {
        for reason in [
            ExitReason::Canceled,
            ExitReason::Exception,
            ExitReason::VtimerActivated,
            ExitReason::Unknown,
        ] {
            assert_eq!(ExitReason::from_raw(reason.to_raw()), reason);
        }
        assert_eq!(ExitReason::from_raw(9), ExitReason::Unknown);
    }

    #[test]
    #[cfg(not(hvf_backend = "stub"))]
    fn a_raw_exit_record_reaches_the_safe_record_field_for_field() {
        let raw = RawVcpuExit {
            reason: ExitReason::Exception.to_raw(),
            exception: RawException {
                syndrome: 0x9600_0046,
                virtual_address: 0x0900_0000,
                physical_address: 0x0400_0000,
            },
        };
        let exit = raw.into_exit();
        assert_eq!(exit.reason, ExitReason::Exception);
        assert_eq!(exit.exception.syndrome, 0x9600_0046);
        assert_eq!(exit.exception.virtual_address, 0x0900_0000);
        assert_eq!(exit.exception.physical_address, 0x0400_0000);
    }

    #[test]
    fn the_register_numbers_are_the_ones_hv_vcpu_types_h_declares() {
        assert_eq!(Register::X(0).to_raw(), 0);
        assert_eq!(Register::X(30).to_raw(), 30);
        assert_eq!(Register::Pc.to_raw(), 31);
        assert_eq!(Register::Pstate.to_raw(), 34);
        assert_eq!(SystemRegister::CntvCtlEl0.to_raw(), 0xdf19);
        assert_eq!(SystemRegister::CntvCvalEl0.to_raw(), 0xdf1a);
        assert_eq!(InterruptType::Irq.to_raw(), 0);
        assert_eq!(InterruptType::Fiq.to_raw(), 1);
    }

    #[test]
    fn this_build_names_its_backend() {
        assert!(["hypervisor", "ios-library", "stub"].contains(&BACKEND.name()));
    }

    /// The stub is what a host without the frameworks builds, so every call
    /// it carries answers [`Error::Unsupported`] and names itself.
    #[cfg(hvf_backend = "stub")]
    #[test]
    fn the_stub_names_every_call_it_does_not_carry() {
        assert!(matches!(
            Vm::create(),
            Err(Error::Unsupported {
                call: "hv_vm_create"
            })
        ));
        assert!(matches!(
            Vm::max_vcpu_count(),
            Err(Error::Unsupported {
                call: "hv_vm_get_max_vcpu_count"
            })
        ));
        assert!(matches!(
            GicConfig::create(),
            Err(Error::Unsupported {
                call: "hv_gic_config_create"
            })
        ));
        assert!(matches!(
            Gic::create(GicConfig { _empty: () }),
            Err(Error::Unsupported {
                call: "hv_gic_create"
            })
        ));
        assert!(matches!(
            Gic.set_spi(4, true),
            Err(Error::Unsupported {
                call: "hv_gic_set_spi"
            })
        ));
    }

    /// A resolver that answers real addresses until one name is missing is
    /// reported as [`Error::Unsupported`], and the cache keeps that answer
    /// instead of asking again.
    #[test]
    fn a_missing_symbol_is_cached_as_unsupported() {
        unsafe extern "C" fn answer_set_base(_handle: *mut c_void, _base: u64) -> u64 {
            HV_SUCCESS
        }
        unsafe extern "C" fn answer_create(_handle: *mut c_void) -> u64 {
            HV_SUCCESS
        }

        let cache = OnceLock::new();
        let asked = AtomicUsize::new(0);
        let first = cached_gic_calls(&cache, |name| {
            asked.fetch_add(1, Ordering::SeqCst);
            match name.to_bytes() {
                b"hv_gic_create" => answer_create as *mut c_void,
                b"hv_gic_config_set_distributor_base" => answer_set_base as *mut c_void,
                // `hv_gic_config_create` and the names after it are absent,
                // so resolution stops at the first one it reaches.
                _ => std::ptr::null_mut(),
            }
        });
        assert!(matches!(
            first,
            Err(Error::Unsupported {
                call: "hv_gic_create"
            })
        ));
        assert_eq!(asked.load(Ordering::SeqCst), 2);

        let second = cached_gic_calls(&cache, |_| {
            asked.fetch_add(1, Ordering::SeqCst);
            std::ptr::null_mut()
        });
        assert!(second.is_err());
        assert_eq!(asked.load(Ordering::SeqCst), 2);
    }

    /// A call that only some libraries carry answers [`Error::Unsupported`]
    /// when the resolver finds nothing, and the null answer is cached: the
    /// resolver is asked once, not once per caller.
    #[test]
    fn an_absent_vm_call_is_cached_as_unsupported() {
        let cache = OnceLock::new();
        let asked = AtomicUsize::new(0);
        let first: Result<&VmDestroy, Error> = cached_call(
            &cache,
            |_| {
                asked.fetch_add(1, Ordering::SeqCst);
                std::ptr::null_mut()
            },
            c"hv_vm_destroy",
            "hv_vm_destroy",
        );
        assert!(matches!(
            first,
            Err(Error::Unsupported {
                call: "hv_vm_destroy"
            })
        ));
        assert_eq!(asked.load(Ordering::SeqCst), 1);

        let second: Result<&VmDestroy, Error> = cached_call(
            &cache,
            |_| {
                asked.fetch_add(1, Ordering::SeqCst);
                std::ptr::null_mut()
            },
            c"hv_vm_destroy",
            "hv_vm_destroy",
        );
        assert!(second.is_err());
        assert_eq!(asked.load(Ordering::SeqCst), 1);
    }

    /// A call the library does carry runs through the cache, which is what
    /// keeps [`Drop for Vm`] effective on a host that destroys the VM.
    #[test]
    fn a_present_vm_call_runs_through_the_cache() {
        static DESTROYED: AtomicUsize = AtomicUsize::new(0);

        unsafe extern "C" fn answer_destroy() -> u64 {
            DESTROYED.fetch_add(1, Ordering::SeqCst);
            HV_SUCCESS
        }

        let cache = OnceLock::new();
        let destroy: &VmDestroy = cached_call(
            &cache,
            |name| match name.to_bytes() {
                b"hv_vm_destroy" => answer_destroy as *mut c_void,
                _ => std::ptr::null_mut(),
            },
            c"hv_vm_destroy",
            "hv_vm_destroy",
        )
        .expect("the symbol resolved");
        // SAFETY: the resolver answered the function above, whose signature
        // `VmDestroy` declares, and no argument crosses the call.
        assert_eq!(unsafe { destroy() }, HV_SUCCESS);
        assert_eq!(DESTROYED.load(Ordering::SeqCst), 1);
    }

    /// The handle `resolve_symbol` passes to `dlsym` is the one the platform
    /// defines, not another platform's: dyld reads a null handle as an
    /// ordinary `dlopen` handle and rejects it, so the Darwin value is
    /// `(void *)-2`. A change to a single value fails here on the host that
    /// runs the suite.
    #[test]
    fn the_search_handle_has_the_platform_value() {
        let value = RTLD_DEFAULT as isize;
        #[cfg(target_vendor = "apple")]
        assert_eq!(value, -2, "Darwin defines RTLD_DEFAULT as (void *)-2");
        #[cfg(not(target_vendor = "apple"))]
        assert_eq!(value, 0, "glibc defines RTLD_DEFAULT as null");
    }

    /// A resolved symbol is called through the cache, and a later caller gets
    /// the same resolution without asking the resolver again.
    #[test]
    fn a_resolved_call_runs_and_later_callers_reuse_it() {
        static CONFIG: u8 = 0;

        unsafe extern "C" fn answer_config_create() -> *mut c_void {
            std::ptr::addr_of!(CONFIG).cast_mut().cast()
        }
        unsafe extern "C" fn answer_set_base(_handle: *mut c_void, _base: u64) -> u64 {
            HV_SUCCESS
        }
        unsafe extern "C" fn answer_create(_handle: *mut c_void) -> u64 {
            HV_SUCCESS
        }
        unsafe extern "C" fn answer_set_spi(_line: u32, _level: bool) -> u64 {
            HV_SUCCESS
        }

        let cache = OnceLock::new();
        let asked = AtomicUsize::new(0);
        let resolve = |name: &CStr| {
            asked.fetch_add(1, Ordering::SeqCst);
            match name.to_bytes() {
                b"hv_gic_create" => answer_create as *mut c_void,
                b"hv_gic_config_create" => answer_config_create as *mut c_void,
                b"hv_gic_config_set_distributor_base" | b"hv_gic_config_set_redistributor_base" => {
                    answer_set_base as *mut c_void
                }
                b"hv_gic_set_spi" => answer_set_spi as *mut c_void,
                _ => std::ptr::null_mut(),
            }
        };

        let calls = cached_gic_calls(&cache, resolve).expect("every name resolved");
        assert_eq!(asked.load(Ordering::SeqCst), 5);
        // SAFETY: each field was resolved from the function above whose
        // signature the target type declares.
        let handle = unsafe { (calls.config_create)() };
        assert_eq!(handle, std::ptr::addr_of!(CONFIG).cast_mut().cast());
        // SAFETY: the handle is the live configuration the call would fill,
        // and the base is a plain integer.
        let code = unsafe { (calls.config_set_distributor_base)(handle, 0x0800_0000) };
        assert_eq!(code, HV_SUCCESS);
        // SAFETY: as above, with the other window's address.
        let code = unsafe { (calls.config_set_redistributor_base)(handle, 0x080a_0000) };
        assert_eq!(code, HV_SUCCESS);
        // SAFETY: the handle is a configuration this test owns.
        let code = unsafe { (calls.create)(handle) };
        assert_eq!(code, HV_SUCCESS);
        // SAFETY: both arguments are plain values.
        let code = unsafe { (calls.set_spi)(4, true) };
        assert_eq!(code, HV_SUCCESS);

        let again = cached_gic_calls(&cache, |_| {
            asked.fetch_add(1, Ordering::SeqCst);
            std::ptr::null_mut()
        })
        .expect("the cache keeps the resolved calls");
        assert!(std::ptr::eq(calls, again));
        assert_eq!(asked.load(Ordering::SeqCst), 5);
    }

    /// Each successful mapping is counted once, and a failed one is not
    /// counted at all.
    #[test]
    fn a_mapping_is_counted_only_when_it_succeeded() {
        let mapped = AtomicUsize::new(0);
        for _ in 0..3 {
            map_and_count(&mapped, || Ok(())).expect("a successful mapping");
        }
        assert_eq!(mapped.load(Ordering::SeqCst), 3);
        let refused = map_and_count(&mapped, || Err(Error::Unsupported { call: "hv_vm_map" }));
        assert!(refused.is_err());
        assert_eq!(mapped.load(Ordering::SeqCst), 3);
    }

    #[test]
    fn a_null_handle_is_not_reported_as_a_zero_return_code() {
        let error = Error::NoHandle {
            call: "hv_gic_config_create",
        };
        assert_eq!(
            error,
            Error::NoHandle {
                call: "hv_gic_config_create"
            }
        );
        assert_eq!(error.call(), "hv_gic_config_create");
        assert!(error.to_string().contains("hv_gic_config_create"));
        assert!(error.to_string().contains("no handle"));
        assert!(!error.is_unsupported());
    }
}
