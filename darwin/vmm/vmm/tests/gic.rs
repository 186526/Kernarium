// SPDX-License-Identifier: GPL-2.0-or-later
//! The `check-hvf` tests for the interrupt controller.
//!
//! Each test first asks the hypervisor for a VM. A host that answers
//! `HV_UNSUPPORTED` or `HV_DENIED` prints that code and leaves the process
//! before libtest can print a verdict, so a host without a hypervisor never
//! reports a pass it did not earn. The userspace GIC needs no hypervisor, so
//! the rest of each body runs on every host.

use std::collections::BTreeMap;

use hvf_sys::HvError;
use vmm::fdt::{self, Description, DeviceTable, MmioWindow, Node};
use vmm::gic::{
    CPU_INTERFACE_BASE, DISTRIBUTOR_BASE, FIRST_SPI, Gic, GicHost, GicModel, IccRegister,
    REDISTRIBUTOR_BASE, REDISTRIBUTOR_STRIDE, SpiLine,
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

/// The properties of one node of a written tree, in the order they appear.
type NodeProperties = Vec<(String, Vec<u8>)>;

/// A written tree's nodes keyed by their full path.
///
/// The same decoding `tests/boot_support` performs, kept local to this target
/// because that module's `ParsedTree` is private to the targets that declare
/// it. The structure here is what makes the test read the bytes the guest
/// kernel reads: a property the writer never wrote is simply absent, and a
/// cell read from the wrong node fails rather than agreeing with itself.
struct ParsedTree {
    nodes: BTreeMap<String, NodeProperties>,
}

impl ParsedTree {
    fn parse(blob: &[u8]) -> Self {
        assert_eq!(be_u32(blob, 0), 0xd00d_feed, "the blob's magic");
        let struct_offset = be_u32(blob, 8) as usize;
        let strings_offset = be_u32(blob, 12) as usize;
        let strings_size = be_u32(blob, 32) as usize;
        let struct_size = be_u32(blob, 36) as usize;
        let strings = &blob[strings_offset..strings_offset + strings_size];
        let block = &blob[struct_offset..struct_offset + struct_size];

        let mut nodes: BTreeMap<String, NodeProperties> = BTreeMap::new();
        let mut path: Vec<String> = Vec::new();
        let mut current = String::new();
        let mut cursor = 0usize;
        loop {
            let token = be_u32(block, cursor);
            cursor += 4;
            match token {
                0x1 => {
                    let end = block[cursor..]
                        .iter()
                        .position(|byte| *byte == 0)
                        .expect("a node name ends in a NUL");
                    let name = String::from_utf8(block[cursor..cursor + end].to_vec())
                        .expect("a node name is UTF-8");
                    // The name and its NUL are padded to a four-byte boundary.
                    cursor += (end + 1).div_ceil(4) * 4;
                    if !name.is_empty() {
                        path.push(name);
                    }
                    current = node_path(&path);
                    nodes.insert(current.clone(), Vec::new());
                }
                0x2 => {
                    if path.is_empty() {
                        break;
                    }
                    path.pop();
                    current = node_path(&path);
                }
                0x3 => {
                    let length = be_u32(block, cursor) as usize;
                    let name_offset = be_u32(block, cursor + 4) as usize;
                    cursor += 8;
                    let name_end = strings[name_offset..]
                        .iter()
                        .position(|byte| *byte == 0)
                        .expect("a property name ends in a NUL");
                    let name =
                        String::from_utf8(strings[name_offset..name_offset + name_end].to_vec())
                            .expect("a property name is UTF-8");
                    let value = block[cursor..cursor + length].to_vec();
                    cursor += length.div_ceil(4) * 4;
                    nodes
                        .get_mut(&current)
                        .expect("a property belongs to a node")
                        .push((name, value));
                }
                0x9 => break,
                other => panic!("unexpected token {other:#x} in the structure block"),
            }
        }
        ParsedTree { nodes }
    }

    fn prop(&self, path: &str, name: &str) -> &[u8] {
        self.nodes
            .get(path)
            .unwrap_or_else(|| panic!("the tree carries no {path}"))
            .iter()
            .find(|(property, _)| property == name)
            .map(|(_, value)| value.as_slice())
            .unwrap_or_else(|| panic!("{path} carries no {name}"))
    }

    fn cells(&self, path: &str, name: &str) -> Vec<u32> {
        let value = self.prop(path, name);
        assert_eq!(value.len() % 4, 0, "{path}'s {name} is whole cells");
        value
            .chunks_exact(4)
            .map(|cell| u32::from_be_bytes([cell[0], cell[1], cell[2], cell[3]]))
            .collect()
    }

    fn double_cells(&self, path: &str, name: &str) -> Vec<u64> {
        let value = self.prop(path, name);
        assert_eq!(value.len() % 8, 0, "{path}'s {name} is whole double cells");
        value
            .chunks_exact(8)
            .map(|cell| {
                u64::from_be_bytes([
                    cell[0], cell[1], cell[2], cell[3], cell[4], cell[5], cell[6], cell[7],
                ])
            })
            .collect()
    }
}

fn node_path(stack: &[String]) -> String {
    if stack.is_empty() {
        String::from("/")
    } else {
        format!("/{}", stack.join("/"))
    }
}

fn be_u32(bytes: &[u8], offset: usize) -> u32 {
    u32::from_be_bytes([
        bytes[offset],
        bytes[offset + 1],
        bytes[offset + 2],
        bytes[offset + 3],
    ])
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

/// `vmm-fdt-matches-gic`: the tree a guest boots against states each device's
/// interrupt as the SPI number one below the INTID the model injects, and its
/// `/intc` window is the one the model serves.
///
/// The tree and the model need no hypervisor, so they are checked first and on
/// every host; the VM is asked for last, and a host without one leaves before
/// the harness reports.
#[test]
fn vmm_fdt_matches_gic() {
    let description = Description {
        ram_size: 2 << 30,
        vcpu_count: 2,
        gic_model: GicModel::UserspaceV3,
        boot_arguments: "console=hvc0".to_owned(),
        initrd: None,
        devices: DeviceTable::new(vec![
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
        ])
        .expect("two distinct devices"),
    };

    let tree = ParsedTree::parse(&fdt::write(&description).expect("a writable tree"));

    // The `/intc` window the guest reads is the distributor the model serves,
    // with one redistributor frame pair per vCPU the machine was built for.
    let regions = tree.double_cells("/intc", "reg");
    assert_eq!(regions[0], DISTRIBUTOR_BASE);
    assert_eq!(regions[2], REDISTRIBUTOR_BASE);
    assert_eq!(
        regions[3],
        REDISTRIBUTOR_STRIDE * u64::from(description.vcpu_count)
    );

    // Each device node's interrupt cell is the binding's SPI number, one
    // `FIRST_SPI` below the INTID the model raises and the guest acknowledges.
    let mut gic = userspace_v3(description.vcpu_count);
    for node in description.devices.nodes() {
        let path = format!("/virtio_mmio@{:x}", node.window.base);
        let cells = tree.cells(&path, "interrupts");
        assert_eq!(cells.len(), 3, "{path}'s one interrupt specifier");
        assert_eq!(cells[0], 0, "{path}'s interrupt is an SPI");
        assert_eq!(cells[2], 4, "{path}'s interrupt is level high");
        let intid = cells[1] + FIRST_SPI;
        assert_eq!(
            Some(intid),
            description.devices.interrupt(&node.name),
            "{path} states the line the table raises"
        );
        enable_spi(&mut gic, intid);
        gic.assert_line(SpiLine(intid));
        assert_eq!(acknowledge(&mut gic, 0), u64::from(intid));
        // The guest completes before it takes the next line. Two lines at one
        // priority would otherwise leave the first running and the second
        // waiting, which is the interface's rule, not a missing route.
        gic.write_system_register(0, IccRegister::Eoir1El1, u64::from(intid))
            .expect("an EOIR1 write");
    }

    // The GICv2 tree names a CPU interface window the model serves too.
    let v2 = Description {
        gic_model: GicModel::UserspaceV2,
        ..description
    };
    let v2_tree = ParsedTree::parse(&fdt::write(&v2).expect("a writable v2 tree"));
    assert_eq!(v2_tree.double_cells("/intc", "reg")[2], CPU_INTERFACE_BASE);

    skip_without_hypervisor();
}
