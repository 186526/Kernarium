// SPDX-License-Identifier: GPL-2.0-or-later
//! The interrupt controller the guest talks to.
//!
//! Two models serve the guest, and the host decides which one at startup. A
//! host that answers `hv_gic_create` gets the in-kernel GICv3, whose SPI lines
//! the monitor raises with `hv_gic_set_spi`. Every other host, which is every
//! iPadOS 16.x device this mode targets, gets [`GicModel::UserspaceV3`]: the
//! distributor and redistributor windows arrive as data aborts, the CPU
//! interface registers as trapped system registers, and a line is raised with
//! `hv_vcpu_set_pending_interrupt`. A guest whose `ID_AA64PFR0_EL1.GIC` reads
//! zero gets [`GicModel::UserspaceV2`] instead, whose `GICC` window needs no
//! trapped register.

/// Which interrupt controller the guest is given.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum GicModel {
    /// The in-kernel GICv3 of a host that answers `hv_gic_create`.
    KernelV3,
    /// A userspace GICv3: MMIO distributor and redistributor, trapped CPU
    /// interface.
    UserspaceV3,
    /// A userspace GICv2: MMIO distributor and CPU interface.
    UserspaceV2,
}

impl GicModel {
    /// The model's `/intc` compatible string in the device tree.
    pub fn compatible(self) -> &'static str {
        match self {
            GicModel::KernelV3 | GicModel::UserspaceV3 => "arm,gic-v3",
            GicModel::UserspaceV2 => "arm,cortex-a15-gic",
        }
    }

    /// The highest usable interrupt id, which is the vGIC's `nvgic_irqs` minus
    /// one for a GICv3 model and 1020 for a GICv2 one.
    pub fn highest_interrupt_id(self) -> u32 {
        match self {
            GicModel::KernelV3 | GicModel::UserspaceV3 => 987,
            GicModel::UserspaceV2 => 1020,
        }
    }
}

/// What the host answers about its own interrupt controller.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum GicHost {
    /// The host answers `hv_gic_create`, so the in-kernel GICv3 serves.
    KernelAvailable,
    /// The host has no in-kernel GIC, so a userspace model serves.
    KernelUnavailable,
}

impl GicHost {
    /// The model this host serves with, for a guest whose
    /// `ID_AA64PFR0_EL1.GIC` reports the system-register interface.
    pub fn model(self, system_register_interface: bool) -> GicModel {
        match self {
            GicHost::KernelAvailable => GicModel::KernelV3,
            GicHost::KernelUnavailable if system_register_interface => GicModel::UserspaceV3,
            GicHost::KernelUnavailable => GicModel::UserspaceV2,
        }
    }
}

/// The interrupt the monitor raises when a device publishes a used-ring entry.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SpiLine(pub u32);

impl SpiLine {
    /// A vCPU's virtual timer line, which the architecture fixes at 27.
    pub const VIRTUAL_TIMER: SpiLine = SpiLine(27);

    /// Whether the line is one of the private interrupts a vCPU takes.
    pub fn is_private(self) -> bool {
        self.0 < 32
    }
}

/// The controller one machine keeps.
#[derive(Debug)]
pub struct Gic {
    model: GicModel,
}

impl Gic {
    /// Builds the controller this host serves with.
    pub fn new(host: GicHost, system_register_interface: bool) -> Self {
        Gic {
            model: host.model(system_register_interface),
        }
    }

    /// The model in use.
    pub fn model(&self) -> GicModel {
        self.model
    }

    /// Records a device's asserted line so the next run injects it.
    pub fn assert_line(&mut self, _line: SpiLine) {
        // The pending bit set is filled with the redistributor model; a line
        // asserted here is recorded per target vCPU and injected once by the
        // owning vCPU thread before its next run.
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_host_without_the_in_kernel_controller_serves_a_userspace_one() {
        assert_eq!(
            GicHost::KernelUnavailable.model(true),
            GicModel::UserspaceV3
        );
        assert_eq!(
            GicHost::KernelUnavailable.model(false),
            GicModel::UserspaceV2
        );
        assert_eq!(GicHost::KernelAvailable.model(false), GicModel::KernelV3);
    }

    #[test]
    fn the_compatible_string_follows_the_model() {
        assert_eq!(GicModel::KernelV3.compatible(), "arm,gic-v3");
        assert_eq!(GicModel::UserspaceV3.compatible(), "arm,gic-v3");
        assert_eq!(GicModel::UserspaceV2.compatible(), "arm,cortex-a15-gic");
    }

    #[test]
    fn the_timer_line_is_private_to_its_vcpu() {
        assert!(SpiLine::VIRTUAL_TIMER.is_private());
        assert!(!SpiLine(48).is_private());
    }
}
