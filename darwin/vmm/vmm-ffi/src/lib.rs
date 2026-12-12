// SPDX-License-Identifier: GPL-2.0-or-later
//! The C entry points the host links to run the HVF monitor.
//!
//! Every exported function copies what its caller passes, validates it once at
//! this boundary, and then calls `vmm`'s safe API. The handle owns one
//! machine behind a mutex and a stop signal that is readable without it, so a
//! stop request from another thread never waits for an active run.

#![deny(clippy::undocumented_unsafe_blocks)]
// The entry points stay safe functions: a C caller cannot carry a Rust safety
// contract, so each one validates its arguments once at this boundary.
#![allow(clippy::not_unsafe_ptr_arg_deref)]

use std::ffi::{CStr, c_char, c_int};
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use vmm::machine::StopSignal;
use vmm::{BlockImage, Error, Machine, MachineConfig, RunEnd};

/// `UML_HVF_VMM_OK` and the failures `uml_hvf_vmm.h` numbers, returned negated.
const OK: c_int = 0;
const INVALID_ARGUMENT: c_int = 1;
const UNSUPPORTED: c_int = 3;
const RUNTIME_ERROR: c_int = 4;

/// `UML_HVF_BLOCK_IMAGE_READ_ONLY`: the guest may not write the image.
const BLOCK_IMAGE_READ_ONLY: u64 = 1 << 0;

/// `enum uml_hvf_run_end_kind`.
const RUN_END_POWER_OFF: c_int = 0;
const RUN_END_RESTART: c_int = 1;
const RUN_END_STOPPED: c_int = 2;
const RUN_END_FAILED: c_int = 3;

/// The monitor one C caller holds.
pub struct Monitor {
    machine: Mutex<Machine>,
    stopping: StopSignal,
    running: AtomicBool,
}

impl Monitor {
    /// Maps a monitor failure onto the header's error constants.
    fn error_code(error: &Error) -> c_int {
        match error {
            Error::InvalidConfiguration(_) => INVALID_ARGUMENT,
            error if error.is_unsupported() => UNSUPPORTED,
            _ => RUNTIME_ERROR,
        }
    }

    /// Maps a run's end onto `enum uml_hvf_run_end_kind`.
    fn run_end_code(end: RunEnd) -> c_int {
        match end {
            RunEnd::PowerOff => RUN_END_POWER_OFF,
            RunEnd::Restart => RUN_END_RESTART,
            RunEnd::Stopped => RUN_END_STOPPED,
            RunEnd::Failed => RUN_END_FAILED,
        }
    }
}

/// Copies a caller's required string.
///
/// # Safety
///
/// `text` must point to a NUL-terminated string that stays valid for the call.
unsafe fn required_string(text: *const c_char) -> Result<String, c_int> {
    // SAFETY: the caller guarantees a valid NUL-terminated string.
    let bytes = unsafe { CStr::from_ptr(text) };
    bytes
        .to_str()
        .map(str::to_owned)
        .map_err(|_| INVALID_ARGUMENT)
}

/// Copies a caller's optional string.
///
/// # Safety
///
/// `text` must be null or point to a NUL-terminated string that stays valid
/// for the call.
unsafe fn optional_string(text: *const c_char) -> Result<Option<String>, c_int> {
    if text.is_null() {
        return Ok(None);
    }
    // SAFETY: the null case is handled above, and the caller guarantees a NUL
    // terminator otherwise.
    unsafe { required_string(text) }.map(Some)
}

/// Copies one caller-owned array of strings.
///
/// # Safety
///
/// `items` must name `count` readable `*const c_char` entries, each either
/// null or NUL-terminated and valid for the call.
unsafe fn string_array(items: *const *const c_char, count: usize) -> Result<Vec<String>, c_int> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if items.is_null() {
        return Err(INVALID_ARGUMENT);
    }
    // SAFETY: the count is non-zero and the caller guarantees that many
    // readable entries.
    let entries = unsafe { std::slice::from_raw_parts(items, count) };
    entries
        .iter()
        .map(|entry| {
            if entry.is_null() {
                return Err(INVALID_ARGUMENT);
            }
            // SAFETY: the entry is non-null and NUL-terminated.
            unsafe { required_string(*entry) }
        })
        .collect()
}

/// Copies the configuration a caller passes.
///
/// # Safety
///
/// `config` must point to a readable `struct uml_hvf_config` whose strings and
/// arrays stay valid for the call.
unsafe fn machine_config(config: *const UmlHvfConfig) -> Result<MachineConfig, c_int> {
    // SAFETY: the caller guarantees a readable structure.
    let config = unsafe { &*config };
    if config.kernel_path.is_null() {
        return Err(INVALID_ARGUMENT);
    }

    // SAFETY: the kernel path is non-null and NUL-terminated.
    let kernel_path = unsafe { required_string(config.kernel_path) }?;
    // SAFETY: the FDT path is null or NUL-terminated.
    let fdt_path = unsafe { optional_string(config.fdt_path) }?.map(PathBuf::from);
    // SAFETY: the socket array is empty or names that many valid strings.
    let sockets = unsafe { string_array(config.device_sockets, config.device_socket_count) }?;
    let device_sockets = sockets.into_iter().map(PathBuf::from).collect();

    let block_images = if config.block_image_count == 0 {
        Vec::new()
    } else {
        if config.block_images.is_null() {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: the count is non-zero and the caller guarantees that many
        // readable entries.
        let images =
            unsafe { std::slice::from_raw_parts(config.block_images, config.block_image_count) };
        images
            .iter()
            .map(|image| {
                if image.name.is_null() || image.path.is_null() {
                    return Err(INVALID_ARGUMENT);
                }
                // SAFETY: both entries are non-null and NUL-terminated.
                let name = unsafe { required_string(image.name) }?;
                // SAFETY: the path is non-null and NUL-terminated.
                let path = unsafe { required_string(image.path) }?;
                Ok(BlockImage {
                    name,
                    path: PathBuf::from(path),
                    read_only: image.flags & BLOCK_IMAGE_READ_ONLY != 0,
                })
            })
            .collect::<Result<Vec<_>, _>>()?
    };

    Ok(MachineConfig {
        guest_ram_bytes: config.guest_ram_bytes,
        vcpu_count: config.vcpu_count,
        kernel_path: PathBuf::from(kernel_path),
        fdt_path,
        device_sockets,
        block_images,
        // `struct uml_hvf_config` has no flag for the network device yet, so
        // the C host keeps it off.
        net: false,
        stop_timeout: Duration::from_millis(config.stop_timeout_millis),
    })
}

/// `struct uml_hvf_config`, as `uml_hvf_vmm.h` declares it.
#[repr(C)]
pub struct UmlHvfConfig {
    guest_ram_bytes: u64,
    vcpu_count: u32,
    kernel_path: *const c_char,
    fdt_path: *const c_char,
    device_sockets: *const *const c_char,
    device_socket_count: usize,
    block_images: *const UmlHvfBlockImage,
    block_image_count: usize,
    stop_timeout_millis: u64,
}

/// `struct uml_hvf_block_image`, as `uml_hvf_vmm.h` declares it.
#[repr(C)]
pub struct UmlHvfBlockImage {
    name: *const c_char,
    path: *const c_char,
    flags: u64,
}

#[unsafe(no_mangle)]
pub extern "C" fn uml_hvf_vmm_create(
    config: *const UmlHvfConfig,
    result: *mut *mut Monitor,
) -> c_int {
    if config.is_null() || result.is_null() {
        return -INVALID_ARGUMENT;
    }
    // SAFETY: both pointers are non-null, and the caller guarantees the
    // structure and its strings stay valid for the call.
    let config = match unsafe { machine_config(config) } {
        Ok(config) => config,
        Err(code) => return -code,
    };
    match Machine::create(config) {
        Ok(machine) => {
            let monitor = Box::new(Monitor {
                stopping: machine.stop_signal(),
                machine: Mutex::new(machine),
                running: AtomicBool::new(false),
            });
            // SAFETY: `result` is non-null and writable, and the caller owns
            // the handle that is written through it.
            unsafe { result.write(Box::into_raw(monitor)) };
            -OK
        }
        Err(error) => -Monitor::error_code(&error),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn uml_hvf_vmm_run(monitor: *mut Monitor, end: *mut c_int) -> c_int {
    if monitor.is_null() {
        return -INVALID_ARGUMENT;
    }
    // SAFETY: the caller guarantees a live handle from `uml_hvf_vmm_create`.
    let monitor = unsafe { &*monitor };
    if monitor.running.swap(true, Ordering::SeqCst) {
        return -RUNTIME_ERROR;
    }
    let outcome = monitor
        .machine
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .run();
    monitor.running.store(false, Ordering::SeqCst);
    match outcome {
        Ok(run_end) => {
            if !end.is_null() {
                // SAFETY: the out parameter is non-null and writable.
                unsafe { end.write(Monitor::run_end_code(run_end)) };
            }
            -OK
        }
        Err(error) => -Monitor::error_code(&error),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn uml_hvf_vmm_stop(monitor: *mut Monitor) -> c_int {
    if monitor.is_null() {
        return -INVALID_ARGUMENT;
    }
    // SAFETY: the caller guarantees a live handle from `uml_hvf_vmm_create`.
    unsafe { &*monitor }.stopping.request();
    -OK
}

#[unsafe(no_mangle)]
pub extern "C" fn uml_hvf_vmm_destroy(monitor: *mut Monitor) {
    if monitor.is_null() {
        return;
    }
    // SAFETY: the pointer came from `uml_hvf_vmm_create`, and the caller
    // guarantees that no other call overlaps this one.
    drop(unsafe { Box::from_raw(monitor) });
}
