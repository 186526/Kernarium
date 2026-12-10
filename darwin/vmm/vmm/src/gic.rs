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
//!
//! A userspace model is a register file. The distributor holds the global
//! configuration, and one redistributor holds each vCPU's pending and active
//! sets. The sets are one bitmap per vCPU covering every interrupt id, because
//! an SPI is routed when it is asserted: the line lands in the bitmap of the
//! vCPU `GICD_IROUTER` names, and `GICD_ISPENDR` reads the union across the
//! vCPUs. The pending word is the one cell a device thread writes, with a
//! fetch-or, and the owning vCPU's thread clears it when the guest
//! acknowledges the line, so the two never take a shared lock.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, PoisonError};

use crate::Error;
use crate::exit::{EC_SYSTEMREGISTERTRAP, SystemRegisterHost};

/// The distributor window's guest physical base, as `fdt.rs` places `/intc`.
pub const DISTRIBUTOR_BASE: u64 = 0x0800_0000;

/// The GICv3 redistributor window's guest physical base.
pub const REDISTRIBUTOR_BASE: u64 = 0x080a_0000;

/// One vCPU's redistributor: its `RD_base` page, then its `SGI_base` page.
pub const REDISTRIBUTOR_STRIDE: u64 = 0x0002_0000;

/// The GICv2 CPU interface window's guest physical base.
pub const CPU_INTERFACE_BASE: u64 = 0x0801_0000;

/// The largest vCPU count the redistributor window in the device tree backs.
pub const MAX_VCPUS: u32 = 7;

/// The first interrupt id the distributor routes; the ids below it are private
/// to one vCPU.
pub const FIRST_SPI: u32 = 32;

/// The id an acknowledge answers with when no line is deliverable.
pub const SPURIOUS: u32 = 1023;

/// The number of interrupt ids a bitmap spans: the whole 10-bit id space.
const INTERRUPT_COUNT: usize = 1024;
/// The number of implemented lines, one past the highest id both a GICv2 and
/// the tree's device table allow.
const IMPLEMENTED_COUNT: usize = 1021;
/// The number of 64-bit words one bitmap needs.
const WORD_COUNT: usize = INTERRUPT_COUNT / 64;
/// The number of private interrupt ids.
const PRIVATE_COUNT: usize = FIRST_SPI as usize;
/// The number of SGIs.
const SGI_COUNT: usize = 16;
/// The number of SPIs the distributor routes.
const SPI_COUNT: usize = IMPLEMENTED_COUNT - PRIVATE_COUNT;
/// The byte offset of the `SGI_base` page inside a redistributor stride.
const SGI_BASE_OFFSET: u64 = 0x0001_0000;
/// The byte offset of `GICD_IROUTER<n>`, which the architecture places at
/// `0x6000 + 8 * n`; the entries below the first SPI stay reserved.
const IROUTER_BASE: u64 = 0x6000;
/// The byte offset and width of a GICv2 `GICD_SGIR` write.
const SGIR_OFFSET: u64 = 0x0f00;
const SGIR_WIDTH: usize = 4;

/// `GICD_CTLR.ENABLE_G1`.
const CTLR_ENABLE_G1: u32 = 1 << 0;
/// `GICD_CTLR.ENABLE_G1A`.
const CTLR_ENABLE_G1A: u32 = 1 << 1;
/// `GICD_CTLR.DS`, which reads one because the model has one security state.
const CTLR_DS: u32 = 1 << 6;
/// `GICD_CTLR.RWP`, which reads zero because a write is already applied.
const CTLR_RWP: u32 = 1 << 31;
/// `ICC_SRE_EL1.SRE`.
const ICC_SRE_SRE: u32 = 1 << 0;
/// `GICC_CTLR.Enable`.
const GICC_CTLR_ENABLE: u32 = 1 << 0;
/// `GICC_CTLR.EOImodeNS`.
const GICC_CTLR_EOIMODE_NS: u32 = 1 << 9;
/// `GICD_IROUTER.IRM`, which names the lowest-numbered implemented vCPU.
const IROUTER_IRM: u64 = 1 << 63;
/// The affinity fields of an `MPIDR` and a `GICD_IROUTER` value.
const AFFINITY_MASK: u64 = 0x00ff_00ff_ffff;
/// `GICR_WAKER.ProcessorSleep`.
const WAKER_PROCESSOR_SLEEP: u32 = 1 << 1;
/// `GICR_WAKER.ChildrenAsleep`.
const WAKER_CHILDREN_ASLEEP: u32 = 1 << 2;
/// The architecture field of `GICD_PIDR2` and `GICR_PIDR2`: GICv3.
const PIDR2_GICV3: u32 = 0x30;
/// The priority a line resets to.
const DEFAULT_PRIORITY: u8 = 0xa0;
/// The `GICC_IDENT` value a GICv2 CPU interface reads.
const GICC_IDENT: u32 = 0x0102_043b;
/// The distributor window's size in the device tree, per model.
const DISTRIBUTOR_SIZE_V3: u64 = 0x0001_0000;
/// The GICv2 distributor window's size in the device tree.
const DISTRIBUTOR_SIZE_V2: u64 = 0x0000_1000;
/// The GICv2 CPU interface window's size in the device tree.
const CPU_INTERFACE_SIZE: u64 = 0x0000_2000;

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

/// A vCPU's affinity, as an `MPIDR` carries it.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Mpidr(pub u64);

impl Mpidr {
    /// The affinity the machine gives vCPU `index`: its Aff0 level.
    pub fn for_index(index: u32) -> Self {
        Mpidr(u64::from(index))
    }

    /// One affinity level, Aff0 through Aff3.
    pub fn level(self, level: u8) -> u64 {
        (self.0 >> (8 * u32::from(level))) & 0xff
    }

    /// The affinity fields packed the way a `GICD_IROUTER` entry holds them.
    pub fn affinity(self) -> u64 {
        self.0 & AFFINITY_MASK
    }
}

/// The `ICC_*` registers a guest's `MSR`/`MRS` reaches through the trap.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum IccRegister {
    /// `ICC_SRE_EL1`, which gates the rest of the interface.
    SreEl1,
    /// `ICC_CTLR_EL1`.
    CtlrEl1,
    /// `ICC_PMR_EL1`, the priority mask.
    PmrEl1,
    /// `ICC_BPR1_EL1`.
    Bpr1El1,
    /// `ICC_AP1R0_EL1`.
    Ap1r0El1,
    /// `ICC_IGRPEN1_EL1`.
    Igrpen1El1,
    /// `ICC_IAR1_EL1`, the acknowledge.
    Iar1El1,
    /// `ICC_EOIR1_EL1`, the completion.
    Eoir1El1,
    /// `ICC_DIR_EL1`, the deactivate.
    DirEl1,
    /// `ICC_RPR_EL1`, the running priority.
    RprEl1,
    /// `ICC_SGI1R_EL1`, the software-generated interrupt.
    Sgi1rEl1,
}

impl IccRegister {
    /// Every register the model traps.
    const ALL: [IccRegister; 11] = [
        IccRegister::SreEl1,
        IccRegister::CtlrEl1,
        IccRegister::PmrEl1,
        IccRegister::Bpr1El1,
        IccRegister::Ap1r0El1,
        IccRegister::Igrpen1El1,
        IccRegister::Iar1El1,
        IccRegister::Eoir1El1,
        IccRegister::DirEl1,
        IccRegister::RprEl1,
        IccRegister::Sgi1rEl1,
    ];

    /// The register's `op0`, `op1`, `CRn`, `CRm` and `op2` fields, as
    /// `arch/arm64/include/asm/sysreg.h` encodes them: `ICC_AP1R0_EL1` is
    /// `sys_reg(3, 0, 12, 9, 0)`, and `(3, 0, 12, 12, 2)` is `ICC_HPPIR1_EL1`.
    fn fields(self) -> (u8, u8, u8, u8, u8) {
        match self {
            IccRegister::SreEl1 => (3, 0, 12, 12, 5),
            IccRegister::CtlrEl1 => (3, 0, 12, 12, 4),
            IccRegister::PmrEl1 => (3, 0, 4, 6, 0),
            IccRegister::Bpr1El1 => (3, 0, 12, 12, 3),
            IccRegister::Ap1r0El1 => (3, 0, 12, 9, 0),
            IccRegister::Igrpen1El1 => (3, 0, 12, 12, 7),
            IccRegister::Iar1El1 => (3, 0, 12, 12, 0),
            IccRegister::Eoir1El1 => (3, 0, 12, 12, 1),
            IccRegister::DirEl1 => (3, 0, 12, 11, 1),
            IccRegister::RprEl1 => (3, 0, 12, 11, 3),
            IccRegister::Sgi1rEl1 => (3, 0, 12, 11, 5),
        }
    }

    /// The register's `ISS` fields, as a trapped access carries them.
    pub fn encoding(self) -> u64 {
        let (op0, op1, crn, crm, op2) = self.fields();
        (u64::from(op0) << 20)
            | (u64::from(op1) << 14)
            | (u64::from(crn) << 10)
            | (u64::from(op2) << 17)
            | (u64::from(crm) << 1)
    }

    /// The register a trapped access's `ISS` encoding names, or `None` when
    /// the trap names a register outside the CPU interface.
    pub fn from_encoding(encoding: u32) -> Option<Self> {
        let encoding = u64::from(encoding) & crate::exit::SYSREG_MASK;
        Self::ALL
            .into_iter()
            .find(|register| register.encoding() == encoding)
    }
}

/// What a trapped `MSR`/`MRS` names.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SystemRegisterTrap {
    /// The CPU interface register.
    pub register: IccRegister,
    /// The guest register the value moves through.
    pub rt: u8,
    /// Whether the guest read the register rather than writing it.
    pub is_read: bool,
}

impl SystemRegisterTrap {
    /// The trap an `ESR_EL2` value describes, or `None` when the trap names
    /// something other than the CPU interface.
    pub fn decode(syndrome: u64) -> Option<Self> {
        if (syndrome >> 26) & 0x3f != EC_SYSTEMREGISTERTRAP {
            return None;
        }
        let op0 = (syndrome >> 20) & 0x3;
        if op0 != 3 {
            return None;
        }
        let (op1, crn, crm, op2) = (
            (syndrome >> 14) & 0x7,
            (syndrome >> 10) & 0xf,
            (syndrome >> 1) & 0xf,
            (syndrome >> 17) & 0x7,
        );
        IccRegister::ALL
            .into_iter()
            .find(|register| {
                let fields = register.fields();
                (
                    u64::from(fields.1),
                    u64::from(fields.2),
                    u64::from(fields.3),
                    u64::from(fields.4),
                ) == (op1, crn, crm, op2)
            })
            .map(|register| SystemRegisterTrap {
                register,
                rt: ((syndrome >> 5) & 0x1f) as u8,
                is_read: syndrome & 1 == 1,
            })
    }
}

/// A load or store the model cannot serve.
#[derive(Clone, Copy, Debug, Eq, PartialEq, thiserror::Error)]
pub enum MmioError {
    /// No window of this model covers the access.
    #[error("the guest's access is outside every interrupt-controller window")]
    Unmapped,
    /// The machine has no such vCPU.
    #[error("the machine has no vCPU {0}")]
    NoSuchVcpu(u32),
    /// The access width is not a width a register has.
    #[error("the guest's {width}-byte access at {offset:#x} is not a register")]
    Width {
        /// The address the guest used.
        offset: u64,
        /// The width the guest used.
        width: usize,
    },
}

/// The CPU interface as the exit handler reaches it.
///
/// A trapped `MSR`/`MRS` names one register of one vCPU, so the host binds the
/// controller to the vCPU whose exit it serves and decodes the trap's
/// encoding. A register outside the interface answers `None` and `false`, which
/// the handler reports as an unimplemented register.
#[derive(Debug)]
pub struct GicRegisterHost<'a> {
    gic: &'a mut Gic,
    vcpu: u32,
}

impl<'a> GicRegisterHost<'a> {
    /// The interface of vCPU `vcpu` on `gic`.
    pub fn new(gic: &'a mut Gic, vcpu: u32) -> Self {
        GicRegisterHost { gic, vcpu }
    }
}

impl SystemRegisterHost for GicRegisterHost<'_> {
    fn read(&mut self, register: u32) -> Option<u64> {
        let register = IccRegister::from_encoding(register)?;
        self.gic.read_system_register(self.vcpu, register).ok()
    }

    fn write(&mut self, register: u32, value: u64) -> bool {
        let Some(register) = IccRegister::from_encoding(register) else {
            return false;
        };
        self.gic
            .write_system_register(self.vcpu, register, value)
            .is_ok()
    }
}

/// The distributor's global configuration.
#[derive(Debug)]
struct Distributor {
    ctlr: u32,
    enabled: Vec<u64>,
    priority: Vec<u8>,
    config: Vec<u32>,
    router: Vec<u64>,
    target: Vec<u32>,
}

impl Distributor {
    fn new() -> Self {
        Distributor {
            ctlr: 0,
            enabled: vec![0; WORD_COUNT],
            priority: vec![DEFAULT_PRIORITY; INTERRUPT_COUNT],
            config: vec![0; IMPLEMENTED_COUNT.div_ceil(16)],
            router: vec![0; SPI_COUNT],
            target: vec![0; IMPLEMENTED_COUNT.div_ceil(4)],
        }
    }

    /// `GICD_CTLR` as the guest reads it: the written bits, `DS` set and `RWP`
    /// clear.
    fn ctlr_value(&self) -> u32 {
        (self.ctlr & !(CTLR_DS | CTLR_RWP)) | CTLR_DS
    }

    /// Whether the distributor forwards an enabled line.
    fn forwards(&self) -> bool {
        self.ctlr & (CTLR_ENABLE_G1 | CTLR_ENABLE_G1A) != 0
    }
}

/// One vCPU's redistributor and its pending and active sets.
#[derive(Debug)]
struct Redistributor {
    waker: u32,
    enabled: u64,
    priority: [u8; PRIVATE_COUNT],
    config: u32,
    pending: Vec<AtomicU64>,
    active: Vec<u64>,
}

impl Redistributor {
    fn new() -> Self {
        Redistributor {
            waker: WAKER_PROCESSOR_SLEEP | WAKER_CHILDREN_ASLEEP,
            enabled: 0,
            priority: [DEFAULT_PRIORITY; PRIVATE_COUNT],
            config: 0,
            pending: (0..WORD_COUNT).map(|_| AtomicU64::new(0)).collect(),
            active: vec![0; WORD_COUNT],
        }
    }

    /// `GICR_WAKER` as the guest reads it: the child follows the processor.
    fn waker_value(&self) -> u32 {
        if self.waker & WAKER_PROCESSOR_SLEEP != 0 {
            WAKER_PROCESSOR_SLEEP | WAKER_CHILDREN_ASLEEP
        } else {
            0
        }
    }

    /// `GICR_TYPER` for the vCPU at `index`.
    fn typer(&self, index: usize, last: bool) -> u64 {
        let last_bit = if last { 1 << 4 } else { 0 };
        (Mpidr::for_index(index as u32).affinity() << 32)
            | ((index as u64 & 0xffff) << 8)
            | last_bit
    }
}

/// One vCPU's CPU interface registers.
#[derive(Debug)]
struct CpuInterface {
    sre: u32,
    ctlr: u32,
    pmr: u32,
    bpr1: u32,
    ap1r0: u32,
    igrpen1: u32,
    running: Vec<(u32, u8)>,
}

impl CpuInterface {
    fn new() -> Self {
        CpuInterface {
            sre: 0,
            ctlr: 0,
            pmr: 0,
            bpr1: 0,
            ap1r0: 0,
            igrpen1: 0,
            running: Vec::new(),
        }
    }

    /// The priority of the innermost acknowledged interrupt.
    fn running_priority(&self) -> u32 {
        self.running
            .last()
            .map_or(0xff, |&(_, priority)| u32::from(priority))
    }
}

/// The controller one machine keeps.
///
/// A [`GicModel::KernelV3`] controller owns no window, so every access answers
/// [`MmioError::Unmapped`]: its lines move through the host's `hv_gic_*` calls
/// rather than through this register file.
#[derive(Debug)]
pub struct Gic {
    model: GicModel,
    host: GicHost,
    distributor: Distributor,
    redistributors: Vec<Redistributor>,
    cpu_interfaces: Vec<CpuInterface>,
    injected: Vec<AtomicBool>,
    /// The lock a claim and a notification share, so a line asserted between a
    /// claim's read and its mark is never lost.
    injection_gate: Mutex<()>,
    /// The pause a test installs between a claim's read and its mark.
    #[cfg(test)]
    claim_pause: ClaimPause,
}

/// The pause point a test installs inside a claim's read window.
#[cfg(test)]
#[derive(Default)]
struct ClaimPause(Option<Box<dyn Fn() + Send + Sync>>);

#[cfg(test)]
impl std::fmt::Debug for ClaimPause {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("ClaimPause")
    }
}

impl Gic {
    /// Builds the controller this host serves with.
    pub fn new(
        host: GicHost,
        system_register_interface: bool,
        vcpu_count: u32,
    ) -> Result<Self, Error> {
        if vcpu_count == 0 || vcpu_count > MAX_VCPUS {
            return Err(Error::InvalidConfiguration(format!(
                "a GIC serves between 1 and {MAX_VCPUS} vCPUs, not {vcpu_count}"
            )));
        }
        let count = vcpu_count as usize;
        Ok(Gic {
            model: host.model(system_register_interface),
            host,
            distributor: Distributor::new(),
            redistributors: (0..count).map(|_| Redistributor::new()).collect(),
            cpu_interfaces: (0..count).map(|_| CpuInterface::new()).collect(),
            injected: (0..count).map(|_| AtomicBool::new(false)).collect(),
            injection_gate: Mutex::new(()),
            #[cfg(test)]
            claim_pause: ClaimPause::default(),
        })
    }

    /// The model in use.
    pub fn model(&self) -> GicModel {
        self.model
    }

    /// What the host answered about its own controller.
    pub fn host(&self) -> GicHost {
        self.host
    }

    /// Records a device's asserted line so the next run injects it.
    ///
    /// The line is routed the way the distributor routes it, and an assert of
    /// a line the guest already has pending sets the same bit, so a second
    /// notification is never lost and never counted. A private line is
    /// asserted through [`Gic::assert_private_line`], which names its vCPU.
    pub fn assert_line(&self, line: SpiLine) {
        let intid = line.0 as usize;
        if !(PRIVATE_COUNT..IMPLEMENTED_COUNT).contains(&intid) {
            return;
        }
        if let Some(vcpu) = self.route(intid) {
            self.set_pending(vcpu, intid, true);
        }
    }

    /// Lowers a device's line, which retires a pending bit the guest has not
    /// taken yet after the device cleared its own status.
    pub fn deassert_line(&self, line: SpiLine) {
        let intid = line.0 as usize;
        if !(PRIVATE_COUNT..IMPLEMENTED_COUNT).contains(&intid) {
            return;
        }
        if let Some(vcpu) = self.route(intid) {
            self.set_pending(vcpu, intid, false);
        }
    }

    /// Whether a line the vCPU has not taken is due for it, which is what a
    /// parked carrier waits for.
    ///
    /// The answer is read without the injection gate: the park predicate runs
    /// under the timer's condition mutex and only needs to know whether a
    /// notification already recorded a pending bit, not to claim it.
    pub fn deliverable(&self, vcpu: u32) -> bool {
        self.index(vcpu)
            .is_some_and(|index| self.first_deliverable(index).is_some())
    }

    /// Records a private line asserted for one vCPU, which is how the virtual
    /// timer raises its own interrupt id.
    pub fn assert_private_line(&self, vcpu: u32, line: SpiLine) {
        let Some(index) = self.index(vcpu) else {
            return;
        };
        let intid = line.0 as usize;
        if intid >= PRIVATE_COUNT {
            return;
        }
        self.set_pending(index, intid, true);
    }

    /// Records a private line lowered for one vCPU, which is how the virtual
    /// timer retires its own interrupt id once the guest has taken it.
    pub fn deassert_private_line(&self, vcpu: u32, line: SpiLine) {
        let Some(index) = self.index(vcpu) else {
            return;
        };
        let intid = line.0 as usize;
        if intid >= PRIVATE_COUNT {
            return;
        }
        self.set_pending(index, intid, false);
    }

    /// The line the vCPU must be woken for before its next run, claimed
    /// together with the record that the wake-up is owed.
    ///
    /// One answer covers every queue that notified since the last wake-up, so
    /// a caller issues at most one pending-interrupt call per run. The claim
    /// and a notification share [`Gic::injection_gate`], so a line asserted
    /// between the claim's read and its mark is delivered on the next run
    /// rather than lost. The value becomes `Some` again once the guest
    /// acknowledges a line and another stays pending.
    pub fn claim_injection(&self, vcpu: u32) -> Option<SpiLine> {
        let index = self.index(vcpu)?;
        let _gate = self
            .injection_gate
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if self.injected[index].load(Ordering::Acquire) {
            return None;
        }
        let line = self
            .first_deliverable(index)
            .map(|intid| SpiLine(intid as u32))?;
        #[cfg(test)]
        if let Some(pause) = &self.claim_pause.0 {
            pause();
        }
        self.injected[index].store(true, Ordering::Release);
        Some(line)
    }

    /// Installs the pause a claim runs between its read and its mark, which a
    /// test uses to race a notification into that window instead of hoping a
    /// plain two-thread loop hits it.
    #[cfg(test)]
    fn pause_claims(&mut self, pause: Box<dyn Fn() + Send + Sync>) {
        self.claim_pause.0 = Some(pause);
    }

    /// Serves a load this vCPU made inside one of the model's windows.
    pub fn mmio_read(&mut self, vcpu: u32, address: u64, width: usize) -> Result<u64, MmioError> {
        let index = self.index(vcpu).ok_or(MmioError::NoSuchVcpu(vcpu))?;
        check_width(address, width)?;
        match self.model {
            GicModel::UserspaceV3 => {
                if let Some(offset) = within(address, DISTRIBUTOR_BASE, DISTRIBUTOR_SIZE_V3) {
                    return Ok(assemble(width, |byte| {
                        self.distributor_byte(index, offset + byte as u64)
                    }));
                }
                if let Some(offset) = within(
                    address,
                    REDISTRIBUTOR_BASE,
                    REDISTRIBUTOR_STRIDE * self.vcpu_count() as u64,
                ) {
                    let cpu = (offset / REDISTRIBUTOR_STRIDE) as usize;
                    let inner = offset % REDISTRIBUTOR_STRIDE;
                    return Ok(assemble(width, |byte| {
                        self.redistributor_byte(cpu, inner + byte as u64)
                    }));
                }
                Err(MmioError::Unmapped)
            }
            GicModel::UserspaceV2 => {
                if let Some(offset) = within(address, DISTRIBUTOR_BASE, DISTRIBUTOR_SIZE_V2) {
                    return Ok(assemble(width, |byte| {
                        self.distributor_byte(index, offset + byte as u64)
                    }));
                }
                if let Some(offset) = within(address, CPU_INTERFACE_BASE, CPU_INTERFACE_SIZE) {
                    return self.read_cpu_interface(index, offset, width);
                }
                Err(MmioError::Unmapped)
            }
            GicModel::KernelV3 => Err(MmioError::Unmapped),
        }
    }

    /// Serves a store this vCPU made inside one of the model's windows.
    pub fn mmio_write(
        &mut self,
        vcpu: u32,
        address: u64,
        width: usize,
        value: u64,
    ) -> Result<(), MmioError> {
        let index = self.index(vcpu).ok_or(MmioError::NoSuchVcpu(vcpu))?;
        check_width(address, width)?;
        match self.model {
            GicModel::UserspaceV3 => {
                if let Some(offset) = within(address, DISTRIBUTOR_BASE, DISTRIBUTOR_SIZE_V3) {
                    scatter(width, value, |byte, value| {
                        self.distributor_store(index, offset + byte as u64, value)
                    });
                    return Ok(());
                }
                if let Some(offset) = within(
                    address,
                    REDISTRIBUTOR_BASE,
                    REDISTRIBUTOR_STRIDE * self.vcpu_count() as u64,
                ) {
                    let cpu = (offset / REDISTRIBUTOR_STRIDE) as usize;
                    let inner = offset % REDISTRIBUTOR_STRIDE;
                    scatter(width, value, |byte, value| {
                        self.redistributor_store(cpu, inner + byte as u64, value)
                    });
                    return Ok(());
                }
                Err(MmioError::Unmapped)
            }
            GicModel::UserspaceV2 => {
                if let Some(offset) = within(address, DISTRIBUTOR_BASE, DISTRIBUTOR_SIZE_V2) {
                    // `GICD_SGIR` is one word: the target list and the SGI id
                    // are only meaningful together, so it never goes through
                    // the byte scatter.
                    if offset == SGIR_OFFSET && width == SGIR_WIDTH {
                        self.send_softint(index, value as u32);
                        return Ok(());
                    }
                    scatter(width, value, |byte, value| {
                        self.distributor_store(index, offset + byte as u64, value)
                    });
                    return Ok(());
                }
                if let Some(offset) = within(address, CPU_INTERFACE_BASE, CPU_INTERFACE_SIZE) {
                    return self.write_cpu_interface(index, offset, width, value);
                }
                Err(MmioError::Unmapped)
            }
            GicModel::KernelV3 => Err(MmioError::Unmapped),
        }
    }

    /// Serves a read of one CPU interface register.
    pub fn read_system_register(
        &mut self,
        vcpu: u32,
        register: IccRegister,
    ) -> Result<u64, MmioError> {
        let index = self.index(vcpu).ok_or(MmioError::NoSuchVcpu(vcpu))?;
        let value = match register {
            IccRegister::SreEl1 => u64::from(self.cpu_interfaces[index].sre),
            IccRegister::CtlrEl1 => u64::from(self.cpu_interfaces[index].ctlr),
            IccRegister::PmrEl1 => u64::from(self.cpu_interfaces[index].pmr),
            IccRegister::Bpr1El1 => u64::from(self.cpu_interfaces[index].bpr1),
            IccRegister::Ap1r0El1 => u64::from(self.cpu_interfaces[index].ap1r0),
            IccRegister::Igrpen1El1 => u64::from(self.cpu_interfaces[index].igrpen1),
            IccRegister::Iar1El1 => u64::from(self.acknowledge_index(index)),
            IccRegister::RprEl1 => u64::from(self.cpu_interfaces[index].running_priority()),
            IccRegister::Eoir1El1 | IccRegister::DirEl1 | IccRegister::Sgi1rEl1 => 0,
        };
        Ok(value)
    }

    /// Serves a write of one CPU interface register.
    pub fn write_system_register(
        &mut self,
        vcpu: u32,
        register: IccRegister,
        value: u64,
    ) -> Result<(), MmioError> {
        let index = self.index(vcpu).ok_or(MmioError::NoSuchVcpu(vcpu))?;
        let word = value as u32;
        match register {
            IccRegister::SreEl1 => self.cpu_interfaces[index].sre = word & ICC_SRE_SRE,
            // `ICC_CTLR_EL1` carries no state the model acts on. `EOImode`
            // stays clear because a guest at EL1 with no EL2 never sets it,
            // and the model implements none of the register's other fields,
            // so a write is dropped and the register reads zero.
            IccRegister::CtlrEl1 => {}
            IccRegister::PmrEl1 => self.cpu_interfaces[index].pmr = word & 0xff,
            IccRegister::Bpr1El1 => self.cpu_interfaces[index].bpr1 = word & 0x7,
            IccRegister::Ap1r0El1 => self.cpu_interfaces[index].ap1r0 = word,
            IccRegister::Igrpen1El1 => self.cpu_interfaces[index].igrpen1 = word & 1,
            IccRegister::Eoir1El1 => self.complete_index(index, word),
            // `ICC_DIR_EL1` is a deactivate, which with EOImode clear the
            // interface never issues; the model answers success and keeps the
            // line active.
            IccRegister::DirEl1 => {}
            IccRegister::Sgi1rEl1 => self.send_sgi(index, value),
            IccRegister::Iar1El1 | IccRegister::RprEl1 => {}
        }
        Ok(())
    }

    /// Acknowledges the highest-priority line the vCPU may take, or
    /// [`SPURIOUS`] when none is pending.
    pub fn acknowledge(&mut self, vcpu: u32) -> Result<u32, MmioError> {
        let index = self.index(vcpu).ok_or(MmioError::NoSuchVcpu(vcpu))?;
        Ok(self.acknowledge_index(index))
    }

    /// Completes one acknowledged line: the priority drops and the line
    /// deactivates, which is what the guest's single `ICC_EOIR1_EL1` write
    /// does.
    pub fn complete(&mut self, vcpu: u32, intid: u32) -> Result<(), MmioError> {
        let index = self.index(vcpu).ok_or(MmioError::NoSuchVcpu(vcpu))?;
        self.complete_index(index, intid);
        Ok(())
    }

    fn vcpu_count(&self) -> usize {
        self.redistributors.len()
    }

    fn index(&self, vcpu: u32) -> Option<usize> {
        let index = usize::try_from(vcpu).ok()?;
        (index < self.vcpu_count()).then_some(index)
    }

    fn is_v2(&self) -> bool {
        self.model == GicModel::UserspaceV2
    }

    /// The vCPU the distributor hands `intid` to, or `None` when its routing
    /// names no implemented vCPU, in which case the line is dropped.
    fn route(&self, intid: usize) -> Option<usize> {
        if !(PRIVATE_COUNT..IMPLEMENTED_COUNT).contains(&intid) {
            return None;
        }
        if self.is_v2() {
            let mask = (self.distributor.target[intid / 4] >> ((intid % 4) * 8)) as u8;
            return (0..self.vcpu_count()).find(|&vcpu| mask & (1 << vcpu) != 0);
        }
        let router = self.distributor.router[intid - PRIVATE_COUNT];
        if router & IROUTER_IRM != 0 {
            return Some(0);
        }
        let affinity = router & AFFINITY_MASK;
        // A reset entry is zero, which names affinity 0.0.0.0 and is the valid
        // route to vCPU 0 rather than an unrouted line.
        (0..self.vcpu_count()).find(|&vcpu| Mpidr::for_index(vcpu as u32).affinity() == affinity)
    }

    /// Sets or clears one line's pending bit in a vCPU's set.
    ///
    /// The update runs under [`Gic::injection_gate`], the lock a claim shares,
    /// so a notification that arrives during a claim is either seen by that
    /// claim or delivered on the next run; it is never cancelled by the
    /// claim's own mark.
    fn set_pending(&self, vcpu: usize, intid: usize, pending: bool) {
        let _gate = self
            .injection_gate
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let word = &self.redistributors[vcpu].pending[intid / 64];
        let mask = 1u64 << (intid % 64);
        if pending {
            word.fetch_or(mask, Ordering::AcqRel);
        } else {
            word.fetch_and(!mask, Ordering::AcqRel);
        }
        self.injected[vcpu].store(false, Ordering::Release);
    }

    fn pending(&self, vcpu: usize, intid: usize) -> bool {
        (self.redistributors[vcpu].pending[intid / 64].load(Ordering::Acquire) >> (intid % 64)) & 1
            == 1
    }

    fn set_active(&mut self, vcpu: usize, intid: usize, active: bool) {
        let word = &mut self.redistributors[vcpu].active[intid / 64];
        let mask = 1u64 << (intid % 64);
        if active {
            *word |= mask;
        } else {
            *word &= !mask;
        }
    }

    fn active(&self, vcpu: usize, intid: usize) -> bool {
        (self.redistributors[vcpu].active[intid / 64] >> (intid % 64)) & 1 == 1
    }

    fn line_enabled(&self, vcpu: usize, intid: usize) -> bool {
        // An SGI has no enable bit: writing `GICD_ISENABLER0` below bit 16 is
        // ignored and the line stays enabled.
        if intid < SGI_COUNT {
            return true;
        }
        if intid < PRIVATE_COUNT {
            return (self.redistributors[vcpu].enabled >> intid) & 1 == 1;
        }
        if intid >= IMPLEMENTED_COUNT {
            return false;
        }
        (self.distributor.enabled[intid / 64] >> (intid % 64)) & 1 == 1
    }

    fn line_priority(&self, vcpu: usize, intid: usize) -> u8 {
        if intid < PRIVATE_COUNT {
            return self.redistributors[vcpu].priority[intid];
        }
        self.distributor.priority[intid]
    }

    /// The lowest interrupt id the vCPU has pending and enabled.
    fn first_deliverable(&self, vcpu: usize) -> Option<usize> {
        for (word_index, word) in self.redistributors[vcpu].pending.iter().enumerate() {
            let mut bits = word.load(Ordering::Acquire);
            while bits != 0 {
                let intid = word_index * 64 + bits.trailing_zeros() as usize;
                bits &= bits - 1;
                if intid < IMPLEMENTED_COUNT && self.line_enabled(vcpu, intid) {
                    return Some(intid);
                }
            }
        }
        None
    }

    /// What the CPU interface delivers to the vCPU next.
    fn best_pending(&self, vcpu: usize, pmr: u32, running: Option<u8>) -> Option<(usize, u8)> {
        let mut best: Option<(usize, u8)> = None;
        for (word_index, word) in self.redistributors[vcpu].pending.iter().enumerate() {
            let mut bits = word.load(Ordering::Acquire);
            while bits != 0 {
                let intid = word_index * 64 + bits.trailing_zeros() as usize;
                bits &= bits - 1;
                if intid >= IMPLEMENTED_COUNT
                    || !self.line_enabled(vcpu, intid)
                    || !self.serves(vcpu, intid)
                {
                    continue;
                }
                let priority = self.line_priority(vcpu, intid);
                // The mask gates delivery at or above it, and a line only
                // preempts one whose priority it beats.
                if u32::from(priority) >= pmr {
                    continue;
                }
                if running.is_some_and(|running| priority >= running) {
                    continue;
                }
                if best.is_none_or(|(_, best_priority)| priority < best_priority) {
                    best = Some((intid, priority));
                }
            }
        }
        best
    }

    /// Whether the distributor forwards this line: it must be enabled, the
    /// distributor must be on, and an SPI must still be routed to this vCPU.
    fn serves(&self, vcpu: usize, intid: usize) -> bool {
        if intid >= PRIVATE_COUNT && !self.distributor.forwards() {
            return false;
        }
        if intid >= PRIVATE_COUNT && self.route(intid) != Some(vcpu) {
            return false;
        }
        true
    }

    fn interface_enabled(&self, vcpu: usize) -> bool {
        if self.is_v2() {
            return self.cpu_interfaces[vcpu].ctlr & GICC_CTLR_ENABLE != 0;
        }
        self.cpu_interfaces[vcpu].sre & ICC_SRE_SRE != 0
            && self.cpu_interfaces[vcpu].igrpen1 & 1 != 0
    }

    fn acknowledge_index(&mut self, vcpu: usize) -> u32 {
        if !self.interface_enabled(vcpu) {
            return SPURIOUS;
        }
        let pmr = self.cpu_interfaces[vcpu].pmr;
        let running = self.cpu_interfaces[vcpu]
            .running
            .last()
            .map(|&(_, priority)| priority);
        let Some((intid, priority)) = self.best_pending(vcpu, pmr, running) else {
            return SPURIOUS;
        };
        self.set_pending(vcpu, intid, false);
        self.set_active(vcpu, intid, true);
        self.cpu_interfaces[vcpu]
            .running
            .push((intid as u32, priority));
        intid as u32
    }

    fn complete_index(&mut self, vcpu: usize, intid: u32) {
        let intid = intid as usize;
        if intid >= IMPLEMENTED_COUNT || !self.active(vcpu, intid) {
            return;
        }
        self.set_active(vcpu, intid, false);
        let running = &mut self.cpu_interfaces[vcpu].running;
        if let Some(position) = running.iter().rposition(|&(id, _)| id as usize == intid) {
            running.truncate(position);
        }
    }

    /// Delivers an `ICC_SGI1R_EL1` write to the vCPUs its target list and
    /// affinity name. The register carries Aff1 in bits 23:16, Aff2 in 39:32
    /// and Aff3 in 55:48, packed into `MPIDR` affinity bits 15:8, 23:16 and
    /// 39:32; bits 15:0 are the Aff0 target mask and bit 40 broadcasts to
    /// every vCPU but the sender.
    fn send_sgi(&mut self, sender: usize, value: u64) {
        let intid = ((value >> 24) & 0xf) as usize;
        let targets = value & 0xffff;
        let affinity = (((value >> 16) & 0xff) << 8)
            | (((value >> 32) & 0xff) << 16)
            | (((value >> 48) & 0xff) << 32);
        let broadcast = (value >> 40) & 1 == 1;
        for vcpu in 0..self.vcpu_count() {
            let mpidr = Mpidr::for_index(vcpu as u32);
            if mpidr.affinity() & !0xff != affinity {
                continue;
            }
            let targeted = if broadcast {
                vcpu != sender
            } else {
                targets & (1 << mpidr.level(0)) != 0
            };
            if targeted {
                self.set_pending(vcpu, intid, true);
            }
        }
    }

    fn set_enabled(&mut self, vcpu: usize, intid: usize, enabled: bool) {
        if intid < PRIVATE_COUNT {
            if !self.is_v2() {
                return;
            }
            let mask = 1u64 << intid;
            if enabled {
                self.redistributors[vcpu].enabled |= mask;
            } else {
                self.redistributors[vcpu].enabled &= !mask;
            }
            return;
        }
        if intid >= IMPLEMENTED_COUNT {
            return;
        }
        let word = &mut self.distributor.enabled[intid / 64];
        let mask = 1u64 << (intid % 64);
        if enabled {
            *word |= mask;
        } else {
            *word &= !mask;
        }
    }

    /// One byte of `GICD_ISENABLER`, as the vCPU reads it.
    fn distributor_enabled_byte(&self, vcpu: usize, byte: usize) -> u8 {
        let mut value = 0u8;
        for bit in 0..8 {
            let intid = byte * 8 + bit;
            let enabled = if intid < PRIVATE_COUNT {
                self.is_v2() && self.line_enabled(vcpu, intid)
            } else {
                intid < IMPLEMENTED_COUNT && self.line_enabled(vcpu, intid)
            };
            if enabled {
                value |= 1 << bit;
            }
        }
        value
    }

    /// One byte of `GICD_ISPENDR`, which reads the union across the vCPUs.
    fn distributor_pending_byte(&self, vcpu: usize, byte: usize) -> u8 {
        let mut value = 0u8;
        for bit in 0..8 {
            let intid = byte * 8 + bit;
            let pending = if intid < PRIVATE_COUNT {
                self.is_v2() && self.pending(vcpu, intid)
            } else {
                intid < IMPLEMENTED_COUNT
                    && (0..self.vcpu_count()).any(|cpu| self.pending(cpu, intid))
            };
            if pending {
                value |= 1 << bit;
            }
        }
        value
    }

    /// One byte of `GICD_ISACTIVER`, which reads the union across the vCPUs.
    fn distributor_active_byte(&self, vcpu: usize, byte: usize) -> u8 {
        let mut value = 0u8;
        for bit in 0..8 {
            let intid = byte * 8 + bit;
            let active = if intid < PRIVATE_COUNT {
                self.is_v2() && self.active(vcpu, intid)
            } else {
                intid < IMPLEMENTED_COUNT
                    && (0..self.vcpu_count()).any(|cpu| self.active(cpu, intid))
            };
            if active {
                value |= 1 << bit;
            }
        }
        value
    }

    fn distributor_byte(&self, vcpu: usize, offset: u64) -> u8 {
        match offset {
            0x0000..=0x0003 => byte_of(u64::from(self.distributor.ctlr_value()), offset),
            0x0004..=0x0007 => byte_of(u64::from(self.typer()), offset - 0x0004),
            0x0100..=0x01ff => self.distributor_enabled_byte(vcpu, (offset - 0x0100) as usize),
            0x0200..=0x02ff => self.distributor_pending_byte(vcpu, (offset - 0x0200) as usize),
            0x0300..=0x03ff => self.distributor_active_byte(vcpu, (offset - 0x0300) as usize),
            0x0400..=0x07ff => {
                let intid = (offset - 0x0400) as usize;
                if intid < PRIVATE_COUNT {
                    if self.is_v2() {
                        self.redistributors[vcpu].priority[intid]
                    } else {
                        0
                    }
                } else {
                    self.distributor.priority.get(intid).copied().unwrap_or(0)
                }
            }
            0x0800..=0x0bff if self.is_v2() => {
                let word = ((offset - 0x0800) / 4) as usize;
                let shift = ((offset - 0x0800) % 4) * 8;
                self.distributor
                    .target
                    .get(word)
                    .map_or(0, |target| (target >> shift) as u8)
            }
            0x0c00..=0x0cff => {
                let word = ((offset - 0x0c00) / 4) as usize;
                let shift = ((offset - 0x0c00) % 4) * 8;
                self.distributor
                    .config
                    .get(word)
                    .map_or(0, |config| (config >> shift) as u8)
            }
            0x6000..=0x7fe7 => {
                let entry = (offset - IROUTER_BASE) as usize / 8;
                if entry < PRIVATE_COUNT {
                    return 0;
                }
                byte_of(
                    self.distributor
                        .router
                        .get(entry - PRIVATE_COUNT)
                        .copied()
                        .unwrap_or(0),
                    offset - (IROUTER_BASE + entry as u64 * 8),
                )
            }
            0xffe8..=0xffeb => byte_of(u64::from(PIDR2_GICV3), offset - 0xffe8),
            _ => 0,
        }
    }

    /// `GICD_TYPER`, or `GICD_CTR` on a GICv2, which reports the same line
    /// count in the two layouts' shared low field.
    fn typer(&self) -> u32 {
        let lines = IMPLEMENTED_COUNT.div_ceil(32) as u32 - 1;
        if self.is_v2() {
            lines
        } else {
            lines | (9 << 19)
        }
    }

    fn distributor_store(&mut self, vcpu: usize, offset: u64, value: u8) {
        match offset {
            0x0000..=0x0003 => {
                let shift = ((offset & 3) * 8) as u32;
                let mask = 0xffu32 << shift;
                let mut ctlr = self.distributor.ctlr & !mask;
                ctlr |= u32::from(value) << shift;
                self.distributor.ctlr = ctlr & !(CTLR_RWP | CTLR_DS);
            }
            0x0100..=0x017f => {
                self.store_enable_bits(vcpu, (offset - 0x0100) as usize, value, true)
            }
            0x0180..=0x01ff => {
                self.store_enable_bits(vcpu, (offset - 0x0180) as usize, value, false)
            }
            0x0200..=0x027f => {
                self.store_pending_bits(vcpu, (offset - 0x0200) as usize, value, true)
            }
            0x0280..=0x02ff => {
                self.store_pending_bits(vcpu, (offset - 0x0280) as usize, value, false)
            }
            0x0300..=0x037f => {
                self.store_active_bits(vcpu, (offset - 0x0300) as usize, value, true)
            }
            0x0380..=0x03ff => {
                self.store_active_bits(vcpu, (offset - 0x0380) as usize, value, false)
            }
            0x0400..=0x07ff => {
                let intid = (offset - 0x0400) as usize;
                if intid < PRIVATE_COUNT {
                    if self.is_v2() {
                        self.redistributors[vcpu].priority[intid] = value;
                    }
                } else if let Some(priority) = self.distributor.priority.get_mut(intid) {
                    *priority = value;
                }
            }
            0x0c00..=0x0cff => {
                let word = ((offset - 0x0c00) / 4) as usize;
                let shift = ((offset - 0x0c00) % 4) * 8;
                if let Some(config) = self.distributor.config.get_mut(word) {
                    *config = (*config & !(0xff << shift)) | (u32::from(value) << shift);
                }
            }
            0x6000..=0x7fe7 => {
                let entry = (offset - IROUTER_BASE) as usize / 8;
                if entry < PRIVATE_COUNT {
                    return;
                }
                let shift = (offset & 7) * 8;
                if let Some(router) = self.distributor.router.get_mut(entry - PRIVATE_COUNT) {
                    *router = (*router & !(0xffu64 << shift)) | (u64::from(value) << shift);
                }
            }
            0x0800..=0x0bff => {
                if self.is_v2() {
                    let word = ((offset - 0x0800) / 4) as usize;
                    let shift = ((offset - 0x0800) % 4) * 8;
                    if let Some(target) = self.distributor.target.get_mut(word) {
                        *target = (*target & !(0xffu32 << shift)) | (u32::from(value) << shift);
                    }
                }
            }
            0x0f00..=0x0f03 => {}
            _ => {}
        }
    }

    fn store_enable_bits(&mut self, vcpu: usize, byte: usize, value: u8, enabled: bool) {
        for bit in 0..8 {
            if value & (1 << bit) == 0 {
                continue;
            }
            self.set_enabled(vcpu, byte * 8 + bit, enabled);
        }
    }

    fn store_pending_bits(&mut self, vcpu: usize, byte: usize, value: u8, pending: bool) {
        for bit in 0..8 {
            if value & (1 << bit) == 0 {
                continue;
            }
            let intid = byte * 8 + bit;
            if intid < PRIVATE_COUNT {
                if self.is_v2() {
                    self.set_pending(vcpu, intid, pending);
                }
            } else if intid < IMPLEMENTED_COUNT {
                if pending {
                    if let Some(target) = self.route(intid) {
                        self.set_pending(target, intid, true);
                    }
                } else {
                    for cpu in 0..self.vcpu_count() {
                        self.set_pending(cpu, intid, false);
                    }
                }
            }
        }
    }

    fn store_active_bits(&mut self, vcpu: usize, byte: usize, value: u8, active: bool) {
        for bit in 0..8 {
            if value & (1 << bit) == 0 {
                continue;
            }
            let intid = byte * 8 + bit;
            if intid < PRIVATE_COUNT {
                if self.is_v2() {
                    self.set_active(vcpu, intid, active);
                }
            } else if intid < IMPLEMENTED_COUNT {
                if active {
                    if let Some(target) = self.route(intid) {
                        self.set_active(target, intid, true);
                    }
                } else {
                    for cpu in 0..self.vcpu_count() {
                        self.set_active(cpu, intid, false);
                    }
                }
            }
        }
    }

    /// Delivers a GICv2 `GICD_SGIR` write: the SGI id in bits 3:0, the target
    /// list filter in bits 9:8 and the target list in bits 23:16.
    fn send_softint(&mut self, sender: usize, value: u32) {
        let intid = (value & 0xf) as usize;
        let filter = (value >> 8) & 0x3;
        let targets = (value >> 16) & 0xff;
        for vcpu in 0..self.vcpu_count() {
            let targeted = match filter {
                0 => targets & (1 << vcpu) != 0,
                1 => targets & (1 << vcpu) != 0 && vcpu != sender,
                _ => vcpu != sender,
            };
            if targeted {
                self.set_pending(vcpu, intid, true);
            }
        }
    }

    fn redistributor_byte(&self, vcpu: usize, offset: u64) -> u8 {
        if offset >= SGI_BASE_OFFSET {
            return self.sgi_byte(vcpu, offset - SGI_BASE_OFFSET);
        }
        let last = vcpu + 1 == self.vcpu_count();
        match offset {
            0x0008..=0x000f => {
                byte_of(self.redistributors[vcpu].typer(vcpu, last), offset - 0x0008)
            }
            0x0014..=0x0017 => byte_of(
                u64::from(self.redistributors[vcpu].waker_value()),
                offset - 0x0014,
            ),
            0xffe8..=0xffeb => byte_of(u64::from(PIDR2_GICV3), offset - 0xffe8),
            _ => 0,
        }
    }

    /// One byte of the `SGI_base` page, whose registers reuse the distributor's
    /// offsets over the private interrupt ids.
    fn sgi_byte(&self, vcpu: usize, offset: u64) -> u8 {
        let byte = |base: u64| (offset - base) as usize;
        match offset {
            0x0100..=0x01ff => self.private_bitmap_byte(vcpu, byte(0x0100), State::Enabled),
            0x0200..=0x02ff => self.private_bitmap_byte(vcpu, byte(0x0200), State::Pending),
            0x0300..=0x03ff => self.private_bitmap_byte(vcpu, byte(0x0300), State::Active),
            0x0400..=0x041f => self.redistributors[vcpu].priority[byte(0x0400)],
            0x0c00..=0x0c03 => (self.redistributors[vcpu].config >> ((offset - 0x0c00) * 8)) as u8,
            0xffe8..=0xffeb => byte_of(u64::from(PIDR2_GICV3), offset - 0xffe8),
            _ => 0,
        }
    }

    fn private_bitmap_byte(&self, vcpu: usize, byte: usize, state: State) -> u8 {
        let mut value = 0u8;
        for bit in 0..8 {
            let intid = byte * 8 + bit;
            if intid >= PRIVATE_COUNT {
                continue;
            }
            let set = match state {
                State::Enabled => self.line_enabled(vcpu, intid),
                State::Pending => self.pending(vcpu, intid),
                State::Active => self.active(vcpu, intid),
            };
            if set {
                value |= 1 << bit;
            }
        }
        value
    }

    fn redistributor_store(&mut self, vcpu: usize, offset: u64, value: u8) {
        if offset >= SGI_BASE_OFFSET {
            return self.sgi_store(vcpu, offset - SGI_BASE_OFFSET, value);
        }
        if let 0x0014..=0x0017 = offset {
            let shift = ((offset & 3) * 8) as u32;
            let mask = 0xffu32 << shift;
            let mut waker = self.redistributors[vcpu].waker & !mask;
            waker |= u32::from(value) << shift;
            self.redistributors[vcpu].waker = waker & WAKER_PROCESSOR_SLEEP;
        }
    }

    /// One byte of a store inside the `SGI_base` page, whose offsets repeat the
    /// distributor's over the private interrupt ids.
    fn sgi_store(&mut self, vcpu: usize, offset: u64, value: u8) {
        let byte = |base: u64| (offset - base) as usize;
        match offset {
            0x0100..=0x017f => self.store_private_enable(vcpu, byte(0x0100), value, true),
            0x0180..=0x01ff => self.store_private_enable(vcpu, byte(0x0180), value, false),
            0x0200..=0x027f => self.store_private_pending(vcpu, byte(0x0200), value, true),
            0x0280..=0x02ff => self.store_private_pending(vcpu, byte(0x0280), value, false),
            0x0300..=0x037f => self.store_private_active(vcpu, byte(0x0300), value, true),
            0x0380..=0x03ff => self.store_private_active(vcpu, byte(0x0380), value, false),
            0x0400..=0x041f => self.redistributors[vcpu].priority[byte(0x0400)] = value,
            0x0c00..=0x0c03 => {
                let shift = ((offset - 0x0c00) * 8) as u32;
                let config = &mut self.redistributors[vcpu].config;
                *config = (*config & !(0xff << shift)) | (u32::from(value) << shift);
            }
            _ => {}
        }
    }

    fn store_private_enable(&mut self, vcpu: usize, byte: usize, value: u8, enabled: bool) {
        for bit in 0..8 {
            let intid = byte * 8 + bit;
            if value & (1 << bit) != 0 && intid < PRIVATE_COUNT {
                let mask = 1u64 << intid;
                if enabled {
                    self.redistributors[vcpu].enabled |= mask;
                } else {
                    self.redistributors[vcpu].enabled &= !mask;
                }
            }
        }
    }

    fn store_private_pending(&mut self, vcpu: usize, byte: usize, value: u8, pending: bool) {
        for bit in 0..8 {
            let intid = byte * 8 + bit;
            if value & (1 << bit) != 0 && intid < PRIVATE_COUNT {
                self.set_pending(vcpu, intid, pending);
            }
        }
    }

    fn store_private_active(&mut self, vcpu: usize, byte: usize, value: u8, active: bool) {
        for bit in 0..8 {
            let intid = byte * 8 + bit;
            if value & (1 << bit) != 0 && intid < PRIVATE_COUNT {
                self.set_active(vcpu, intid, active);
            }
        }
    }

    /// Serves one GICv2 `GICC` register, which the guest reaches with 32-bit
    /// accesses only.
    fn read_cpu_interface(
        &mut self,
        vcpu: usize,
        offset: u64,
        width: usize,
    ) -> Result<u64, MmioError> {
        if width != 4 {
            return Err(MmioError::Width { offset, width });
        }
        let value = match offset {
            0x0000 => u64::from(self.cpu_interfaces[vcpu].ctlr),
            0x0004 => u64::from(self.cpu_interfaces[vcpu].pmr),
            0x0008 => u64::from(self.cpu_interfaces[vcpu].bpr1),
            0x000c => u64::from(self.acknowledge_index(vcpu)),
            0x0014 => u64::from(self.cpu_interfaces[vcpu].running_priority()),
            0x00d0..=0x00ec => u64::from(self.cpu_interfaces[vcpu].running_priority()),
            0x00fc => u64::from(GICC_IDENT),
            _ => 0,
        };
        Ok(value)
    }

    fn write_cpu_interface(
        &mut self,
        vcpu: usize,
        offset: u64,
        width: usize,
        value: u64,
    ) -> Result<(), MmioError> {
        if width != 4 {
            return Err(MmioError::Width { offset, width });
        }
        let word = value as u32;
        match offset {
            // `EOImodeNS` stays clear, so a write that sets it is dropped and
            // the bit always reads zero.
            0x0000 => self.cpu_interfaces[vcpu].ctlr = word & !GICC_CTLR_EOIMODE_NS,
            0x0004 => self.cpu_interfaces[vcpu].pmr = word & 0xff,
            0x0008 => self.cpu_interfaces[vcpu].bpr1 = word & 0x7,
            0x0010 => self.complete_index(vcpu, word),
            // `GICC_DIR` with `EOImodeNS` clear is the deactivate the
            // interface never issues; the model answers success and keeps the
            // line active.
            0x1000 => {}
            _ => {}
        }
        Ok(())
    }
}

/// Which private set a byte of the `SGI_base` page reads.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum State {
    Enabled,
    Pending,
    Active,
}

/// The access width a register may have.
fn check_width(address: u64, width: usize) -> Result<(), MmioError> {
    match width {
        1 | 2 | 4 | 8 => Ok(()),
        _ => Err(MmioError::Width {
            offset: address,
            width,
        }),
    }
}

/// The offset of `address` from `base`, when the window of `size` covers it.
fn within(address: u64, base: u64, size: u64) -> Option<u64> {
    address.checked_sub(base).filter(|offset| *offset < size)
}

/// One byte of a register value, picked by the byte's index within the
/// register rather than by the address's low bits, because a register such as
/// `GICR_WAKER` sits at a four-byte-aligned offset.
fn byte_of(value: u64, index: u64) -> u8 {
    (value >> (index * 8)) as u8
}

/// A `width`-byte value built from one byte at a time.
fn assemble(width: usize, byte: impl Fn(usize) -> u8) -> u64 {
    (0..width).fold(0, |value, index| {
        value | (u64::from(byte(index)) << (index * 8))
    })
}

/// Stores one byte at a time.
fn scatter(width: usize, value: u64, mut store: impl FnMut(usize, u8)) {
    for index in 0..width {
        store(index, (value >> (index * 8)) as u8);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fdt::{Description, DeviceTable, MmioWindow, Node};

    fn userspace_v3(vcpu_count: u32) -> Gic {
        let mut gic =
            Gic::new(GicHost::KernelUnavailable, true, vcpu_count).expect("a userspace GICv3");
        write_u32(
            &mut gic,
            0,
            DISTRIBUTOR_BASE,
            CTLR_ENABLE_G1A | CTLR_ENABLE_G1,
        );
        for vcpu in 0..vcpu_count {
            let address = REDISTRIBUTOR_BASE + u64::from(vcpu) * REDISTRIBUTOR_STRIDE + 0x14;
            gic.mmio_write(vcpu, address, 4, 0)
                .expect("a woken redistributor");
            write_system(&mut gic, vcpu, IccRegister::SreEl1, u64::from(ICC_SRE_SRE));
            write_system(&mut gic, vcpu, IccRegister::PmrEl1, 0xf0);
            write_system(&mut gic, vcpu, IccRegister::CtlrEl1, 0);
            write_system(&mut gic, vcpu, IccRegister::Igrpen1El1, 1);
        }
        gic
    }

    fn userspace_v2() -> Gic {
        let mut gic = Gic::new(GicHost::KernelUnavailable, false, 1).expect("a userspace GICv2");
        write_u32(&mut gic, 0, DISTRIBUTOR_BASE, CTLR_ENABLE_G1);
        write_u32(&mut gic, 0, CPU_INTERFACE_BASE, GICC_CTLR_ENABLE);
        write_u32(&mut gic, 0, CPU_INTERFACE_BASE + 0x04, 0xf0);
        gic
    }

    fn write_u32(gic: &mut Gic, vcpu: u32, address: u64, value: u32) {
        gic.mmio_write(vcpu, address, 4, u64::from(value))
            .expect("a register write");
    }

    fn write_system(gic: &mut Gic, vcpu: u32, register: IccRegister, value: u64) {
        gic.write_system_register(vcpu, register, value)
            .expect("a CPU interface write");
    }

    fn read_system(gic: &mut Gic, vcpu: u32, register: IccRegister) -> u64 {
        gic.read_system_register(vcpu, register)
            .expect("a CPU interface read")
    }

    fn enable_spi(gic: &mut Gic, vcpu: u32, intid: u32) {
        let offset = 0x100 + u64::from(intid / 32) * 4;
        let bit = 1u32 << (intid % 32);
        write_u32(gic, vcpu, DISTRIBUTOR_BASE + offset, bit);
    }

    fn enable_private(gic: &mut Gic, vcpu: u32, intid: u32) {
        let address =
            REDISTRIBUTOR_BASE + u64::from(vcpu) * REDISTRIBUTOR_STRIDE + SGI_BASE_OFFSET + 0x100;
        write_u32(gic, vcpu, address, 1 << (intid % 32));
    }

    fn route_spi(gic: &mut Gic, intid: u32, affinity: u64) {
        let address = DISTRIBUTOR_BASE + IROUTER_BASE + u64::from(intid) * 8;
        gic.mmio_write(0, address, 8, affinity)
            .expect("an IROUTER write");
    }

    fn syndrome(register: IccRegister, rt: u8, is_read: bool) -> u64 {
        (EC_SYSTEMREGISTERTRAP << 26)
            | register.encoding()
            | (u64::from(rt) << 5)
            | u64::from(is_read)
    }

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

    #[test]
    fn the_windows_match_the_device_tree() {
        for model in [GicModel::UserspaceV3, GicModel::UserspaceV2] {
            let description = Description {
                ram_size: 2 << 30,
                vcpu_count: MAX_VCPUS,
                gic_model: model,
                boot_arguments: String::new(),
                initrd: None,
                devices: DeviceTable::default(),
            };
            let regions = description.interrupt_controller_regions();
            assert_eq!(regions[0], DISTRIBUTOR_BASE, "{model:?} distributor");
            match model {
                GicModel::UserspaceV3 => {
                    assert_eq!(regions[2], REDISTRIBUTOR_BASE);
                    assert_eq!(
                        regions[3],
                        REDISTRIBUTOR_STRIDE * u64::from(description.vcpu_count)
                    );
                }
                _ => assert_eq!(regions[2], CPU_INTERFACE_BASE),
            }
        }
    }

    #[test]
    fn a_controller_needs_between_one_and_seven_vcpus() {
        assert!(Gic::new(GicHost::KernelUnavailable, true, 0).is_err());
        assert!(Gic::new(GicHost::KernelUnavailable, true, MAX_VCPUS + 1).is_err());
        assert!(Gic::new(GicHost::KernelUnavailable, true, MAX_VCPUS).is_ok());
    }

    #[test]
    fn the_system_register_trap_names_the_cpu_interface_register() {
        let trap = SystemRegisterTrap::decode(syndrome(IccRegister::Iar1El1, 3, true))
            .expect("an IAR1 read");
        assert_eq!(trap.register, IccRegister::Iar1El1);
        assert_eq!(trap.rt, 3);
        assert!(trap.is_read);

        let trap = SystemRegisterTrap::decode(syndrome(IccRegister::Sgi1rEl1, 1, false))
            .expect("an SGI1R write");
        assert_eq!(trap.register, IccRegister::Sgi1rEl1);
        assert!(!trap.is_read);

        assert!(SystemRegisterTrap::decode(0x16 << 26).is_none());
    }

    #[test]
    fn every_trapped_register_encodes_its_own_fields() {
        for register in IccRegister::ALL {
            let trap = SystemRegisterTrap::decode(syndrome(register, 0, true))
                .unwrap_or_else(|| panic!("{register:?} decodes"));
            assert_eq!(trap.register, register);
        }
    }

    /// The `ISS` a trapped access to `op0:op1:CRn:CRm:op2` carries, built
    /// here from the architecture's field layout rather than from the model.
    fn encoded(op0: u8, op1: u8, crn: u8, crm: u8, op2: u8) -> u64 {
        (u64::from(op0) << 20)
            | (u64::from(op2) << 17)
            | (u64::from(op1) << 14)
            | (u64::from(crn) << 10)
            | (u64::from(crm) << 1)
    }

    /// One row of the architectural encoding table: the register, and the
    /// `op0`, `op1`, `CRn`, `CRm` and `op2` `sysreg.h` encodes it with.
    struct ArchitecturalEncoding {
        register: IccRegister,
        fields: (u8, u8, u8, u8, u8),
    }

    #[test]
    fn every_trapped_register_holds_its_architectural_encoding() {
        // `arch/arm64/include/asm/sysreg.h` defines `SYS_ICC_AP1Rn_EL1(n)` as
        // `sys_reg(3, 0, 12, 9, n)`, so `ICC_AP1R0_EL1` is `(3, 0, 12, 9, 0)`
        // and `(3, 0, 12, 12, 2)` is `ICC_HPPIR1_EL1`. Each row restates one
        // line of that header, so a register named against the wrong line
        // fails here rather than passing a round trip through its own field.
        let architectural = [
            ArchitecturalEncoding {
                register: IccRegister::SreEl1,
                fields: (3, 0, 12, 12, 5),
            },
            ArchitecturalEncoding {
                register: IccRegister::CtlrEl1,
                fields: (3, 0, 12, 12, 4),
            },
            ArchitecturalEncoding {
                register: IccRegister::PmrEl1,
                fields: (3, 0, 4, 6, 0),
            },
            ArchitecturalEncoding {
                register: IccRegister::Bpr1El1,
                fields: (3, 0, 12, 12, 3),
            },
            ArchitecturalEncoding {
                register: IccRegister::Ap1r0El1,
                fields: (3, 0, 12, 9, 0),
            },
            ArchitecturalEncoding {
                register: IccRegister::Igrpen1El1,
                fields: (3, 0, 12, 12, 7),
            },
            ArchitecturalEncoding {
                register: IccRegister::Iar1El1,
                fields: (3, 0, 12, 12, 0),
            },
            ArchitecturalEncoding {
                register: IccRegister::Eoir1El1,
                fields: (3, 0, 12, 12, 1),
            },
            ArchitecturalEncoding {
                register: IccRegister::DirEl1,
                fields: (3, 0, 12, 11, 1),
            },
            ArchitecturalEncoding {
                register: IccRegister::RprEl1,
                fields: (3, 0, 12, 11, 3),
            },
            ArchitecturalEncoding {
                register: IccRegister::Sgi1rEl1,
                fields: (3, 0, 12, 11, 5),
            },
        ];
        for row in architectural {
            let register = row.register;
            let fields = row.fields;
            assert_eq!(register.fields(), fields, "{register:?}'s encoding");
            let (op0, op1, crn, crm, op2) = fields;
            let trap = SystemRegisterTrap::decode(
                (EC_SYSTEMREGISTERTRAP << 26) | encoded(op0, op1, crn, crm, op2),
            )
            .unwrap_or_else(|| panic!("{register:?}'s architectural syndrome decodes"));
            assert_eq!(trap.register, register);
        }
        // `ICC_HPPIR1_EL1` is not in the trap set, so its syndrome names no
        // CPU interface register. A model that answered it would serve a
        // guest read from `ICC_AP1R0_EL1`'s field.
        assert!(
            SystemRegisterTrap::decode((EC_SYSTEMREGISTERTRAP << 26) | encoded(3, 0, 12, 12, 2))
                .is_none()
        );
    }

    #[test]
    fn the_distributor_serves_nothing_until_the_guest_enables_it() {
        let mut gic = userspace_v3(1);
        enable_spi(&mut gic, 0, 48);
        gic.assert_line(SpiLine(48));
        // The enable the constructor wrote is the only one that matters here.
        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 48);

        let mut gic = Gic::new(GicHost::KernelUnavailable, true, 1).expect("a GICv3");
        write_system(&mut gic, 0, IccRegister::SreEl1, 1);
        write_system(&mut gic, 0, IccRegister::PmrEl1, 0xf0);
        write_system(&mut gic, 0, IccRegister::Igrpen1El1, 1);
        enable_spi(&mut gic, 0, 48);
        gic.assert_line(SpiLine(48));
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );
        write_u32(&mut gic, 0, DISTRIBUTOR_BASE, CTLR_ENABLE_G1);
        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 48);
    }

    #[test]
    fn the_sre_bit_is_what_opens_the_cpu_interface() {
        let mut gic = Gic::new(GicHost::KernelUnavailable, true, 1).expect("a GICv3");
        write_u32(&mut gic, 0, DISTRIBUTOR_BASE, CTLR_ENABLE_G1);
        write_system(&mut gic, 0, IccRegister::PmrEl1, 0xf0);
        write_system(&mut gic, 0, IccRegister::Igrpen1El1, 1);
        enable_spi(&mut gic, 0, 48);
        gic.assert_line(SpiLine(48));
        assert_eq!(read_system(&mut gic, 0, IccRegister::SreEl1), 0);
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );

        write_system(&mut gic, 0, IccRegister::SreEl1, 1);
        assert_eq!(read_system(&mut gic, 0, IccRegister::SreEl1), 1);
        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 48);
    }

    #[test]
    fn a_completion_lets_the_next_queued_line_through() {
        let mut gic = userspace_v3(1);
        enable_spi(&mut gic, 0, 48);
        enable_spi(&mut gic, 0, 49);
        gic.assert_line(SpiLine(48));
        gic.assert_line(SpiLine(49));

        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 48);
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );
        write_system(&mut gic, 0, IccRegister::Eoir1El1, 48);
        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 49);
    }

    #[test]
    fn the_ap1r0_write_the_kernel_issues_is_served() {
        // `gic_get_pribits()` reads 5 bits from a zero `ICC_CTLR_EL1`, so
        // `gic_cpu_sys_reg_init` writes `ICC_AP1R0_EL1` on every CPU. The
        // syndrome is built from the architectural encoding, not the model's,
        // so a register named against another line falls through here.
        let syndrome = (EC_SYSTEMREGISTERTRAP << 26) | encoded(3, 0, 12, 9, 0);
        let trap = SystemRegisterTrap::decode(syndrome).expect("an AP1R0 write");
        assert_eq!(trap.register, IccRegister::Ap1r0El1);
        assert!(!trap.is_read);

        let mut gic = userspace_v3(1);
        write_system(&mut gic, 0, trap.register, 0xffff_ffff);
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Ap1r0El1),
            u64::from(u32::MAX),
            "the write reached the register the guest named"
        );
        // A guest read of `ICC_HPPIR1_EL1` is not in the trap set, so it is
        // never answered from the AP1R0 field.
        assert!(
            SystemRegisterTrap::decode((EC_SYSTEMREGISTERTRAP << 26) | encoded(3, 0, 12, 12, 2))
                .is_none()
        );
    }

    #[test]
    fn the_eoi_mode_bit_never_reads_back() {
        let mut gic = userspace_v3(1);
        write_system(&mut gic, 0, IccRegister::CtlrEl1, 1 << 1);
        assert_eq!(read_system(&mut gic, 0, IccRegister::CtlrEl1), 0);
        write_system(&mut gic, 0, IccRegister::CtlrEl1, 0xffff_ffff);
        assert_eq!(read_system(&mut gic, 0, IccRegister::CtlrEl1), 0);
    }

    #[test]
    fn a_direct_deactivate_changes_nothing() {
        let mut gic = userspace_v3(1);
        enable_spi(&mut gic, 0, 48);
        enable_spi(&mut gic, 0, 49);
        gic.assert_line(SpiLine(48));
        gic.assert_line(SpiLine(49));
        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 48);

        write_system(&mut gic, 0, IccRegister::DirEl1, 48);
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );

        write_system(&mut gic, 0, IccRegister::Eoir1El1, 48);
        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 49);
    }

    #[test]
    fn an_sgi_reaches_only_the_addressed_vcpu() {
        let mut gic = userspace_v3(2);
        // Aff1..3 zero, target list bit 1, SGI 3.
        write_system(&mut gic, 0, IccRegister::Sgi1rEl1, (3 << 24) | (1 << 1));
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );
        assert_eq!(read_system(&mut gic, 1, IccRegister::Iar1El1), 3);
    }

    #[test]
    fn a_reset_router_leaves_an_spi_on_vcpu_zero() {
        let mut gic = userspace_v3(2);
        enable_spi(&mut gic, 0, 48);
        enable_spi(&mut gic, 1, 48);
        gic.assert_line(SpiLine(48));
        assert_eq!(
            read_system(&mut gic, 1, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );
        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 48);
    }

    #[test]
    fn an_router_write_names_one_vcpu() {
        let mut gic = userspace_v3(2);
        enable_spi(&mut gic, 0, 48);
        enable_spi(&mut gic, 1, 48);
        route_spi(&mut gic, 48, Mpidr::for_index(1).affinity());
        // The entry reads back at the offset the architecture gives SPI 48.
        let entry = gic
            .mmio_read(0, DISTRIBUTOR_BASE + IROUTER_BASE + 48 * 8, 8)
            .expect("an IROUTER read");
        assert_eq!(entry, Mpidr::for_index(1).affinity());
        gic.assert_line(SpiLine(48));
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );
        assert_eq!(read_system(&mut gic, 1, IccRegister::Iar1El1), 48);
    }

    #[test]
    fn an_irm_router_names_the_lowest_vcpu() {
        let mut gic = userspace_v3(2);
        enable_spi(&mut gic, 0, 48);
        enable_spi(&mut gic, 1, 48);
        route_spi(&mut gic, 48, IROUTER_IRM);
        gic.assert_line(SpiLine(48));
        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 48);
    }

    #[test]
    fn a_router_naming_no_vcpu_drops_the_line() {
        let mut gic = userspace_v3(2);
        for vcpu in 0..2 {
            enable_spi(&mut gic, vcpu, 48);
        }
        route_spi(&mut gic, 48, Mpidr::for_index(5).affinity());
        gic.assert_line(SpiLine(48));
        for vcpu in 0..2 {
            assert_eq!(
                read_system(&mut gic, vcpu, IccRegister::Iar1El1),
                u64::from(SPURIOUS)
            );
        }
    }

    #[test]
    fn a_private_line_lands_on_the_named_vcpu() {
        let mut gic = userspace_v3(2);
        enable_private(&mut gic, 1, SpiLine::VIRTUAL_TIMER.0);
        gic.assert_private_line(1, SpiLine::VIRTUAL_TIMER);
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );
        assert_eq!(
            read_system(&mut gic, 1, IccRegister::Iar1El1),
            u64::from(SpiLine::VIRTUAL_TIMER.0)
        );
    }

    #[test]
    fn two_notifications_of_one_line_inject_once_and_answer_twice() {
        let mut gic = userspace_v3(1);
        enable_spi(&mut gic, 0, 48);
        // Two queues of one device notify through the same line while the vCPU
        // is stopped: one pending bit, one wake-up.
        gic.assert_line(SpiLine(48));
        gic.assert_line(SpiLine(48));
        assert_eq!(gic.claim_injection(0), Some(SpiLine(48)));
        assert_eq!(gic.claim_injection(0), None);

        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 48);
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );
        // The guest's own acknowledge clears the line, so no claim is due.
        assert_eq!(gic.claim_injection(0), None);
    }

    #[test]
    fn a_wake_up_covers_every_queue_that_notified() {
        let mut gic = userspace_v3(1);
        enable_spi(&mut gic, 0, 48);
        enable_spi(&mut gic, 0, 49);
        // Two queues notify while the vCPU is stopped: one wake-up covers both.
        gic.assert_line(SpiLine(48));
        gic.assert_line(SpiLine(49));
        assert_eq!(gic.claim_injection(0), Some(SpiLine(48)));
        assert_eq!(gic.claim_injection(0), None);

        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 48);
        // The equal-priority line waits until the first one completes, and the
        // acknowledge of the first reveals the second as still pending.
        assert_eq!(
            read_system(&mut gic, 0, IccRegister::Iar1El1),
            u64::from(SPURIOUS)
        );
        assert_eq!(gic.claim_injection(0), Some(SpiLine(49)));
        write_system(&mut gic, 0, IccRegister::Eoir1El1, 48);
        assert_eq!(read_system(&mut gic, 0, IccRegister::Iar1El1), 49);
        assert_eq!(gic.claim_injection(0), None);
    }

    #[test]
    fn a_line_the_guest_has_not_enabled_waits_for_the_guest() {
        let mut gic = userspace_v3(1);
        gic.assert_line(SpiLine(48));
        assert_eq!(gic.claim_injection(0), None);
        enable_spi(&mut gic, 0, 48);
        assert_eq!(gic.claim_injection(0), Some(SpiLine(48)));
    }

    #[test]
    fn a_notification_after_a_claim_is_claimed_again() {
        let mut gic = userspace_v3(1);
        enable_spi(&mut gic, 0, 48);
        gic.assert_line(SpiLine(48));
        assert_eq!(gic.claim_injection(0), Some(SpiLine(48)));
        // The notification arrives after the claim's mark: the next claim must
        // see it, or the line is lost.
        gic.assert_line(SpiLine(48));
        assert_eq!(gic.claim_injection(0), Some(SpiLine(48)));
    }

    #[test]
    fn a_notification_inside_a_claim_window_is_claimed_by_the_next_run() {
        use std::sync::Arc;

        // One line is asserted, then claimed. The pause below runs inside the
        // claim's read window, after it read the pending bit and before it
        // stores its mark. The notifying thread asserts the same line while
        // that window is open.
        //
        // With the gate the notification blocks on it, so the window closes
        // first and the notification's clear follows the claim's mark: the
        // next claim answers the line. Without the gate the notification's
        // clear lands before the mark, the mark overwrites it, and the next
        // claim answers `None`: the second notification is lost. The pause's
        // wait is a bound, so the gated case spends it and the ungated case
        // returns as soon as the notification is through.
        let mut gic = userspace_v3(1);
        enable_spi(&mut gic, 0, 48);
        gic.assert_line(SpiLine(48));

        let window_open = Arc::new(AtomicBool::new(false));
        let notified = Arc::new(AtomicBool::new(false));
        gic.pause_claims(Box::new({
            let window_open = Arc::clone(&window_open);
            let notified = Arc::clone(&notified);
            move || {
                window_open.store(true, Ordering::SeqCst);
                let deadline = std::time::Instant::now() + std::time::Duration::from_millis(100);
                while !notified.load(Ordering::SeqCst) && std::time::Instant::now() < deadline {
                    std::thread::yield_now();
                }
            }
        }));
        let gic = Arc::new(gic);
        let notifier = {
            let gic = Arc::clone(&gic);
            let window_open = Arc::clone(&window_open);
            let notified = Arc::clone(&notified);
            std::thread::spawn(move || {
                while !window_open.load(Ordering::SeqCst) {
                    std::thread::yield_now();
                }
                gic.assert_line(SpiLine(48));
                notified.store(true, Ordering::SeqCst);
            })
        };

        assert_eq!(gic.claim_injection(0), Some(SpiLine(48)));
        notifier.join().expect("the notifying thread");

        assert_eq!(
            gic.claim_injection(0),
            Some(SpiLine(48)),
            "the line asserted inside the claim's window is claimed by the next run"
        );
        assert_eq!(gic.claim_injection(0), None);
    }

    #[test]
    fn the_gicv2_fallback_acknowledges_through_the_cpu_interface() {
        let mut gic = userspace_v2();
        assert_eq!(gic.model(), GicModel::UserspaceV2);
        // The distributor's target register names CPU 0 for SPI 48.
        write_u32(&mut gic, 0, DISTRIBUTOR_BASE + 0x800 + 48 / 4 * 4, 1);
        enable_spi(&mut gic, 0, 48);
        gic.assert_line(SpiLine(48));

        let acknowledged = gic
            .mmio_read(0, CPU_INTERFACE_BASE + 0x0c, 4)
            .expect("an INTACK read");
        assert_eq!(acknowledged, 48);
        gic.mmio_write(0, CPU_INTERFACE_BASE + 0x10, 4, acknowledged)
            .expect("an EOI write");
        assert_eq!(
            gic.mmio_read(0, CPU_INTERFACE_BASE + 0x0c, 4)
                .expect("an INTACK read"),
            u64::from(SPURIOUS)
        );
    }

    #[test]
    fn the_gicv2_target_register_routes_an_spi() {
        let mut gic = Gic::new(GicHost::KernelUnavailable, false, 2).expect("a GICv2");
        write_u32(&mut gic, 0, DISTRIBUTOR_BASE, CTLR_ENABLE_G1);
        for vcpu in 0..2 {
            write_u32(&mut gic, vcpu, CPU_INTERFACE_BASE, GICC_CTLR_ENABLE);
            write_u32(&mut gic, vcpu, CPU_INTERFACE_BASE + 0x04, 0xf0);
        }
        write_u32(&mut gic, 0, DISTRIBUTOR_BASE + 0x800 + 48 / 4 * 4, 0b10);
        assert_eq!(
            gic.mmio_read(0, DISTRIBUTOR_BASE + 0x800 + 48 / 4 * 4, 4)
                .expect("a TARGETSR read"),
            0b10
        );
        enable_spi(&mut gic, 0, 48);
        gic.assert_line(SpiLine(48));

        assert_eq!(
            gic.mmio_read(0, CPU_INTERFACE_BASE + 0x0c, 4)
                .expect("an INTACK read"),
            u64::from(SPURIOUS)
        );
        assert_eq!(
            gic.mmio_read(1, CPU_INTERFACE_BASE + 0x0c, 4)
                .expect("an INTACK read"),
            48
        );
    }

    #[test]
    fn the_gicv2_target_vector_covers_every_implemented_intid() {
        // INTID 1020 is the last implemented line, and its `GICD_ITARGETSR`
        // byte is the distributor target vector's last entry. A vector sized
        // `IMPLEMENTED_COUNT / 4` stops at INTID 1019, so the guest's byte
        // write to `GICD_ISPENDR` at 0x27f indexes one past its end.
        let mut gic = Gic::new(GicHost::KernelUnavailable, false, 1).expect("a GICv2");
        write_u32(&mut gic, 0, DISTRIBUTOR_BASE, CTLR_ENABLE_G1);
        write_u32(&mut gic, 0, CPU_INTERFACE_BASE, GICC_CTLR_ENABLE);
        write_u32(&mut gic, 0, CPU_INTERFACE_BASE + 0x04, 0xf0);
        let last_intid = IMPLEMENTED_COUNT - 1;
        let target_word = DISTRIBUTOR_BASE + 0x0800 + (last_intid / 4) as u64 * 4;
        write_u32(&mut gic, 0, target_word, 0b1);
        enable_spi(&mut gic, 0, last_intid as u32);
        // Offset 0x27f is the pending byte holding INTIDs 1016..=1023; bit 4
        // is INTID 1020.
        gic.mmio_write(0, DISTRIBUTOR_BASE + 0x27f, 1, 0x10)
            .expect("an in-window ISPENDR byte");
        assert_eq!(
            gic.mmio_read(0, DISTRIBUTOR_BASE + 0x27f, 1)
                .expect("an ISPENDR read"),
            0x10
        );
        assert_eq!(
            gic.mmio_read(0, CPU_INTERFACE_BASE + 0x0c, 4)
                .expect("an INTACK read"),
            last_intid as u64
        );
        assert_eq!(
            gic.distributor.target.len(),
            IMPLEMENTED_COUNT.div_ceil(4),
            "one target byte per implemented INTID, rounded up to words"
        );

        // Every byte of the distributor window is a register the guest may
        // write at any accepted width, so a sweep at each width must answer
        // rather than panic. A width-1 write covers offset 0x27f itself, and
        // the wider writes ending there cover 0x27e, 0x27c and 0x278.
        let mut gic = Gic::new(GicHost::KernelUnavailable, false, 1).expect("a GICv2");
        for width in [1usize, 2, 4, 8] {
            for offset in (0..DISTRIBUTOR_SIZE_V2 as usize).step_by(width) {
                let address = DISTRIBUTOR_BASE + offset as u64;
                gic.mmio_write(0, address, width, u64::MAX)
                    .unwrap_or_else(|error| panic!("a {width}-byte write at {offset:#x}: {error}"));
                gic.mmio_read(0, address, width)
                    .unwrap_or_else(|error| panic!("a {width}-byte read at {offset:#x}: {error}"));
            }
        }
    }

    #[test]
    fn the_gicv2_cpu_interface_keeps_its_eoi_mode_clear() {
        let mut gic = userspace_v2();
        gic.mmio_write(0, CPU_INTERFACE_BASE, 4, u64::from(GICC_CTLR_EOIMODE_NS))
            .expect("a CTLR write");
        let ctlr = gic
            .mmio_read(0, CPU_INTERFACE_BASE, 4)
            .expect("a CTLR read");
        assert_eq!(ctlr & u64::from(GICC_CTLR_EOIMODE_NS), 0);
    }

    #[test]
    fn an_access_outside_every_window_is_unmapped() {
        let mut gic = userspace_v3(1);
        assert_eq!(gic.mmio_read(0, 0x1000_0000, 4), Err(MmioError::Unmapped));
        assert_eq!(
            gic.mmio_write(0, DISTRIBUTOR_BASE, 3, 0),
            Err(MmioError::Width {
                offset: DISTRIBUTOR_BASE,
                width: 3
            })
        );
    }

    #[test]
    fn the_kernel_controller_owns_no_window() {
        let mut gic = Gic::new(GicHost::KernelAvailable, true, 1).expect("a kernel GICv3");
        assert_eq!(gic.model(), GicModel::KernelV3);
        assert_eq!(
            gic.mmio_read(0, DISTRIBUTOR_BASE, 4),
            Err(MmioError::Unmapped)
        );
    }

    #[test]
    fn the_redistributor_reports_its_own_affinity() {
        let mut gic = userspace_v3(2);
        let address = REDISTRIBUTOR_BASE + REDISTRIBUTOR_STRIDE;
        let typer = gic.mmio_read(1, address + 0x08, 8).expect("a TYPER read");
        assert_eq!(typer >> 32, Mpidr::for_index(1).affinity());
        assert_eq!(typer & (1 << 4), 1 << 4);

        let pidr2 = gic.mmio_read(1, address + 0xffe8, 4).expect("a PIDR2 read");
        assert_eq!(pidr2, u64::from(PIDR2_GICV3));
    }

    #[test]
    fn the_redistributor_wakes_when_the_guest_clears_processor_sleep() {
        let mut gic = Gic::new(GicHost::KernelUnavailable, true, 1).expect("a GICv3");
        let waker = gic
            .mmio_read(0, REDISTRIBUTOR_BASE + 0x14, 4)
            .expect("a WAKER read");
        assert_eq!(
            waker & u64::from(WAKER_CHILDREN_ASLEEP),
            u64::from(WAKER_CHILDREN_ASLEEP)
        );
        gic.mmio_write(0, REDISTRIBUTOR_BASE + 0x14, 4, 0)
            .expect("a WAKER write");
        let waker = gic
            .mmio_read(0, REDISTRIBUTOR_BASE + 0x14, 4)
            .expect("a WAKER read");
        assert_eq!(waker & u64::from(WAKER_CHILDREN_ASLEEP), 0);
    }

    fn tree_device(name: &str, base: u64, interrupt: u32) -> Node {
        Node::virtio_mmio(name, MmioWindow { base, interrupt }, 256)
    }

    #[test]
    fn every_device_line_the_tree_names_reaches_its_router_entry() {
        let description = Description {
            ram_size: 2 << 30,
            vcpu_count: 1,
            gic_model: GicModel::UserspaceV3,
            boot_arguments: String::new(),
            initrd: None,
            devices: DeviceTable::new(vec![tree_device("block", 0x0a00_0000, 48)])
                .expect("one device"),
        };
        let mut gic = userspace_v3(1);
        for node in description.devices.nodes() {
            // The tree writes `interrupts = <0 INTID-32 4>`, so the cell is the
            // SPI index, and the model's `SpiLine` holds the raw INTID.
            let spi_index = node.window.interrupt - FIRST_SPI;
            enable_spi(&mut gic, 0, spi_index + FIRST_SPI);
            gic.assert_line(SpiLine(node.window.interrupt));
            assert_eq!(
                read_system(&mut gic, 0, IccRegister::Iar1El1),
                u64::from(node.window.interrupt)
            );
        }
    }
}
