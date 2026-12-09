// SPDX-License-Identifier: GPL-2.0-or-later
//! The thread attributes a vCPU carrier runs under.
//!
//! A vCPU runs on its own OS thread, and the scheduler treats that thread by
//! two values: its name, which the runtime keys on, and its QoS class, which
//! is the one scheduling input the mode uses. Both are set on the thread
//! attribute the thread is created with, so they hold from the thread's first
//! instruction.

use std::fmt;

use crate::hv::Error;

#[cfg(target_os = "macos")]
use std::ffi::{CStr, CString, c_char, c_int, c_uint, c_void};
#[cfg(target_os = "macos")]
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

    /// The class a QoS API value names, or `None` for a value it does not
    /// define.
    #[cfg(target_os = "macos")]
    fn from_value(value: c_uint) -> Option<Self> {
        match value {
            0x21 => Some(QosClass::UserInteractive),
            0x19 => Some(QosClass::UserInitiated),
            0x15 => Some(QosClass::Default),
            0x11 => Some(QosClass::Utility),
            0x09 => Some(QosClass::Background),
            _ => None,
        }
    }
}

impl fmt::Display for QosClass {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// The name a vCPU's carrier thread is created with.
pub fn vcpu_thread_name(index: u32) -> String {
    format!("{VCPU_THREAD_NAME_PREFIX}{index}{VCPU_THREAD_NAME_SUFFIX}")
}

#[cfg(target_os = "macos")]
mod darwin {
    use std::ffi::{CString, c_char, c_int, c_uint, c_void};
    use std::ptr;

    use super::QosClass;

    /// `QOS_CLASS_USER_INTERACTIVE`, the class every vCPU carrier starts in.
    pub const QOS_CLASS_USER_INTERACTIVE: c_uint = 0x21;

    /// The attribute layout of `pthread_attr_t` on a 64-bit Darwin host.
    ///
    /// `libc` defines the type only inside a module tree it keeps private, so
    /// the layout is repeated here: a signature word followed by
    /// `__PTHREAD_ATTR_SIZE__` bytes of opaque storage.
    #[repr(C)]
    pub struct PthreadAttr {
        signature: libc::c_long,
        opaque: [c_char; 56],
    }

    unsafe extern "C" {
        pub fn pthread_attr_init(attr: *mut PthreadAttr) -> c_int;
        pub fn pthread_attr_destroy(attr: *mut PthreadAttr) -> c_int;
        pub fn pthread_create(
            thread: *mut libc::pthread_t,
            attr: *const PthreadAttr,
            start: extern "C" fn(*mut c_void) -> *mut c_void,
            argument: *mut c_void,
        ) -> c_int;
        /// Sets the class the thread is created with.
        pub fn pthread_attr_set_qos_class_np(
            attr: *mut PthreadAttr,
            class: c_uint,
            priority: c_int,
        ) -> c_int;
        /// Sets the calling thread's class.
        pub fn pthread_set_qos_class_self_np(class: c_uint, priority: c_int) -> c_int;
        /// Reads a thread's class.
        pub fn pthread_get_qos_class_np(
            thread: libc::pthread_t,
            class: *mut c_uint,
            priority: *mut c_int,
        ) -> c_int;
    }

    impl QosClass {
        pub fn value(self) -> c_uint {
            match self {
                QosClass::UserInteractive => 0x21,
                QosClass::UserInitiated => 0x19,
                QosClass::Default => 0x15,
                QosClass::Utility => 0x11,
                QosClass::Background => 0x09,
            }
        }
    }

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
    /// A thread's class is fixed when it is created, so the call that changes
    /// a live thread's class is the one used here. A caller that wants the
    /// class to hold from the first instruction uses [`spawn_vcpu`], which
    /// sets it on the thread attribute instead.
    pub fn apply(&self) -> Result<(), Error> {
        #[cfg(target_os = "macos")]
        {
            let name = CString::new(self.name.as_str()).map_err(|_| Error::Failed {
                call: "pthread_setname_np",
                code: 0,
            })?;
            // SAFETY: the class is one the API defines and the call takes it
            // by value.
            let class_result =
                unsafe { darwin::pthread_set_qos_class_self_np(self.qos_class.value(), 0) };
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
        #[cfg(not(target_os = "macos"))]
        {
            Err(Error::Unsupported {
                call: "pthread_setname_np",
            })
        }
    }
}

/// A thread that runs a vCPU.
///
/// It joins the thread it names, so a machine drops every carrier before it
/// drops the VM those carriers run in.
pub struct CarrierThread {
    #[cfg(target_os = "macos")]
    thread: libc::pthread_t,
    #[cfg(not(target_os = "macos"))]
    thread: std::thread::JoinHandle<()>,
}

impl CarrierThread {
    /// Waits for the thread to return.
    ///
    /// The body runs once, so a second caller cannot exist: the value is
    /// consumed.
    pub fn join(self) -> Result<(), Error> {
        #[cfg(target_os = "macos")]
        {
            // SAFETY: the handle names a thread this value created and has not
            // joined, and the value owns it.
            let result = unsafe { libc::pthread_join(self.thread, ptr::null_mut()) };
            if result != 0 {
                return Err(Error::Failed {
                    call: "pthread_join",
                    code: result as u64,
                });
            }
            Ok(())
        }
        #[cfg(not(target_os = "macos"))]
        {
            self.thread.join().map_err(|_| Error::Failed {
                call: "pthread_join",
                code: 0,
            })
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
    #[cfg(target_os = "macos")]
    {
        let name = CString::new(vcpu_thread_name(index)).map_err(|_| Error::Failed {
            call: "pthread_attr_set_qos_class_np",
            code: 0,
        })?;
        // SAFETY: storage for a C structure the next call initialises, and the
        // `assume_init` below relies on that call having succeeded.
        let mut attribute = std::mem::MaybeUninit::<darwin::PthreadAttr>::uninit();
        let initialised = unsafe { darwin::pthread_attr_init(attribute.as_mut_ptr()) };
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
            darwin::pthread_attr_set_qos_class_np(
                &mut attribute,
                darwin::QOS_CLASS_USER_INTERACTIVE,
                0,
            )
        };
        if class_result != 0 {
            // SAFETY: the attribute was initialised above and is not used
            // again.
            unsafe { darwin::pthread_attr_destroy(&mut attribute) };
            return Err(Error::Failed {
                call: "pthread_attr_set_qos_class_np",
                code: class_result as u64,
            });
        }
        let carrier = Box::into_raw(Box::new(darwin::Carrier {
            name,
            body: Box::new(body),
        }));
        let mut thread: libc::pthread_t = 0;
        // SAFETY: the attribute is initialised, the trampoline has the
        // signature the call expects, and the pointer came from
        // `Box::into_raw` for a value the trampoline takes back.
        let result = unsafe {
            darwin::pthread_create(
                &mut thread,
                &attribute,
                darwin::trampoline,
                carrier as *mut c_void,
            )
        };
        // SAFETY: the attribute was initialised above and is not used again.
        unsafe { darwin::pthread_attr_destroy(&mut attribute) };
        if result != 0 {
            // SAFETY: the call started no thread, so no trampoline took the
            // pointer and this is the only owner left.
            drop(unsafe { Box::from_raw(carrier) });
            return Err(Error::Failed {
                call: "pthread_create",
                code: result as u64,
            });
        }
        Ok(CarrierThread { thread })
    }
    #[cfg(not(target_os = "macos"))]
    {
        let thread = std::thread::Builder::new()
            .name(vcpu_thread_name(index))
            .spawn(body)
            .map_err(|error| Error::Failed {
                call: "pthread_create",
                code: error.raw_os_error().unwrap_or(0) as u64,
            })?;
        Ok(CarrierThread { thread })
    }
}

/// The name the calling thread was created with.
pub fn current_thread_name() -> Result<String, Error> {
    #[cfg(target_os = "macos")]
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
    #[cfg(not(target_os = "macos"))]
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
    #[cfg(target_os = "macos")]
    {
        let mut class: c_uint = 0;
        let mut priority: c_int = 0;
        // SAFETY: both pointers are to locals this call owns.
        let result = unsafe {
            darwin::pthread_get_qos_class_np(libc::pthread_self(), &mut class, &mut priority)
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
    #[cfg(not(target_os = "macos"))]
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
    fn a_qos_class_is_only_reported_on_a_darwin_host() {
        let class = current_thread_qos_class();
        if cfg!(target_os = "macos") {
            class.expect("a Darwin host reports its class");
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
