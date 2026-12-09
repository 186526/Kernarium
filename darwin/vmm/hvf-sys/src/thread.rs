// SPDX-License-Identifier: GPL-2.0-or-later
//! The thread attributes a vCPU carrier runs under.
//!
//! A vCPU runs on its own OS thread, and the scheduler treats that thread by
//! two values: its name, which the runtime keys on, and its QoS class, which
//! is the one scheduling input the mode uses. [`spawn_vcpu`] applies both
//! through the thread attribute the thread is created with, so they hold from
//! the thread's first instruction; [`ThreadAttributes::apply`] sets them on a
//! thread that is already running.

use std::fmt;

use crate::hv::Error;

#[cfg(target_vendor = "apple")]
use std::ffi::{CStr, CString, c_char, c_void};
#[cfg(target_vendor = "apple")]
use std::ptr;

/// The prefix `darwin/runtime/vcpu_carrier_name.hpp` and
/// `Kernarium/Runtime/KernariumVcpuQos.hpp` both key on.
pub const VCPU_THREAD_NAME_PREFIX: &str = "uml-vcpu-";
/// The suffix those two files expect after the vCPU index.
pub const VCPU_THREAD_NAME_SUFFIX: &str = "-carrier";

/// The QoS class a thread is created with.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum QosClass {
    /// Runs ahead of user-initiated work, which is what a vCPU needs while a
    /// Pencil or a display is driving an interrupt.
    UserInteractive,
    /// Runs at user-initiated priority.
    UserInitiated,
    /// The default class.
    Default,
    /// Runs below user-initiated work, for maintenance.
    Utility,
    /// Runs last, for work nobody waits on.
    Background,
}

impl QosClass {
    /// The class's name, as the QoS API spells it.
    pub fn name(self) -> &'static str {
        match self {
            QosClass::UserInteractive => "user-interactive",
            QosClass::UserInitiated => "user-initiated",
            QosClass::Default => "default",
            QosClass::Utility => "utility",
            QosClass::Background => "background",
        }
    }

    /// The class as the QoS API takes it.
    #[cfg(target_vendor = "apple")]
    fn value(self) -> libc::qos_class_t {
        match self {
            QosClass::UserInteractive => libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE,
            QosClass::UserInitiated => libc::qos_class_t::QOS_CLASS_USER_INITIATED,
            QosClass::Default => libc::qos_class_t::QOS_CLASS_DEFAULT,
            QosClass::Utility => libc::qos_class_t::QOS_CLASS_UTILITY,
            QosClass::Background => libc::qos_class_t::QOS_CLASS_BACKGROUND,
        }
    }

    /// The class a QoS API value names, or `None` for a value it does not
    /// define.
    ///
    /// The value is compared as an integer: `libc` models `qos_class_t` as an
    /// enum, and a class the host reports that the enum does not name is read
    /// without being turned into one.
    #[cfg(target_vendor = "apple")]
    fn from_value(value: u32) -> Option<Self> {
        match value {
            QOS_USER_INTERACTIVE => Some(QosClass::UserInteractive),
            QOS_USER_INITIATED => Some(QosClass::UserInitiated),
            QOS_DEFAULT => Some(QosClass::Default),
            QOS_UTILITY => Some(QosClass::Utility),
            QOS_BACKGROUND => Some(QosClass::Background),
            _ => None,
        }
    }
}

#[cfg(target_vendor = "apple")]
const QOS_USER_INTERACTIVE: u32 = libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE as u32;
#[cfg(target_vendor = "apple")]
const QOS_USER_INITIATED: u32 = libc::qos_class_t::QOS_CLASS_USER_INITIATED as u32;
#[cfg(target_vendor = "apple")]
const QOS_DEFAULT: u32 = libc::qos_class_t::QOS_CLASS_DEFAULT as u32;
#[cfg(target_vendor = "apple")]
const QOS_UTILITY: u32 = libc::qos_class_t::QOS_CLASS_UTILITY as u32;
#[cfg(target_vendor = "apple")]
const QOS_BACKGROUND: u32 = libc::qos_class_t::QOS_CLASS_BACKGROUND as u32;

impl fmt::Display for QosClass {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// The name a vCPU's carrier thread is created with.
pub fn vcpu_thread_name(index: u32) -> String {
    format!("{VCPU_THREAD_NAME_PREFIX}{index}{VCPU_THREAD_NAME_SUFFIX}")
}

#[cfg(target_vendor = "apple")]
mod carrier {
    use std::ffi::{CString, c_void};
    use std::ptr;

    /// The memory a created thread starts with.
    ///
    /// It carries the name to set and the body to run, and the thread frees it
    /// once the body has returned.
    pub struct Carrier {
        pub name: CString,
        pub body: Box<dyn FnOnce() + Send>,
    }

    /// The entry point every carrier thread runs.
    ///
    /// The body is called once, and the carrier is freed before the thread
    /// returns, so nothing outlives the thread.
    pub extern "C" fn trampoline(argument: *mut c_void) -> *mut c_void {
        // SAFETY: `spawn_vcpu` passes the pointer `Box::into_raw` returned for
        // a `Carrier`, and this is the one call that takes it back.
        let carrier = unsafe { Box::from_raw(argument as *mut Carrier) };
        // SAFETY: the string is a live NUL-terminated name, and the call reads
        // it only for the duration of the call.
        unsafe {
            libc::pthread_setname_np(carrier.name.as_ptr());
        }
        (carrier.body)();
        ptr::null_mut()
    }
}

/// The attributes a created thread starts with.
///
/// The values are what the mode sets; [`ThreadAttributes::apply`] applies them
/// to the thread that calls it, and [`spawn_vcpu`] applies them to the thread
/// it creates.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ThreadAttributes {
    name: String,
    qos_class: QosClass,
}

impl ThreadAttributes {
    /// The attributes of a vCPU carrier: its numbered name and the
    /// interactive class.
    pub fn for_vcpu(index: u32) -> Self {
        ThreadAttributes {
            name: vcpu_thread_name(index),
            qos_class: QosClass::UserInteractive,
        }
    }

    /// The attributes of a thread that is not a vCPU carrier.
    pub fn named(name: impl Into<String>) -> Self {
        ThreadAttributes {
            name: name.into(),
            qos_class: QosClass::Default,
        }
    }

    /// Sets the thread's name.
    pub fn set_name(&mut self, name: impl Into<String>) {
        self.name = name.into();
    }

    /// Sets the thread's QoS class.
    pub fn set_qos_class(&mut self, qos_class: QosClass) {
        self.qos_class = qos_class;
    }

    /// The thread's name.
    pub fn name(&self) -> &str {
        &self.name
    }

    /// The thread's QoS class.
    pub fn qos_class(&self) -> QosClass {
        self.qos_class
    }

    /// Applies these attributes to the thread that calls this.
    ///
    /// `pthread_set_qos_class_self_np` changes the class of the thread that is
    /// already running, so the class holds from this call onwards. A caller
    /// that wants it from the first instruction uses [`spawn_vcpu`], which
    /// sets the class on the thread attribute the thread is created with.
    pub fn apply(&self) -> Result<(), Error> {
        #[cfg(target_vendor = "apple")]
        {
            let name = CString::new(self.name.as_str()).map_err(|_| Error::Failed {
                call: "pthread_setname_np",
                code: 0,
            })?;
            // SAFETY: the class is one the API defines and the call takes it
            // by value.
            let class_result =
                unsafe { libc::pthread_set_qos_class_self_np(self.qos_class.value(), 0) };
            if class_result != 0 {
                return Err(Error::Failed {
                    call: "pthread_set_qos_class_self_np",
                    code: class_result as u64,
                });
            }
            // SAFETY: the string is NUL-terminated and live for the call.
            let name_result = unsafe { libc::pthread_setname_np(name.as_ptr()) };
            if name_result != 0 {
                return Err(Error::Failed {
                    call: "pthread_setname_np",
                    code: name_result as u64,
                });
            }
            Ok(())
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            Err(Error::Unsupported {
                call: "pthread_setname_np",
            })
        }
    }
}

/// A thread that runs a vCPU.
///
/// It owns the thread it names. [`join`](CarrierThread::join) waits for it and
/// reports why the call failed; dropping the value joins it as well, ignoring
/// a failure, so a caller that drops every carrier before its VM releases the
/// threads before the VM they run in. Both paths block until the body returns.
pub struct CarrierThread {
    #[cfg(target_vendor = "apple")]
    thread: Option<libc::pthread_t>,
    #[cfg(not(target_vendor = "apple"))]
    thread: Option<std::thread::JoinHandle<()>>,
}

impl CarrierThread {
    /// Waits for the thread to return.
    ///
    /// The body runs once, so a second caller cannot exist: the value is
    /// consumed.
    pub fn join(mut self) -> Result<(), Error> {
        #[cfg(target_vendor = "apple")]
        {
            let thread = self
                .thread
                .take()
                .expect("a carrier thread is joined at most once");
            // SAFETY: the handle names a thread this value created and has not
            // joined, and the value owns it.
            let result = unsafe { libc::pthread_join(thread, ptr::null_mut()) };
            if result != 0 {
                return Err(Error::Failed {
                    call: "pthread_join",
                    code: result as u64,
                });
            }
            Ok(())
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            self.thread
                .take()
                .expect("a carrier thread is joined at most once")
                .join()
                .map_err(|_| Error::Failed {
                    call: "pthread_join",
                    code: 0,
                })
        }
    }
}

impl Drop for CarrierThread {
    /// Joins the thread this value still owns, so dropping a carrier never
    /// leaves it running past the value that names it.
    fn drop(&mut self) {
        #[cfg(target_vendor = "apple")]
        {
            if let Some(thread) = self.thread.take() {
                // SAFETY: the handle names a thread this value created and has
                // not joined, and the value owns it.
                let _ = unsafe { libc::pthread_join(thread, ptr::null_mut()) };
            }
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            if let Some(thread) = self.thread.take() {
                let _ = thread.join();
            }
        }
    }
}

impl fmt::Debug for CarrierThread {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("CarrierThread")
            .finish_non_exhaustive()
    }
}

/// Creates a thread named for `index` and running `body` at the interactive
/// class.
///
/// The name and class are applied through the thread attribute the thread is
/// created with. The body runs on the new thread and the caller gets a handle
/// that joins it.
pub fn spawn_vcpu(
    index: u32,
    body: impl FnOnce() + Send + 'static,
) -> Result<CarrierThread, Error> {
    #[cfg(target_vendor = "apple")]
    {
        let name = CString::new(vcpu_thread_name(index)).map_err(|_| Error::Failed {
            call: "pthread_attr_set_qos_class_np",
            code: 0,
        })?;
        // SAFETY: storage for a C structure the next call initialises, and the
        // `assume_init` below relies on that call having succeeded.
        let mut attribute = std::mem::MaybeUninit::<libc::pthread_attr_t>::uninit();
        let initialised = unsafe { libc::pthread_attr_init(attribute.as_mut_ptr()) };
        if initialised != 0 {
            return Err(Error::Failed {
                call: "pthread_attr_init",
                code: initialised as u64,
            });
        }
        // SAFETY: the call above initialised the storage.
        let mut attribute = unsafe { attribute.assume_init() };
        // SAFETY: the attribute is initialised and live for the call.
        let class_result = unsafe {
            libc::pthread_attr_set_qos_class_np(
                &mut attribute,
                QosClass::UserInteractive.value(),
                0,
            )
        };
        if class_result != 0 {
            // SAFETY: the attribute was initialised above and is not used
            // again.
            unsafe { libc::pthread_attr_destroy(&mut attribute) };
            return Err(Error::Failed {
                call: "pthread_attr_set_qos_class_np",
                code: class_result as u64,
            });
        }
        let carrier = Box::into_raw(Box::new(carrier::Carrier {
            name,
            body: Box::new(body),
        }));
        let mut thread: libc::pthread_t = 0;
        // SAFETY: the attribute is initialised, the trampoline has the
        // signature the call expects, and the pointer came from
        // `Box::into_raw` for a value the trampoline takes back.
        let result = unsafe {
            libc::pthread_create(
                &mut thread,
                &attribute,
                carrier::trampoline,
                carrier as *mut c_void,
            )
        };
        // SAFETY: the attribute was initialised above and is not used again.
        unsafe { libc::pthread_attr_destroy(&mut attribute) };
        if result != 0 {
            // SAFETY: the call started no thread, so no trampoline took the
            // pointer and this is the only owner left.
            drop(unsafe { Box::from_raw(carrier) });
            return Err(Error::Failed {
                call: "pthread_create",
                code: result as u64,
            });
        }
        Ok(CarrierThread {
            thread: Some(thread),
        })
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        let thread = std::thread::Builder::new()
            .name(vcpu_thread_name(index))
            .spawn(body)
            .map_err(|error| Error::Failed {
                call: "pthread_create",
                code: error.raw_os_error().unwrap_or(0) as u64,
            })?;
        Ok(CarrierThread {
            thread: Some(thread),
        })
    }
}

/// The name the calling thread was created with.
pub fn current_thread_name() -> Result<String, Error> {
    #[cfg(target_vendor = "apple")]
    {
        let mut buffer = [0 as c_char; 256];
        // SAFETY: the buffer is a local this call owns and the length is its
        // full size.
        let result = unsafe {
            libc::pthread_getname_np(libc::pthread_self(), buffer.as_mut_ptr(), buffer.len())
        };
        if result != 0 {
            return Err(Error::Failed {
                call: "pthread_getname_np",
                code: result as u64,
            });
        }
        // SAFETY: the call above fills the buffer with a NUL-terminated name
        // when it succeeds.
        let name = unsafe { CStr::from_ptr(buffer.as_ptr()) };
        Ok(name.to_string_lossy().into_owned())
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        std::thread::current()
            .name()
            .map(str::to_owned)
            .ok_or(Error::Unsupported {
                call: "pthread_getname_np",
            })
    }
}

/// The QoS class the calling thread runs under.
pub fn current_thread_qos_class() -> Result<QosClass, Error> {
    #[cfg(target_vendor = "apple")]
    {
        // The class is read as the integer the API writes, so a value the
        // `libc` enum does not name never becomes an enum with no variant.
        let mut class: u32 = 0;
        let mut priority: libc::c_int = 0;
        // SAFETY: both pointers are to locals this call owns, and the class
        // pointer carries the representation the enum is declared with.
        let result = unsafe {
            libc::pthread_get_qos_class_np(
                libc::pthread_self(),
                ptr::addr_of_mut!(class).cast::<libc::qos_class_t>(),
                &mut priority,
            )
        };
        if result != 0 {
            return Err(Error::Failed {
                call: "pthread_get_qos_class_np",
                code: result as u64,
            });
        }
        QosClass::from_value(class).ok_or(Error::Failed {
            call: "pthread_get_qos_class_np",
            code: class as u64,
        })
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        Err(Error::Unsupported {
            call: "pthread_get_qos_class_np",
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_vcpu_carrier_carries_both_its_name_and_its_class() {
        let attributes = ThreadAttributes::for_vcpu(3);
        assert_eq!(attributes.name(), "uml-vcpu-3-carrier");
        assert_eq!(attributes.qos_class(), QosClass::UserInteractive);
    }

    #[test]
    fn a_carrier_name_keys_on_the_prefix_and_suffix_the_runtime_reads() {
        let name = vcpu_thread_name(0);
        assert!(name.starts_with(VCPU_THREAD_NAME_PREFIX));
        assert!(name.ends_with(VCPU_THREAD_NAME_SUFFIX));
    }

    #[test]
    fn a_spawned_carrier_runs_its_body_under_its_vcpu_name() {
        let (sender, receiver) = std::sync::mpsc::channel();
        let carrier = spawn_vcpu(0, move || {
            sender
                .send(current_thread_name())
                .expect("the test reads the name its body sends");
        })
        .expect("a carrier thread is creatable");
        carrier.join().expect("the carrier thread returns");
        assert_eq!(
            receiver.recv().expect("the body reports its name"),
            Ok(vcpu_thread_name(0))
        );
    }

    #[test]
    fn dropping_a_carrier_waits_for_its_body() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        let finished = Arc::new(AtomicBool::new(false));
        let body_flag = Arc::clone(&finished);
        let carrier = spawn_vcpu(0, move || {
            std::thread::sleep(std::time::Duration::from_millis(50));
            body_flag.store(true, Ordering::SeqCst);
        })
        .expect("a carrier thread is creatable");
        drop(carrier);
        assert!(
            finished.load(Ordering::SeqCst),
            "dropping the carrier returned before its body finished"
        );
    }

    #[test]
    fn a_qos_class_is_only_reported_on_an_apple_host() {
        let class = current_thread_qos_class();
        if cfg!(target_vendor = "apple") {
            class.expect("an Apple host reports its class");
        } else {
            assert!(matches!(
                class,
                Err(Error::Unsupported {
                    call: "pthread_get_qos_class_np"
                })
            ));
        }
    }
}
