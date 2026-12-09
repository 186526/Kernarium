// SPDX-License-Identifier: GPL-2.0-or-later
//! The loader placement and generated-tree checks of `vmm-boot-protocol`,
//! which need no VM and therefore run on every host, including one whose
//! hypervisor cannot create one.

mod boot_support;

#[test]
fn the_loader_places_the_image_and_the_tree() {
    let layout = boot_support::check_placement();
    eprintln!(
        "vmm-boot-protocol: image at {:#x}, tree at {:#x}, entry {:#x}",
        layout.base, layout.fdt_address, layout.entry
    );
}
