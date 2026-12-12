// SPDX-License-Identifier: GPL-2.0-or-later
//! The run loop: one carrier thread per vCPU, and the threads beside them.
//!
//! A run starts one carrier per vCPU. Each carrier creates its own vCPU, runs
//! its exit loop and drops the vCPU on the same thread, and a carrier that was
//! not booted waits for `PSCI_CPU_ON` before its first run. Beside the carriers
//! the run keeps a completion pump for the block devices and, on a host that
//! has one, a receiver for the network providers' readiness descriptors.
//!
//! The first end reason a carrier reports ends every other carrier, and the run
//! joins them all. A stop request reaches a vCPU inside `hv_vcpu_run` through
//! the identifiers its carrier published, and wakes a parked one at once.
//!
//! The thread beside the receivers watches each call descriptor of the
//! vhost-user front end on the same event queue. One readiness there sets the
//! target vCPU's pending bit and wakes it by its state, which is what
//! [`CallWatch`] does.

use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex, PoisonError, mpsc};
use std::time::Duration;

use hvf_sys::event::{EventQueue, Filter, Ready, Watch};
use hvf_sys::hv::{Gic as KernelGic, GicConfig};
use hvf_sys::{GuestRamRegion, InterruptType, Register, Vcpu, VcpuExit};

use crate::exit::{
    ExitAction, ExitClass, ExitFault, ExitHandler, System, WakeTarget, data_abort_has_syndrome,
    data_abort_is_cache_maintenance, data_abort_is_write, data_abort_register, data_abort_width,
};
use crate::fdt;
use crate::gic::{Gic, GicHost, GicModel, GicRegisterHost, MmioError, SpiLine};
use crate::loader::EntryRegisters;
use crate::machine::{RunEnd, Shared, StartRequest, StopSignal};
use crate::vhost_user::{CALL_NOTIFICATION_SIZE, drain_notifications};
use crate::vtimer::{Park, TimerDelivery, TimerLine, UNARMED_TIMER_PARK};
use crate::{Error, Result};

/// How long the completion pump waits for a report before it re-checks whether
/// the run still needs it.
const COMPLETION_PUMP_WAIT: Duration = Duration::from_millis(250);

/// How long the network receiver rests after a readiness it could not turn into
/// frames.
///
/// The provider's descriptor is level-triggered: one byte per queued frame
/// keeps it readable, and a device the driver has not started or has posted no
/// buffer to would stay readable without a frame. The rest keeps that state
/// from spinning the thread, at a cost of at most this delay on the next frame.
const NET_IDLE_BACKOFF: Duration = Duration::from_millis(10);

/// Installs the in-kernel GICv3 when the host carries `hv_gic_create`, and
/// answers which controller serves when it does not.
///
/// The call must run after `hv_vm_create` and before the first
/// `hv_vcpu_create`, which is why it is here and not in a carrier. A host
/// without the call gets the userspace model, decided by the answer rather
/// than by an SDK version.
pub(crate) fn kernel_gic() -> Result<(Option<Arc<KernelGic>>, GicHost)> {
    let mut config = match GicConfig::create() {
        Ok(config) => config,
        Err(error) if error.is_unsupported() => return Ok((None, GicHost::KernelUnavailable)),
        Err(error) => return Err(Error::Hypervisor(error)),
    };
    config
        .set_distributor_base(fdt::GICV3_DISTRIBUTOR_BASE)
        .map_err(Error::Hypervisor)?;
    config
        .set_redistributor_base(fdt::GICV3_REDISTRIBUTOR_BASE)
        .map_err(Error::Hypervisor)?;
    match KernelGic::create(config) {
        Ok(gic) => Ok((Some(Arc::new(gic)), GicHost::KernelAvailable)),
        Err(error) if error.is_unsupported() => Ok((None, GicHost::KernelUnavailable)),
        Err(error) => Err(Error::Hypervisor(error)),
    }
}

/// Records `end` as the run's end, ends every carrier that has not returned,
/// and keeps the first reason reported.
fn end_with(shared: &Shared, end: RunEnd) {
    let mut slot = shared.end.lock().unwrap_or_else(PoisonError::into_inner);
    slot.get_or_insert(end);
    drop(slot);
    shared.stopping.request();
    shared.ids.request_exit();
}

/// Drains the block devices' completion reports for as long as the run needs
/// them, and raises the line of each window whose used-ring entries are
/// readable.
///
/// The worker publishes its entries and reports without waiting for a reader,
/// so this is the production consumer of every report: a report the guest has
/// not acknowledged raises the line, and one that arrives after an
/// acknowledgement raises it again. The pump waits for a report, re-checks the
/// run between waits, and returns once every carrier has returned or the run is
/// ending.
pub(crate) fn completion_pump(shared: &Shared, wakes: &mpsc::Receiver<()>, carriers: usize) {
    loop {
        if shared.stopping.is_requested() || shared.ended() || shared.join.all_finished(carriers) {
            return;
        }
        let _ = wakes.recv_timeout(COMPLETION_PUMP_WAIT);
        let raised = {
            let mut devices = shared
                .devices
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            devices.pump_completions()
        };
        for device in raised {
            if notify_device(shared, device).is_err() {
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
}

/// The call descriptors the watch thread holds, with the vCPU each one wakes.
///
/// The front end creates one queue per device queue, and the machine routes a
/// device's queue to a vCPU. This holds that routing, reads a descriptor's
/// notifications and hands each one to the exit handler, which records it
/// against the target and calls back through [`WakeTarget`] to wake it.
///
/// The run that starts the thread owns this type; until the machine hands it
/// the front end's call descriptors it is reached only by the tests.
#[allow(dead_code)]
pub(crate) struct CallReaders {
    readers: Vec<CallReader>,
}

/// One call descriptor and the vCPU its notifications wake.
#[allow(dead_code)]
struct CallReader {
    index: u32,
    stream: UnixStream,
    calls: [u8; CALL_NOTIFICATION_SIZE],
    calls_read: usize,
}

#[allow(dead_code)]
impl CallReader {
    fn new(index: u32, stream: UnixStream) -> Self {
        CallReader {
            index,
            stream,
            calls: [0; CALL_NOTIFICATION_SIZE],
            calls_read: 0,
        }
    }

    /// The descriptor the event queue watches.
    fn fd(&self) -> i32 {
        self.stream.as_raw_fd()
    }

    /// Reads every notification the server has written, and reports how many
    /// whole ones it found.
    fn drain(&mut self) -> std::io::Result<usize> {
        drain_notifications(&self.stream, &mut self.calls, &mut self.calls_read)
    }
}

#[allow(dead_code)]
impl CallReaders {
    /// The readers for the `(vCPU index, call descriptor)` pairs the front end
    /// handed over.
    pub(crate) fn new(calls: Vec<(u32, UnixStream)>) -> Self {
        CallReaders {
            readers: calls
                .into_iter()
                .map(|(index, stream)| CallReader::new(index, stream))
                .collect(),
        }
    }

    /// The descriptors to watch, one per call reader.
    pub(crate) fn descriptors(&self) -> Vec<i32> {
        self.readers.iter().map(CallReader::fd).collect()
    }

    /// Serves one ready descriptor: reads its notifications and, when it
    /// found one, records a line for the target vCPU and wakes it.
    ///
    /// A readiness for a descriptor with nothing left to read serves nothing:
    /// the bytes were already counted by an earlier readiness, so a call is
    /// never signalled twice. The answer is the number of notifications the
    /// readiness delivered.
    pub(crate) fn serve_ready<C: WakeTarget>(
        &mut self,
        fd: i32,
        handler: &Mutex<ExitHandler>,
        target: &mut C,
    ) -> Result<usize> {
        let Some(reader) = self.readers.iter_mut().find(|reader| reader.fd() == fd) else {
            return Ok(0);
        };
        let index = reader.index;
        let notifications = reader.drain().map_err(Error::Io)?;
        if notifications > 0 {
            handler
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .serve(index, target)?;
        }
        Ok(notifications)
    }
}

/// The thread that watches the call descriptors on the run's event queue.
///
/// One OS thread blocks in [`EventQueue::wait`] on every call descriptor, so a
/// device's notification reaches the vCPU that serves its queue without the
/// device waiting on the run loop. A readiness serves the descriptor it names
/// through [`CallReaders::serve_ready`]; a timeout carries the pump's bound so
/// a stop request is seen even when no device notifies.
///
/// The run starts this thread once the machine carries the front end's call
/// descriptors; until then it is reached only by the tests.
#[allow(dead_code)]
pub(crate) struct CallWatch {
    queue: EventQueue,
    readers: CallReaders,
}

#[allow(dead_code)]
impl CallWatch {
    /// The watch for the call descriptors, or `None` on a host whose event
    /// queue is unavailable.
    pub(crate) fn new(calls: Vec<(u32, UnixStream)>) -> Option<Self> {
        let queue = EventQueue::new().ok()?;
        let readers = CallReaders::new(calls);
        for fd in readers.descriptors() {
            let watch = Watch {
                fd,
                filter: Filter::Read,
            };
            if queue.add(watch).is_err() {
                return None;
            }
        }
        Some(CallWatch { queue, readers })
    }

    /// Serves the descriptors the queue reported ready, as
    /// [`CallReaders::serve_ready`] does for one.
    pub(crate) fn serve_ready<C: WakeTarget>(
        &mut self,
        ready: &[Ready],
        handler: &Mutex<ExitHandler>,
        target: &mut C,
    ) -> Result<()> {
        for event in ready {
            self.readers.serve_ready(event.fd, handler, target)?;
        }
        Ok(())
    }

    /// Watches the call descriptors until the run ends.
    pub(crate) fn watch<C: WakeTarget>(
        &mut self,
        shared: &Shared,
        carriers: usize,
        target: &mut C,
    ) -> Result<()> {
        let mut ready = vec![
            Ready {
                fd: 0,
                filter: Filter::Read
            };
            self.readers.descriptors().len()
        ];
        loop {
            if shared.stopping.is_requested()
                || shared.ended()
                || shared.join.all_finished(carriers)
            {
                return Ok(());
            }
            match self.queue.wait(&mut ready, Some(COMPLETION_PUMP_WAIT)) {
                Ok(0) => continue,
                Ok(count) => self.serve_ready(&ready[..count], &shared.handler, target)?,
                Err(error) => return Err(Error::Hypervisor(error)),
            }
        }
    }
}

/// The network receiver's wait, unchanged from its own thread.
///
/// The wait carries the pump's timeout so a stop request is seen even when the
/// provider has no frame. A readiness that delivers no frame rests for
/// [`NET_IDLE_BACKOFF`], because the level-triggered descriptor stays readable
/// until the frame that queued it is read. That sleep is unexercised on a host
/// without an event queue: `receive_events` leaves before the loop when
/// `hvf_sys::event::EventQueue::new` answers unsupported, so only
/// [`receive_backoff`]'s own test covers the decision. A host that cannot build
/// the queue or watch a descriptor leaves the thread at once; its devices then
/// serve only the notifications the guest posts.
pub(crate) fn receive_events(shared: &Shared, descriptors: Vec<i32>, carriers: usize) {
    let queue = match hvf_sys::event::EventQueue::new() {
        Ok(queue) => queue,
        Err(_) => return,
    };
    for fd in &descriptors {
        let watch = hvf_sys::event::Watch {
            fd: *fd,
            filter: hvf_sys::event::Filter::Read,
        };
        if queue.add(watch).is_err() {
            return;
        }
    }
    let mut ready = vec![
        hvf_sys::event::Ready {
            fd: 0,
            filter: hvf_sys::event::Filter::Read
        };
        descriptors.len()
    ];
    loop {
        if shared.stopping.is_requested() || shared.ended() || shared.join.all_finished(carriers) {
            return;
        }
        match queue.wait(&mut ready, Some(COMPLETION_PUMP_WAIT)) {
            Ok(0) => continue,
            Ok(_) => {}
            Err(_) => return,
        }
        let received = {
            let mut devices = shared
                .devices
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            devices.receive()
        };
        match received {
            Ok(served) => {
                if let Some(backoff) = receive_backoff(served) {
                    std::thread::sleep(backoff);
                }
            }
            Err(_) => {
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
}

/// The rest the receiver takes after a readiness that delivered `served`
/// frames: one backoff when it delivered none, none when it made progress.
fn receive_backoff(served: usize) -> Option<Duration> {
    (served == 0).then_some(NET_IDLE_BACKOFF)
}

/// One carrier thread's run loop.
///
/// The thread creates the vCPU itself, writes the boot protocol's registers on
/// the machine's first vCPU, publishes the identifier a stop request reaches it
/// by, runs the loop and drops the vCPU before it returns.
pub(crate) fn carrier(index: u32, entries: EntryRegisters, shared: &Shared) {
    let mut vcpu = match shared.vm.create_vcpu(index) {
        Ok(vcpu) => vcpu,
        Err(_) => {
            end_with(shared, RunEnd::Failed);
            shared.carrier_finished();
            return;
        }
    };
    if index == 0 && !write_entry_registers(&vcpu, entries) {
        end_with(shared, RunEnd::Failed);
        shared.carrier_finished();
        return;
    }
    shared.ids.publish(index, vcpu.id());
    run_carrier(index, &mut vcpu, shared);
    shared.ids.retract(index);
    shared.carrier_finished();
    drop(vcpu);
}

/// Writes the registers the boot protocol sets on the machine's first vCPU.
fn write_entry_registers(vcpu: &Vcpu, entries: EntryRegisters) -> bool {
    [
        (Register::Pc, entries.pc),
        (Register::X(0), entries.x0),
        (Register::X(1), entries.x1),
        (Register::X(2), entries.x2),
        (Register::X(3), entries.x3),
        (Register::Pstate, entries.pstate),
    ]
    .iter()
    .all(|(register, value)| vcpu.set_register(*register, *value).is_ok())
}

/// The exit loop of one carrier, from its first entry to its return.
///
/// A vCPU the machine did not boot runs only after `PSCI_CPU_ON` starts it, and
/// returns to that wait after `PSCI_CPU_OFF` powers it down.
fn run_carrier(index: u32, vcpu: &mut Vcpu, shared: &Shared) {
    let model = shared.model();
    let userspace = model != GicModel::KernelV3;
    let mut delivery = TimerDelivery::new();
    let mut started = index == 0;
    loop {
        if shared.stopping.is_requested() || shared.ended() {
            return;
        }
        if !started {
            park_until_started(index, vcpu, shared);
            if shared.stopping.is_requested() || shared.ended() {
                return;
            }
            match shared.take_start(index) {
                Some(start) => {
                    let written = vcpu.set_register(Register::Pc, start.entry).is_ok()
                        && vcpu.set_register(Register::X(0), start.context_id).is_ok();
                    if !written {
                        end_with(shared, RunEnd::Failed);
                        return;
                    }
                    started = true;
                }
                None => continue,
            }
        }
        if userspace {
            // One claim covers every queue that asserted before it; a line
            // asserted after the claim clears the record again and is
            // delivered on the next run.
            let line = shared
                .gic
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .claim_injection(index);
            let waiting = shared
                .handler
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .enter(index);
            if waiting || line.is_some() {
                if let Some(line) = line {
                    if inject(vcpu, shared, model, line).is_err() {
                        record_exit(index, shared);
                        end_with(shared, RunEnd::Failed);
                        return;
                    }
                }
            }
            if delivery.ensure_masked(vcpu).is_err() {
                record_exit(index, shared);
                end_with(shared, RunEnd::Failed);
                return;
            }
        } else {
            shared
                .handler
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .enter(index);
        }
        if vcpu.run().is_err() {
            record_exit(index, shared);
            end_with(shared, RunEnd::Failed);
            return;
        }
        let exit = vcpu.exit();
        record_exit(index, shared);
        let class = ExitClass::of(&exit);
        if class == ExitClass::Canceled {
            continue;
        }
        if userspace && class == ExitClass::DataAbort {
            match serve_gic_window(index, vcpu, shared) {
                GicAccess::Served => continue,
                GicAccess::Unmapped => {}
                GicAccess::Failed => {
                    end_with(shared, RunEnd::Failed);
                    return;
                }
            }
        }
        if userspace {
            let line = TimerLineFor {
                gic: &shared.gic,
                kernel_gic: shared.kernel_gic.as_deref(),
                index,
            };
            if delivery
                .on_exit(class == ExitClass::VirtualTimer, vcpu, vcpu, &line)
                .is_err()
            {
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
        match handle_exit(index, vcpu, shared, &exit) {
            Ok(ExitAction::Resume) => {}
            Ok(ExitAction::Park { wait }) => park(index, vcpu, shared, fallback(wait)),
            Ok(ExitAction::Off) => started = false,
            Ok(ExitAction::Notify { device }) => {
                if notify_device(shared, device).is_err() {
                    end_with(shared, RunEnd::Failed);
                    return;
                }
            }
            Ok(ExitAction::Lower { device }) => {
                if lower_device(shared, device).is_err() {
                    end_with(shared, RunEnd::Failed);
                    return;
                }
            }
            Ok(ExitAction::Start {
                mpidr,
                entry,
                context_id,
            }) => {
                let target = (mpidr & 0xff) as u32;
                if target >= shared.vcpu_count() {
                    end_with(shared, RunEnd::Failed);
                    return;
                }
                shared.set_start(target, StartRequest { entry, context_id });
                let _ = shared.timer.wake_all();
            }
            Ok(ExitAction::End(end)) => {
                end_with(shared, end);
                return;
            }
            Err(_) => {
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
}

/// Records that the vCPU of carrier `index` has returned from its run.
fn record_exit(index: u32, shared: &Shared) {
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .exited(index);
}

/// Carries out the exit vCPU `index` returned with, against the machine state.
///
/// Every lock is taken in one order, `handler` then `psci`, `devices` and
/// `gic`, and no other path takes two of them, so no carrier can deadlock
/// against another.
fn handle_exit(
    index: u32,
    vcpu: &mut Vcpu,
    shared: &Shared,
    exit: &VcpuExit,
) -> std::result::Result<ExitAction, ExitFault> {
    let handler = shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    let mut psci = shared.psci.lock().unwrap_or_else(PoisonError::into_inner);
    let mut devices = shared
        .devices
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    let mut gic = shared.gic.lock().unwrap_or_else(PoisonError::into_inner);
    let mut host = GicRegisterHost::new(&mut gic, index);
    let mut system = System::new(&mut psci, &mut devices, &mut host);
    handler.handle(index, exit, vcpu, &mut system)
}

/// Whether a line is recorded for the vCPU at `index`, which is the second
/// reason a park ends.
///
/// The GIC lock is taken under the timer's condition mutex, and no path takes
/// the two in the other order, so a notification that asserts the line before
/// it broadcasts is visible to the predicate the broadcast re-runs.
fn line_waiting(gic: &Mutex<Gic>, index: u32) -> bool {
    gic.lock()
        .unwrap_or_else(PoisonError::into_inner)
        .deliverable(index)
}

/// Whether a park's wait may end: the run ended, a stop was requested, or a
/// line is recorded for the vCPU.
///
/// This is the predicate `park` installs on the timer; a test drives it with a
/// masked timer, because `park` itself needs a live `Vcpu` as the timer
/// source.
fn wake_requested(stopping: &StopSignal, ended: bool, gic: &Mutex<Gic>, index: u32) -> bool {
    ended || stopping.is_requested() || line_waiting(gic, index)
}

/// Parks a vCPU for the wait its exit handler decided, and wakes it again.
///
/// A host whose timer registers cannot be read cannot block on them; the wait
/// then falls back to the bound the handler computed, so the loop stays
/// responsive to a line and to a stop request without spinning.
fn park(index: u32, vcpu: &mut Vcpu, shared: &Shared, fallback: Duration) {
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .park(index);
    if !shared.stopping.is_requested() && !shared.ended() {
        // A device notification records a pending line before it broadcasts,
        // so the predicate answers that line too and the broadcast ends the
        // wait. A stop request is the other reason to leave the park.
        let ready = || wake_requested(&shared.stopping, shared.ended(), &shared.gic, index);
        let waited = shared.timer.wait(&*vcpu, &ready);
        match waited {
            Ok(_) => {}
            Err(error) if error.is_unsupported() => std::thread::sleep(fallback),
            Err(_) => {
                shared
                    .handler
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .wake(index);
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .wake(index);
}

/// Parks a vCPU that has not been started, until `PSCI_CPU_ON` names it or the
/// run ends.
fn park_until_started(index: u32, vcpu: &Vcpu, shared: &Shared) {
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .park(index);
    if !shared.stopping.is_requested() && !shared.ended() && !shared.start_requested(index) {
        let waited = shared.timer.wait(vcpu, &|| {
            shared.stopping.is_requested() || shared.ended() || shared.start_requested(index)
        });
        match waited {
            Ok(_) => {}
            Err(error) if error.is_unsupported() => {
                std::thread::sleep(fallback(Park::Bounded(UNARMED_TIMER_PARK)))
            }
            Err(_) => {
                shared
                    .handler
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .wake(index);
                end_with(shared, RunEnd::Failed);
                return;
            }
        }
    }
    shared
        .handler
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .wake(index);
}

/// How long a park waits when the host's timer registers cannot be read.
fn fallback(wait: Park) -> Duration {
    match wait {
        Park::Wait(duration) | Park::Bounded(duration) => duration,
        Park::Spin(_) => Duration::from_micros(50),
        Park::Indefinite => UNARMED_TIMER_PARK,
    }
}

/// How a data abort against the interrupt controller's window was answered.
enum GicAccess {
    /// The controller window covered the access and the guest resumes.
    Served,
    /// The address is outside every window of this model.
    Unmapped,
    /// The access could not be carried out.
    Failed,
}

/// Serves a data abort inside the interrupt controller's own window.
///
/// The controller's windows are the monitor's own, so they are decoded before
/// the device windows see the same data abort.
fn serve_gic_window(index: u32, vcpu: &mut Vcpu, shared: &Shared) -> GicAccess {
    let exit = vcpu.exit();
    let syndrome = exit.exception.syndrome;
    if !data_abort_has_syndrome(syndrome) || data_abort_is_cache_maintenance(syndrome) {
        return GicAccess::Unmapped;
    }
    let address = exit.exception.physical_address;
    let width = data_abort_width(syndrome);
    let target = data_abort_register(syndrome);
    let mut gic = shared.gic.lock().unwrap_or_else(PoisonError::into_inner);
    let read = if data_abort_is_write(syndrome) {
        let value = if target == 31 {
            0
        } else {
            match vcpu.get_register(Register::X(target)) {
                Ok(value) => value,
                Err(_) => return GicAccess::Failed,
            }
        };
        match gic.mmio_write(index, address, width, value) {
            Ok(()) => None,
            Err(MmioError::Unmapped) | Err(MmioError::Width { .. }) => return GicAccess::Unmapped,
            Err(MmioError::NoSuchVcpu(_)) => return GicAccess::Failed,
        }
    } else {
        match gic.mmio_read(index, address, width) {
            Ok(value) => Some(value),
            Err(MmioError::Unmapped) | Err(MmioError::Width { .. }) => return GicAccess::Unmapped,
            Err(MmioError::NoSuchVcpu(_)) => return GicAccess::Failed,
        }
    };
    drop(gic);
    if let Some(value) = read {
        if target != 31 && vcpu.set_register(Register::X(target), value).is_err() {
            return GicAccess::Failed;
        }
    }
    let pc = match vcpu.get_register(Register::Pc) {
        Ok(pc) => pc,
        Err(_) => return GicAccess::Failed,
    };
    if vcpu.set_register(Register::Pc, pc.wrapping_add(4)).is_err() {
        return GicAccess::Failed;
    }
    GicAccess::Served
}

/// Delivers one line to the vCPU before its run: an SPI through the in-kernel
/// controller, or the virtual interrupt bit of the userspace model.
///
/// The caller claimed the line with [`Gic::claim_injection`], so a
/// notification that arrives from here on is recorded again and injected on
/// the next run rather than folded into this one.
fn inject(
    vcpu: &Vcpu,
    shared: &Shared,
    model: GicModel,
    line: SpiLine,
) -> std::result::Result<(), ()> {
    match model {
        GicModel::KernelV3 => {
            let kernel = shared.kernel_gic.as_deref().ok_or(())?;
            kernel.set_spi(line.0, true).map_err(|_| ())
        }
        GicModel::UserspaceV3 | GicModel::UserspaceV2 => vcpu
            .set_pending_interrupt(InterruptType::Irq)
            .map_err(|_| ()),
    }
}

/// Delivers a device's used-ring notification as the SPI its window states.
///
/// The in-kernel controller raises the line itself; the userspace model
/// records it in the redistributor's pending set and wakes every carrier, so
/// the vCPU the line is routed to claims it before its next run. One
/// assertion covers every queue of the device that notified since the last
/// run, which is what J4 asks for.
fn notify_device(shared: &Shared, device: usize) -> std::result::Result<(), ()> {
    let line = device_line(device);
    match shared.kernel_gic.as_deref() {
        Some(kernel) => kernel.set_spi(line.0, true).map_err(|_| ()),
        None => {
            shared
                .gic
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .assert_line(line);
            // A parked carrier must re-check its claim, and one inside
            // `hv_vcpu_run` must leave so the loop reaches the claim at all.
            let _ = shared.timer.wake_all();
            shared.ids.request_exit();
            Ok(())
        }
    }
}

/// Lowers a device's line once the guest has handled the last status bit it
/// raised.
fn lower_device(shared: &Shared, device: usize) -> std::result::Result<(), ()> {
    let line = device_line(device);
    match shared.kernel_gic.as_deref() {
        Some(kernel) => kernel.set_spi(line.0, false).map_err(|_| ()),
        None => {
            shared
                .gic
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .deassert_line(line);
            Ok(())
        }
    }
}

/// The SPI the machine's device table gives the device at `device`.
///
/// The table numbers devices in window order and starts their interrupts at
/// [`fdt::FIRST_SPI`], so the nth device's line is `FIRST_SPI + n`. The same
/// number must be the `interrupt` of that device's window in the tree, which
/// is what the guest programs into its distributor.
pub(crate) fn device_line(device: usize) -> SpiLine {
    SpiLine(fdt::FIRST_SPI + device as u32)
}

/// The virtual timer's line as the controller the run installed takes it.
struct TimerLineFor<'a> {
    gic: &'a Mutex<Gic>,
    kernel_gic: Option<&'a KernelGic>,
    index: u32,
}

impl TimerLine for TimerLineFor<'_> {
    fn set_timer_line(&self, asserted: bool) -> Result<()> {
        match self.kernel_gic {
            Some(kernel) => kernel
                .set_spi(SpiLine::VIRTUAL_TIMER.0, asserted)
                .map_err(Error::Hypervisor),
            None => {
                let gic = self.gic.lock().unwrap_or_else(PoisonError::into_inner);
                if asserted {
                    gic.assert_private_line(self.index, SpiLine::VIRTUAL_TIMER);
                } else {
                    gic.deassert_private_line(self.index, SpiLine::VIRTUAL_TIMER);
                }
                Ok(())
            }
        }
    }
}

/// Maps each region through `map`, one call per region.
///
/// A guest with several discontiguous regions needs one call each, and every
/// region of the set-memory-table command goes through the same path, so the
/// two ranges a caller compares are the ones the hypervisor was given.
pub(crate) fn map_regions<F>(regions: &[GuestRamRegion], mut map: F) -> Result<()>
where
    F: FnMut(GuestRamRegion) -> Result<()>,
{
    for region in regions {
        map(*region)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::io::Write;
    use std::sync::{Arc, Mutex, PoisonError};
    use std::time::{Duration, Instant};

    use hvf_sys::HvError;
    use hvf_sys::{GuestRamRegion, MemoryFlags};

    use super::*;
    use crate::fdt::{self, DeviceTable, Node};
    use crate::gic::{self, Gic, GicHost, SpiLine};
    use crate::machine::StopSignal;
    use crate::vtimer::{CNTV_CTL_IMASK, TimerRegisters, TimerSource, VirtualTimer, Wake};
    #[test]
    fn each_contiguous_region_reaches_the_mapping_call_once() {
        // The mapping call is the closure below. Counting the regions it
        // receives says nothing about `hv_vm_map`, whose real call count is
        // observable only through a counter in `Vm::map`.
        let regions = [
            GuestRamRegion {
                guest_address: 0,
                host_address: std::ptr::null_mut(),
                length: 0x4000,
                flags: MemoryFlags::READ | MemoryFlags::WRITE,
            },
            GuestRamRegion {
                guest_address: 0x1_0000,
                host_address: std::ptr::null_mut(),
                length: 0x8000,
                flags: MemoryFlags::READ | MemoryFlags::WRITE,
            },
        ];
        let mut mapped = Vec::new();
        map_regions(&regions, |region| {
            mapped.push((region.guest_address, region.length));
            Ok(())
        })
        .expect("every region is mapped");
        assert_eq!(mapped, vec![(0, 0x4000), (0x1_0000, 0x8000)]);
    }

    #[test]
    fn each_device_window_states_its_own_interrupt() {
        assert_eq!(device_line(0), SpiLine(fdt::FIRST_SPI));
        assert_eq!(device_line(3), SpiLine(fdt::FIRST_SPI + 3));
    }

    #[test]
    fn a_device_table_entry_and_the_run_loop_agree_on_the_line() {
        // The tree builder refuses a window whose interrupt is outside the SPI
        // range, and the run loop derives the same number from the device
        // index, so a window built with `device_line` is one the tree accepts.
        assert!(
            DeviceTable::new(vec![Node::virtio_mmio(
                "block",
                fdt::MmioWindow {
                    base: 0x0a00_0000,
                    interrupt: device_line(0).0,
                },
                256,
            )])
            .is_ok()
        );
    }

    #[test]
    fn a_recorded_line_ends_a_park_waiting_on_a_masked_timer() {
        // `park` needs a live `Vcpu` as its timer source, which this host
        // cannot create, so this drives the predicate `park` installs: a
        // waiter on a masked timer, which parks with no timeout, and a
        // notification that records a line and broadcasts. Dropping the line
        // read from `wake_requested` leaves the waiter asleep and the channel
        // silent.
        //
        // What this pins: the line term of the predicate composition and that
        // a recorded line ends a real `VirtualTimer::wait`. What it does not
        // pin: that `park` itself calls `wake_requested`, which needs a live
        // `Vcpu`.
        struct MaskedTimer;

        impl TimerSource for MaskedTimer {
            fn host_counter(&self) -> hvf_sys::time::Instant {
                hvf_sys::time::Instant::now()
            }

            fn vtimer_offset(&self) -> std::result::Result<u64, HvError> {
                Ok(0)
            }

            fn timer_registers(&self) -> std::result::Result<TimerRegisters, HvError> {
                Ok(TimerRegisters {
                    compare_value: 0,
                    control: CNTV_CTL_IMASK,
                })
            }
        }

        let mut gic = Gic::new(GicHost::KernelUnavailable, true, 1).expect("a userspace GICv3");
        gic.mmio_write(0, gic::DISTRIBUTOR_BASE, 4, 3)
            .expect("the distributor enable");
        gic.mmio_write(
            0,
            gic::DISTRIBUTOR_BASE + 0x100 + u64::from(fdt::FIRST_SPI / 32) * 4,
            4,
            u64::from(1u32 << (fdt::FIRST_SPI % 32)),
        )
        .expect("the SPI enable");
        let gic = Arc::new(Mutex::new(gic));
        let stopping = StopSignal::default();
        let timer = Arc::new(
            VirtualTimer::new(
                hvf_sys::time::Timebase::read().expect("the host has a clock"),
                hvf_sys::time::ParkCost::new(hvf_sys::time::Ticks::new(10_000)),
            )
            .expect("a condition"),
        );

        let (sender, receiver) = std::sync::mpsc::channel();
        let friend = std::thread::spawn({
            let gic = Arc::clone(&gic);
            let timer = Arc::clone(&timer);
            let stopping = stopping.clone();
            move || {
                let wake = timer.wait(&MaskedTimer, &|| wake_requested(&stopping, false, &gic, 0));
                sender
                    .send(matches!(wake, Ok(Wake::Woken)))
                    .expect("the test is listening");
            }
        });

        let deadline = Instant::now() + Duration::from_secs(2);
        while timer.round_trips() == 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(
            timer.round_trips() > 0,
            "the waiter never reached the condition"
        );
        gic.lock()
            .unwrap_or_else(PoisonError::into_inner)
            .assert_line(SpiLine(fdt::FIRST_SPI));
        timer.wake_all().expect("the broadcast");

        let woken = receiver
            .recv_timeout(Duration::from_secs(2))
            .expect("a recorded line ends the wait");
        assert!(woken, "the wait ended because the line was recorded");
        friend.join().expect("the waiting thread");
    }

    #[test]
    fn a_receiver_rests_only_after_a_readiness_that_delivered_no_frame() {
        assert_eq!(receive_backoff(0), Some(NET_IDLE_BACKOFF));
        assert_eq!(receive_backoff(1), None);
        assert_eq!(receive_backoff(3), None);
    }

    /// A wake target that records which vCPU each call reached.
    #[derive(Default)]
    struct RecordingWake {
        exits: Vec<u32>,
        parks: Vec<u32>,
    }

    impl WakeTarget for RecordingWake {
        fn request_exit(&mut self, index: u32) -> Result<()> {
            self.exits.push(index);
            Ok(())
        }

        fn signal_park(&mut self, index: u32) -> Result<()> {
            self.parks.push(index);
            Ok(())
        }
    }

    /// A call descriptor pair whose server end is ready to write.
    fn call_pair(index: u32) -> (u32, UnixStream, UnixStream) {
        let mut queue = crate::vhost_user::Queue::new(index).expect("a queue");
        let reader = queue.call_reader().expect("the reading end");
        let server = queue.take_call_descriptor().expect("the server end");
        (index, reader, server)
    }

    #[test]
    fn one_call_readiness_wakes_one_vcpu_and_a_drained_call_wakes_none() {
        let (_, reader, mut server) = call_pair(0);
        let fd = reader.as_raw_fd();
        let mut readers = CallReaders::new(vec![(0, reader)]);
        let handler = Mutex::new(ExitHandler::new(2));
        let mut target = RecordingWake::default();

        // The target is inside its run: one readiness ends it.
        assert!(!handler.lock().unwrap().enter(0));
        server
            .write_all(&7_u64.to_le_bytes())
            .expect("one notification");
        assert_eq!(
            readers
                .serve_ready(fd, &handler, &mut target)
                .expect("the readiness"),
            1
        );
        assert_eq!(target.exits, [0]);
        assert!(target.parks.is_empty());
        assert_eq!(handler.lock().unwrap().pending(0), Some(true));

        // The call was drained by that readiness, so a second one for the same
        // descriptor has nothing to count and signals nothing.
        assert_eq!(
            readers
                .serve_ready(fd, &handler, &mut target)
                .expect("the drained readiness"),
            0
        );
        assert_eq!(target.exits, [0]);
        assert!(target.parks.is_empty());
    }

    #[test]
    fn a_call_readiness_for_a_parked_vcpu_signals_its_condition() {
        let (_, reader, mut server) = call_pair(1);
        let fd = reader.as_raw_fd();
        let mut readers = CallReaders::new(vec![(1, reader)]);
        let handler = Mutex::new(ExitHandler::new(2));
        let mut target = RecordingWake::default();

        handler.lock().unwrap().park(1);
        server
            .write_all(&9_u64.to_le_bytes())
            .expect("one notification");
        assert_eq!(
            readers
                .serve_ready(fd, &handler, &mut target)
                .expect("the readiness"),
            1
        );
        assert_eq!(target.parks, [1]);
        assert!(target.exits.is_empty());
        assert_eq!(handler.lock().unwrap().pending(1), Some(true));
    }

    #[test]
    fn a_call_readiness_for_an_idle_vcpu_records_the_line_without_a_wake() {
        let (_, reader, mut server) = call_pair(0);
        let fd = reader.as_raw_fd();
        let mut readers = CallReaders::new(vec![(0, reader)]);
        let handler = Mutex::new(ExitHandler::new(1));
        let mut target = RecordingWake::default();

        server
            .write_all(&1_u64.to_le_bytes())
            .expect("one notification");
        assert_eq!(
            readers
                .serve_ready(fd, &handler, &mut target)
                .expect("the readiness"),
            1
        );
        assert!(target.exits.is_empty());
        assert!(target.parks.is_empty());
        assert_eq!(handler.lock().unwrap().pending(0), Some(true));
        // The run that observes the line takes it, and the next one is told
        // there is nothing to inject.
        assert!(handler.lock().unwrap().enter(0));
        assert!(!handler.lock().unwrap().enter(0));
    }
}
