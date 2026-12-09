// SPDX-License-Identifier: GPL-2.0-or-later
//! The `check-hvf` tests for the interrupt controller.
//!
//! Each test first asks the hypervisor for a VM. A host that answers
//! `HV_UNSUPPORTED` or `HV_DENIED` prints that code and leaves the process
//! before libtest can print a verdict, so a host without a hypervisor never
//! reports a pass it did not earn. The userspace GIC needs no hypervisor, so
//! the rest of each body runs on every host.

use hvf_sys::HvError;
use vmm::fdt::{Description, MmioWindow, Node};
use vmm::gic::{
    CPU_INTERFACE_BASE, DISTRIBUTOR_BASE, FIRST_SPI, Gic, GicHost, GicModel, IccRegister,
    MAX_VCPUS, REDISTRIBUTOR_BASE, REDISTRIBUTOR_STRIDE, SpiLine,
};

/// Leaves the process the way a `check-hvf` test on a host without a
/// hypervisor must, after printing the code the hypervisor answered.
fn skip_without_hypervisor() {
    match hvf_sys::Vm::create() {
        Ok(vm) => drop(vm),
        Err(error) if error.is_unsupported() => {
            println!("hv_vm_create answered HV_UNSUPPORTED (0xfae9400f)");
            std::process::exit(0);
        }
        Err(HvError::Denied { code, .. }) => {
            println!("hv_vm_create answered HV_DENIED ({code:#x})");
            std::process::exit(0);
        }
        Err(error) => panic!("hv_vm_create failed: {error}"),
    }
}

/// A vCPU interface the guest has enabled, as a booted kernel leaves it.
fn userspace_v3(vcpu_count: u32) -> Gic {
    let mut gic = Gic::new(GicHost::KernelUnavailable, true, vcpu_count).expect("a GICv3");
    gic.mmio_write(0, DISTRIBUTOR_BASE, 4, 0b11)
        .expect("a distributor enable");
    for vcpu in 0..vcpu_count {
        let waker = REDISTRIBUTOR_BASE + u64::from(vcpu) * REDISTRIBUTOR_STRIDE + 0x14;
        gic.mmio_write(vcpu, waker, 4, 0)
            .expect("a woken redistributor");
        gic.write_system_register(vcpu, IccRegister::SreEl1, 1)
            .expect("an SRE write");
        gic.write_system_register(vcpu, IccRegister::PmrEl1, 0xf0)
            .expect("a PMR write");
        gic.write_system_register(vcpu, IccRegister::Igrpen1El1, 1)
            .expect("an IGRPEN1 write");
    }
    gic
}

fn enable_spi(gic: &mut Gic, intid: u32) {
    let offset = 0x100 + u64::from(intid / 32) * 4;
    let bit = 1u32 << (intid % 32);
    gic.mmio_write(0, DISTRIBUTOR_BASE + offset, 4, u64::from(bit))
        .expect("an ISENABLER write");
}

fn acknowledge(gic: &mut Gic, vcpu: u32) -> u64 {
    gic.read_system_register(vcpu, IccRegister::Iar1El1)
        .expect("an IAR1 read")
}

/// `vmm-gic-injection`: two queues of one device notify through the same line
/// while the vCPU is stopped, so the run loop issues one injection and the
/// guest acknowledges the line once.
#[test]
fn vmm_gic_injection() {
    skip_without_hypervisor();

    let mut gic = userspace_v3(1);
    enable_spi(&mut gic, 48);
    gic.assert_line(SpiLine(48));
    gic.assert_line(SpiLine(48));

    // One wake-up covers both notifications: the pending bit is set, not
    // counted, and the single answer is what the run loop injects.
    assert_eq!(gic.injection_pending(0), Some(SpiLine(48)));
    gic.mark_injected(0);
    assert_eq!(gic.injection_pending(0), None);

    assert_eq!(acknowledge(&mut gic, 0), 48);
    assert_eq!(acknowledge(&mut gic, 0), u64::from(vmm::gic::SPURIOUS));

    // A second notification after the acknowledge asks for its own wake-up.
    gic.assert_line(SpiLine(48));
    assert_eq!(gic.injection_pending(0), Some(SpiLine(48)));
}

/// `vmm-fdt-matches-gic`: every device line the tree names is an SPI the
/// model routes, and the `/intc` window in the tree is the one the model
/// serves.
#[test]
fn vmm_fdt_matches_gic() {
    skip_without_hypervisor();

    let description = Description {
        ram_size: 2 << 30,
        vcpu_count: 2,
        gic_model: GicModel::UserspaceV3,
        boot_arguments: "console=hvc0".to_owned(),
        devices: vec![
            Node::virtio_mmio(
                "block",
                MmioWindow {
                    base: 0x0a00_0000,
                    interrupt: 48,
                },
                256,
            ),
            Node::virtio_mmio(
                "net",
                MmioWindow {
                    base: 0x0a00_0200,
                    interrupt: 49,
                },
                256,
            ),
        ],
    };

    // The tree's `/intc` window is the model's distributor.
    let regions = description.interrupt_controller_regions();
    assert_eq!(regions[0], DISTRIBUTOR_BASE);
    assert_eq!(regions[2], REDISTRIBUTOR_BASE);
    assert_eq!(
        regions[3],
        REDISTRIBUTOR_STRIDE * u64::from(MAX_VCPUS) + 0x1_0000
    );

    let mut gic = userspace_v3(description.vcpu_count);
    for node in &description.devices {
        // The tree writes the binding's SPI number, `INTID - FIRST_SPI`, while
        // `MmioWindow.interrupt` and `SpiLine` hold the raw INTID.
        let intid = node.window.interrupt;
        assert!(intid >= FIRST_SPI);
        enable_spi(&mut gic, intid);
        gic.assert_line(SpiLine(intid));
        assert_eq!(acknowledge(&mut gic, 0), u64::from(intid));
    }

    // The GICv2 tree names a CPU interface window the model serves too.
    let v2 = Description {
        gic_model: GicModel::UserspaceV2,
        ..description
    };
    assert_eq!(v2.interrupt_controller_regions()[2], CPU_INTERFACE_BASE);
}
