// SPDX-License-Identifier: GPL-2.0-or-later
//! The `check-hvf` test `vmm-run-loop`: the machine loads an image, starts one
//! carrier per vCPU and runs the exit loop until the guest calls
//! `PSCI_SYSTEM_OFF` and the run reports [`RunEnd::PowerOff`].
//!
//! `vmm_run_loop` is the name `run_vmm_test.py` dispatches. On a host whose
//! `hv_vm_create` answers `HV_UNSUPPORTED` or `HV_DENIED` it prints that code
//! and leaves the process before the harness reports, which is the skip path
//! the runner accepts.
//!
//! The image is a hand-built `ET_DYN` aarch64 ELF whose first instruction is
//! the `HVC` a guest uses to ask PSCI to power off. The whole executable
//! surface the run needs is the two words at its entry point, so no toolchain
//! is invoked and the test runs wherever the crate's tests run.

use std::process;

use hvf_sys::HvError;
use vmm::Error;
use vmm::machine::{Machine, MachineConfig, RunEnd};

/// `hvc #0`, which the guest uses to call PSCI.
const HVC_0: u32 = 0xd400_0002;
/// `PSCI_SYSTEM_OFF` in the SMC32 numbering. `psci.rs` implements
/// `SYSTEM_OFF` only in the SMC32 space; the SMC64 space carries `CPU_ON` and
/// `CPU_OFF` alone, so the fixture must call the 32-bit number.
const PSCI_SYSTEM_OFF: u64 = 0x8400_0008;

/// Where the fixture links, high the way the kernel links.
const LINK_BASE: u64 = 0xffff_8000_0800_0000;
/// The text's offset inside the file, past both headers.
const TEXT_OFFSET: u64 = 0x1_0000;
/// The text's size: the `MOVZ`/`MOVK` pair that arms `X0`, then the `HVC`.
const TEXT_SIZE: u64 = 0x20;

const ELF64_HEADER_SIZE: usize = 64;
const ELF64_PROGRAM_HEADER_SIZE: usize = 56;

/// The skip path: the host cannot create a VM, so the body reports why and
/// leaves before the harness prints a verdict.
fn leave_if_the_host_has_no_hypervisor(error: &HvError) -> ! {
    match error {
        HvError::Unsupported { call } => {
            println!("vmm-run-loop: {call} answered HV_UNSUPPORTED (0xfae9_400f)");
            process::exit(0);
        }
        HvError::Denied { call, code } => {
            println!("vmm-run-loop: {call} answered HV_DENIED ({code:#x})");
            process::exit(0);
        }
        HvError::Failed { call, code } => {
            panic!("{call} failed with {code:#x}, which is not a host limitation")
        }
        HvError::NoHandle { call } => {
            panic!("{call} succeeded but answered with no handle, which is not a host limitation")
        }
    }
}

/// The fixture: an `ET_DYN` aarch64 ELF whose entry point asks PSCI to power
/// the machine off.
fn fixture_elf() -> Vec<u8> {
    let mut file = vec![0u8; (TEXT_OFFSET + TEXT_SIZE) as usize];

    file[..4].copy_from_slice(b"\x7fELF");
    file[4] = 2; // ELFCLASS64
    file[5] = 1; // ELFDATA2LSB
    file[6] = 1; // EV_CURRENT
    put_u16(&mut file, 0x10, 3); // ET_DYN
    put_u16(&mut file, 0x12, 183); // EM_AARCH64
    put_u32(&mut file, 0x14, 1);
    put_u64(&mut file, 0x18, LINK_BASE);
    put_u64(&mut file, 0x20, ELF64_HEADER_SIZE as u64);
    put_u16(&mut file, 0x34, ELF64_HEADER_SIZE as u16);
    put_u16(&mut file, 0x36, ELF64_PROGRAM_HEADER_SIZE as u16);
    put_u16(&mut file, 0x38, 1);

    put_u32(&mut file, ELF64_HEADER_SIZE, 1); // PT_LOAD
    put_u64(&mut file, ELF64_HEADER_SIZE + 0x08, TEXT_OFFSET);
    put_u64(&mut file, ELF64_HEADER_SIZE + 0x10, LINK_BASE);
    put_u64(&mut file, ELF64_HEADER_SIZE + 0x18, LINK_BASE);
    put_u64(&mut file, ELF64_HEADER_SIZE + 0x20, TEXT_SIZE);
    put_u64(&mut file, ELF64_HEADER_SIZE + 0x28, TEXT_SIZE);

    let text = TEXT_OFFSET as usize;
    // X0 holds the function id the `HVC` carries: two moves build the 64-bit
    // value out of its two low 16-bit halves.
    let low = (PSCI_SYSTEM_OFF & 0xffff) as u32;
    let high = ((PSCI_SYSTEM_OFF >> 16) & 0xffff) as u32;
    put_u32(&mut file, text, movz_x(0, low));
    put_u32(&mut file, text + 4, movk_x(0, high, 16));
    put_u32(&mut file, text + 8, HVC_0);
    file
}

/// `MOVZ Xd, #imm16`: the 64-bit move that zeroes the other bits.
fn movz_x(register: u32, immediate: u32) -> u32 {
    (1 << 31) | (0b10 << 29) | (0b10_0101 << 23) | (immediate << 5) | register
}

/// `MOVK Xd, #imm16, LSL #shift`: the 64-bit move that keeps the other bits.
fn movk_x(register: u32, immediate: u32, shift: u32) -> u32 {
    (1 << 31)
        | (0b11 << 29)
        | (0b10_0101 << 23)
        | ((shift / 16) << 21)
        | (immediate << 5)
        | register
}

fn put_u16(bytes: &mut [u8], offset: usize, value: u16) {
    bytes[offset..offset + 2].copy_from_slice(&value.to_le_bytes());
}

fn put_u32(bytes: &mut [u8], offset: usize, value: u32) {
    bytes[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
}

fn put_u64(bytes: &mut [u8], offset: usize, value: u64) {
    bytes[offset..offset + 8].copy_from_slice(&value.to_le_bytes());
}

/// The `check-hvf` check: the machine loads the image and runs it until it
/// powers off.
#[test]
fn vmm_run_loop() {
    let directory = tempfile::tempdir().expect("a scratch directory");
    let kernel_path = directory.path().join("fixture.elf");
    std::fs::write(&kernel_path, fixture_elf()).expect("the fixture is written");

    let mut machine = match Machine::create(MachineConfig {
        guest_ram_bytes: 16 << 20,
        vcpu_count: 1,
        kernel_path,
        stop_timeout: std::time::Duration::from_secs(30),
        ..MachineConfig::default()
    }) {
        Ok(machine) => machine,
        Err(Error::Hypervisor(error)) => leave_if_the_host_has_no_hypervisor(&error),
        Err(other) => panic!("the machine could not be built: {other}"),
    };
    assert_eq!(machine.vcpu_count(), 1);

    match machine.run() {
        Ok(RunEnd::PowerOff) => {}
        Ok(other) => panic!("the run ended with {other:?}, not a power off"),
        Err(error) => panic!("the run failed: {error}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The words `llvm-mc -triple=aarch64` assembles from the fixture's
    /// instructions, so the encoding cannot drift back to the 32-bit form.
    #[test]
    fn the_fixture_arms_x0_with_the_smc32_system_off_number() {
        assert_eq!(PSCI_SYSTEM_OFF, 0x8400_0008);
        assert_eq!(movz_x(0, (PSCI_SYSTEM_OFF & 0xffff) as u32), 0xd280_0100);
        assert_eq!(
            movk_x(0, ((PSCI_SYSTEM_OFF >> 16) & 0xffff) as u32, 16),
            0xf2b0_8000
        );
        assert_eq!(HVC_0, 0xd400_0002);
    }

    #[test]
    fn the_fixture_writes_those_three_words_at_its_entry_point() {
        let file = fixture_elf();
        let text = TEXT_OFFSET as usize;
        let word = |offset: usize| {
            u32::from_le_bytes([
                file[text + offset],
                file[text + offset + 1],
                file[text + offset + 2],
                file[text + offset + 3],
            ])
        };
        assert_eq!(word(0), 0xd280_0100);
        assert_eq!(word(4), 0xf2b0_8000);
        assert_eq!(word(8), 0xd400_0002);
    }
}
