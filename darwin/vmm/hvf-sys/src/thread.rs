// SPDX-License-Identifier: GPL-2.0-or-later
//! The thread attributes a vCPU carrier runs under.
//!
//! A vCPU runs on its own OS thread, and the scheduler treats that thread by
//! two values: its name, which the runtime keys on, and its QoS class, which
//! is the one scheduling input the mode uses.

use std::fmt;

use crate::hv::Error;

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

/// The attributes a created thread starts with.
///
/// The values are what the mode sets; the call that applies them to a created
/// thread is the one the mode makes, so a helper that builds the attributes
/// can be checked without creating a thread.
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

    /// Applies these attributes to a thread this call creates.
    pub fn apply(&self) -> Result<(), Error> {
        Err(Error::Unsupported {
            call: "pthread_attr_set_qos_class_np",
        })
    }
}

/// The name the calling thread was created with.
pub fn current_thread_name() -> Result<String, Error> {
    Err(Error::Unsupported {
        call: "pthread_getname_np",
    })
}

/// The QoS class the calling thread runs under.
pub fn current_thread_qos_class() -> Result<QosClass, Error> {
    Err(Error::Unsupported {
        call: "pthread_get_qos_class_np",
    })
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
}
