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
//! Two threads block on an event queue, each on a queue of its own: the
//! network receiver watches the providers' readiness descriptors, and the call
//! watcher watches each call descriptor of the vhost-user front end. No device
//! queue gets a thread of its own; one watcher serves every call queue. A
//! readiness there sets the target vCPU's pending bit and wakes it by its
//! state, which is what [`CallWatch`] does.

use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex, PoisonError, mpsc};
use std::time::Duration;

use hvf_sys::event::{EventQueue, Filter, Ready, Watch};
use hvf_sys::hv::{Gic as KernelGic, GicConfig};
use hvf_sys::{GuestRamRegion, InterruptType, Register, Vcpu, VcpuExit};

use crate::exit::{
    ExitAction, ExitClass, ExitFault, ExitHandler, PendingLines, System, WakeTarget,
    data_abort_has_syndrome, data_abort_is_cache_maintenance, data_abort_is_write,
    data_abort_register, data_abort_width,
};
use crate::fdt;
use crate::gic::{Gic, GicHost, GicModel, GicRegisterHost, MmioError, SpiLine};
use crate::loader::EntryRegisters;
use crate::machine::{PublishedIds, RunEnd, Shared, StartRequest, StopSignal};
use crate::vhost_user::frontend::Frontend;
use crate::vhost_user::{CALL_NOTIFICATION_SIZE, Drained, drain_notifications};
use crate::vtimer::{Park, TimerDelivery, TimerLine, UNARMED_TIMER_PARK, VirtualTimer};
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
pub(crate) fn end_with(shared: &Shared, end: RunEnd) {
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

/// The event queue a watcher blocks in.
///
/// A run hands a [`CallWatch`] the host's [`EventQueue`]; the watcher's tests
/// hand it a scripted queue, because a host without `kqueue` cannot build one.
/// Both paths run the same registration, wait and serving code.
pub(crate) trait ReadyQueue: Send {
    /// Registers a watch.
    fn add(&self, watch: Watch) -> std::result::Result<(), hvf_sys::HvError>;

    /// Blocks until a watch is ready or `timeout` elapses, and answers how many
    /// ready watches were written to `ready`.
    fn wait(
        &self,
        ready: &mut [Ready],
        timeout: Option<Duration>,
    ) -> std::result::Result<usize, hvf_sys::HvError>;
}

impl ReadyQueue for EventQueue {
    fn add(&self, watch: Watch) -> std::result::Result<(), hvf_sys::HvError> {
        EventQueue::add(self, watch)
    }

    fn wait(
        &self,
        ready: &mut [Ready],
        timeout: Option<Duration>,
    ) -> std::result::Result<usize, hvf_sys::HvError> {
        EventQueue::wait(self, ready, timeout)
    }
}

/// The call descriptors the watch thread holds, with the vCPU each one wakes.
///
/// The front end creates one queue per device queue, and the machine routes a
/// device's queue to a vCPU. This holds that routing, reads a descriptor's
/// notifications and hands each one to the exit handler, which records it
/// against the target and calls back through [`WakeTarget`] to wake it.
///
/// The run that starts the thread owns this type; the machine hands it the
/// call descriptors of the front ends it attached.
pub(crate) struct CallReaders {
    readers: Vec<CallReader>,
}

/// One call descriptor and the vCPU its notifications wake.
struct CallReader {
    index: u32,
    stream: UnixStream,
    calls: [u8; CALL_NOTIFICATION_SIZE],
    calls_read: usize,
}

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
    /// whole ones it found and whether the server has closed.
    fn drain(&mut self) -> std::io::Result<Drained> {
        drain_notifications(&self.stream, &mut self.calls, &mut self.calls_read)
    }
}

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
    ///
    /// A descriptor whose server has closed answers a `UnexpectedEof` error
    /// rather than zero. The pair has exactly one writer, so no notification
    /// can arrive there again, and a socket at end of file stays readable: a
    /// caller that waited on it again would wake at once and spin. The
    /// watcher ends the run on that error.
    fn serve_ready<C: WakeTarget>(
        &mut self,
        fd: i32,
        handler: &Mutex<ExitHandler>,
        target: &mut C,
    ) -> Result<usize> {
        let Some(reader) = self.readers.iter_mut().find(|reader| reader.fd() == fd) else {
            return Ok(0);
        };
        let index = reader.index;
        let drained = reader.drain().map_err(Error::Io)?;
        if drained.closed {
            return Err(Error::Io(std::io::ErrorKind::UnexpectedEof.into()));
        }
        if drained.notifications > 0 {
            handler
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .serve(index, target)?;
        }
        Ok(drained.notifications)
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
/// A host with an event queue runs [`new`](CallWatch::new), which registers the
/// descriptors with the `kqueue` that [`EventQueue`] wraps. A host without one
/// cannot build an `EventQueue`, so the watcher's own tests run the same
/// registration, wait and serving code over a scripted [`ReadyQueue`] instead;
/// `hvf-sys`'s `a_host_without_kqueue_names_the_call_it_does_not_carry` pins
/// that such a host refuses the queue rather than silently watching nothing.
///
/// [`Machine::run`](crate::machine::Machine::run) starts this thread once the
/// machine carries the front end's call descriptors.
pub(crate) struct CallWatch<Q: ReadyQueue> {
    queue: Q,
    readers: CallReaders,
}

impl CallWatch<EventQueue> {
    /// The watch for the call descriptors, or `None` when there is nothing to
    /// watch on this host.
    ///
    /// `Ok(None)` covers the two cases that start no thread: the machine has
    /// no call descriptor, or the host's event queue is unavailable, as it is
    /// on a host without `kqueue`. A watch with no descriptor is refused
    /// rather than started: a wait with no room for a ready event returns at
    /// once without entering `kevent`, so such a thread would spin a core.
    ///
    /// `Err` is a descriptor the host refused to watch. That is a failure
    /// rather than an empty machine: the calls it carries would never be
    /// served, so the caller fails the run instead of answering `Ok` with a
    /// dead watcher.
    pub(crate) fn new(
        calls: Vec<(u32, UnixStream)>,
    ) -> std::result::Result<Option<Self>, hvf_sys::HvError> {
        if calls.is_empty() {
            return Ok(None);
        }
        let queue = match EventQueue::new() {
            Ok(queue) => queue,
            Err(error) if error.is_unsupported() => return Ok(None),
            Err(error) => return Err(error),
        };
        Self::with_queue(queue, calls)
    }
}

impl<Q: ReadyQueue> CallWatch<Q> {
    /// The watch for the call descriptors on `queue`, or `None` when there is
    /// no call descriptor to watch.
    ///
    /// `Err` is a descriptor `queue` refused, which the caller reports
    /// instead of running a watcher that would never see that descriptor.
    pub(crate) fn with_queue(
        queue: Q,
        calls: Vec<(u32, UnixStream)>,
    ) -> std::result::Result<Option<Self>, hvf_sys::HvError> {
        if calls.is_empty() {
            return Ok(None);
        }
        let readers = CallReaders::new(calls);
        for fd in readers.descriptors() {
            let watch = Watch {
                fd,
                filter: Filter::Read,
            };
            queue.add(watch)?;
        }
        Ok(Some(CallWatch { queue, readers }))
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

    /// Watches the call descriptors until `ending` answers that the run is over.
    ///
    /// A wait that times out serves nothing and asks `ending` again, which is
    /// how a stop request is seen when no device notifies.
    ///
    /// A descriptor whose server has closed ends the watch with an error
    /// rather than a readiness that serves nothing. The alternative, resting
    /// the loop the way the network receiver does, would only trade the spin
    /// for one idle wake per rest: the pair has no writer left, so the
    /// notification this watcher exists to deliver cannot arrive on that
    /// queue again, and a machine that keeps running without it would serve
    /// every other queue through a watcher that is woken by a dead one. The
    /// caller records the run as failed, so a device server that restarts
    /// ends the machine instead of being absorbed.
    pub(crate) fn watch<C: WakeTarget>(
        &mut self,
        ending: &dyn Fn() -> bool,
        handler: &Mutex<ExitHandler>,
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
            if ending() {
                return Ok(());
            }
            match self.queue.wait(&mut ready, Some(COMPLETION_PUMP_WAIT)) {
                Ok(0) => continue,
                Ok(count) => self.serve_ready(&ready[..count], handler, target)?,
                Err(error) => return Err(Error::Hypervisor(error)),
            }
        }
    }
}

/// The vCPU that serves queue `index` of a machine with `vcpu_count` vCPUs.
///
/// The machine gives each device queue to the vCPU whose index it hashes to, so
/// a device with more queues than the machine has vCPUs serves several queues on
/// one vCPU, and a machine with more vCPUs has vCPUs that serve no call.
fn queue_vcpu(index: u32, vcpu_count: u32) -> u32 {
    index % vcpu_count
}

/// The call descriptors of every attached front end, each with the vCPU that
/// serves its queue.
///
/// The front end creates one queue per device queue, and a machine routes a
/// device's queue through [`queue_vcpu`]. The clone shares the pair's
/// non-blocking state, so a wait that drains one queue cannot stall the
/// watcher.
pub(crate) fn call_descriptors(
    frontends: &[Frontend],
    vcpu_count: u32,
) -> Result<Vec<(u32, UnixStream)>> {
    let mut calls = Vec::new();
    for frontend in frontends {
        for queue in frontend.queues() {
            let index = queue_vcpu(queue.index(), vcpu_count);
            calls.push((index, queue.call_reader().map_err(Error::Io)?));
        }
    }
    Ok(calls)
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

/// Whether a line is recorded for the vCPU at `index`, which is the third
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

/// Whether a park's wait may end: the run ended, a stop was requested, the
/// handler recorded a call for the vCPU, or a GIC line is deliverable.
///
/// This is the predicate `park` installs on the timer; a test drives it with a
/// masked timer, because `park` itself needs a live `Vcpu` as the timer
/// source.
///
/// The pending bit is read without the handler's lock, which is what keeps
/// this predicate out of a lock cycle: `ExitHandler::serve` holds the
/// handler's mutex and then signals a timer condition, while this predicate
/// runs under that condition's mutex. Taking the handler's mutex here would
/// order the two locks in opposite directions on the two threads, so the bits
/// are atomic and read directly.
fn wake_requested(
    stopping: &StopSignal,
    ended: bool,
    pending: &PendingLines,
    gic: &Mutex<Gic>,
    index: u32,
) -> bool {
    ended
        || stopping.is_requested()
        || pending.waiting(index) == Some(true)
        || line_waiting(gic, index)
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
        // A call records the handler's pending bit and then signals, and a
        // device notification records a GIC line before it broadcasts, so the
        // predicate answers either and the signal ends the wait. A stop
        // request is the third reason to leave the park.
        let ready = || {
            wake_requested(
                &shared.stopping,
                shared.ended(),
                &shared.pending,
                &shared.gic,
                index,
            )
        };
        let waited = shared.timer.wait(index, &*vcpu, &ready);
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
        let waited = shared.timer.wait(index, vcpu, &|| {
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

/// The wake a call readiness causes on a running machine: the identifiers the
/// carriers published, and the timer each carrier parks against.
///
/// This is the production [`WakeTarget`] the call watcher holds. A vCPU inside
/// `hv_vcpu_run` is ended through its published identifier, and a parked one is
/// signalled on its own condition, so the readiness reaches the vCPU that
/// serves the queue rather than any waiter.
pub(crate) struct RunWake {
    pub(crate) timer: Arc<VirtualTimer>,
    pub(crate) ids: Arc<PublishedIds>,
}

impl WakeTarget for RunWake {
    fn request_exit(&mut self, index: u32) -> Result<()> {
        self.ids.request_exit_at(index);
        Ok(())
    }

    fn signal_park(&mut self, index: u32) -> Result<()> {
        self.timer.signal(index)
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
    use crate::vtimer::{CNTV_CTL_IMASK, TimerRegisters, TimerSource, Wake};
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

        let pending = Arc::new(PendingLines::new(1));
        let (sender, receiver) = std::sync::mpsc::channel();
        let friend = std::thread::spawn({
            let gic = Arc::clone(&gic);
            let timer = Arc::clone(&timer);
            let stopping = stopping.clone();
            let pending = Arc::clone(&pending);
            move || {
                let wake = timer.wait(0, &MaskedTimer, &|| {
                    wake_requested(&stopping, false, &pending, &gic, 0)
                });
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

    /// A ready queue the test scripts: each `wait` answers the next batch of
    /// ready descriptors, and an exhausted script answers that the timeout
    /// elapsed.
    ///
    /// It stands in for `kqueue` on a host that does not carry it, so the
    /// watcher's own registration, wait and serving code runs unchanged while
    /// the descriptors it drains are real socketpair ends.
    #[derive(Default)]
    struct ScriptedQueue {
        added: Arc<std::sync::atomic::AtomicUsize>,
        script: Mutex<std::collections::VecDeque<Vec<Ready>>>,
        waits: Arc<std::sync::atomic::AtomicUsize>,
    }

    impl ScriptedQueue {
        fn scripted(batches: Vec<Vec<Ready>>) -> Self {
            ScriptedQueue {
                added: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
                script: Mutex::new(batches.into()),
                waits: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
            }
        }

        /// The number of waits the watcher made.
        fn waits(&self) -> Arc<std::sync::atomic::AtomicUsize> {
            Arc::clone(&self.waits)
        }

        /// The number of watches the watcher registered.
        fn added(&self) -> Arc<std::sync::atomic::AtomicUsize> {
            Arc::clone(&self.added)
        }
    }

    impl ReadyQueue for ScriptedQueue {
        fn add(&self, _watch: Watch) -> std::result::Result<(), HvError> {
            self.added.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(())
        }

        fn wait(
            &self,
            ready: &mut [Ready],
            _timeout: Option<Duration>,
        ) -> std::result::Result<usize, HvError> {
            self.waits.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let next = self
                .script
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .pop_front();
            match next {
                Some(events) => {
                    let count = events.len().min(ready.len());
                    ready[..count].copy_from_slice(&events[..count]);
                    Ok(count)
                }
                None => Ok(0),
            }
        }
    }

    /// A call descriptor pair whose server end is ready to write.
    fn call_pair(index: u32) -> (u32, UnixStream, UnixStream) {
        let mut queue = crate::vhost_user::Queue::new(index).expect("a queue");
        let reader = queue.call_reader().expect("the reading end");
        let server = queue.take_call_descriptor().expect("the server end");
        (index, reader, server)
    }

    /// Runs the watcher until its queue has been waited on `waits` times.
    ///
    /// Every scripted wait answers at once, so a bound on the wait count is
    /// what ends the loop; it is also what proves a timed-out wait asks the run
    /// again rather than serving nothing forever.
    fn watch_until<C: WakeTarget>(
        watch: &mut CallWatch<ScriptedQueue>,
        waits: &Arc<std::sync::atomic::AtomicUsize>,
        count: usize,
        handler: &Mutex<ExitHandler>,
        target: &mut C,
    ) {
        watch
            .watch(
                &|| waits.load(std::sync::atomic::Ordering::SeqCst) >= count,
                handler,
                target,
            )
            .expect("the watch ends");
    }

    #[test]
    fn a_call_readiness_through_the_watch_sets_one_pending_bit_and_wakes_one_vcpu() {
        let (_, reader, mut server) = call_pair(0);
        let fd = reader.as_raw_fd();
        let ready = Ready {
            fd,
            filter: Filter::Read,
        };
        let queue = ScriptedQueue::scripted(vec![vec![ready]]);
        let waits = queue.waits();
        let mut watch = CallWatch::with_queue(queue, vec![(0, reader)])
            .expect("the queue takes the descriptor")
            .expect("the call descriptor to watch");
        let handler = Mutex::new(ExitHandler::new(2));
        let mut target = RecordingWake::default();

        // The target is inside its run: one readiness ends it.
        assert!(!handler.lock().unwrap().enter(0));
        server
            .write_all(&7_u64.to_le_bytes())
            .expect("one notification");
        watch_until(&mut watch, &waits, 2, &handler, &mut target);

        assert_eq!(target.exits, [0], "exactly one vCPU is woken");
        assert!(target.parks.is_empty());
        assert_eq!(handler.lock().unwrap().pending(0), Some(true));
    }

    #[test]
    fn a_drained_call_served_twice_signals_once() {
        let (_, reader, mut server) = call_pair(0);
        let fd = reader.as_raw_fd();
        let ready = Ready {
            fd,
            filter: Filter::Read,
        };
        let queue = ScriptedQueue::scripted(vec![vec![ready], vec![ready]]);
        let waits = queue.waits();
        let mut watch = CallWatch::with_queue(queue, vec![(0, reader)])
            .expect("the queue takes the descriptor")
            .expect("the call descriptor to watch");
        let handler = Mutex::new(ExitHandler::new(2));
        let mut target = RecordingWake::default();

        assert!(!handler.lock().unwrap().enter(0));
        server
            .write_all(&7_u64.to_le_bytes())
            .expect("one notification");
        watch_until(&mut watch, &waits, 3, &handler, &mut target);

        assert_eq!(
            target.exits,
            [0],
            "the second readiness finds nothing to drain and signals nothing"
        );
        assert!(target.parks.is_empty());
        assert_eq!(handler.lock().unwrap().pending(0), Some(true));
    }

    #[test]
    fn a_call_readiness_for_a_parked_vcpu_signals_its_condition() {
        let (_, reader, mut server) = call_pair(1);
        let fd = reader.as_raw_fd();
        let ready = Ready {
            fd,
            filter: Filter::Read,
        };
        let queue = ScriptedQueue::scripted(vec![vec![ready]]);
        let waits = queue.waits();
        let added = queue.added();
        let mut watch = CallWatch::with_queue(queue, vec![(1, reader)])
            .expect("the queue takes the descriptor")
            .expect("the call descriptor to watch");
        let handler = Mutex::new(ExitHandler::new(2));
        let mut target = RecordingWake::default();

        handler.lock().unwrap().park(1);
        server
            .write_all(&9_u64.to_le_bytes())
            .expect("one notification");
        watch_until(&mut watch, &waits, 2, &handler, &mut target);

        assert_eq!(
            target.parks,
            [1],
            "the parked target's condition is signalled"
        );
        assert!(target.exits.is_empty());
        assert_eq!(handler.lock().unwrap().pending(1), Some(true));
        assert_eq!(
            added.load(std::sync::atomic::Ordering::SeqCst),
            1,
            "the watcher registers one watch per call descriptor"
        );
    }

    /// A wake target that signals the run's timer, as the production target
    /// does, and records the signals.
    ///
    /// Setting a flag first is what makes the test able to fail: the timer's
    /// predicate is the real one, so the signal alone must end the wait.
    struct TimerWake {
        timer: Arc<VirtualTimer>,
        signalled: Arc<std::sync::atomic::AtomicBool>,
    }

    impl WakeTarget for TimerWake {
        fn request_exit(&mut self, _index: u32) -> Result<()> {
            Err(Error::InvalidConfiguration(
                "a parked target is signalled, not exited".to_owned(),
            ))
        }

        fn signal_park(&mut self, index: u32) -> Result<()> {
            self.signalled
                .store(true, std::sync::atomic::Ordering::SeqCst);
            self.timer.signal(index)
        }
    }

    #[test]
    fn a_call_ends_a_real_park_on_a_masked_timer() {
        // The defect this pins: `ExitHandler::serve` writes the handler's
        // pending bit, and the park predicate read only the GIC and the stop
        // signal. On a masked timer the park has no timeout, so the signal was
        // consumed and the vCPU stayed asleep. This parks a real
        // `VirtualTimer::wait` on a masked timer, delivers a call through the
        // real `CallWatch`, and requires the wait to answer `Woken` well inside
        // the bound; without the pending term in the predicate the wait runs
        // to that bound and the test fails.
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

        let timer = Arc::new(
            VirtualTimer::new(
                hvf_sys::time::Timebase::read().expect("the host has a clock"),
                hvf_sys::time::ParkCost::new(hvf_sys::time::Ticks::new(10_000)),
            )
            .expect("a condition"),
        );
        let gic = Arc::new(Mutex::new(
            Gic::new(GicHost::KernelUnavailable, true, 1).expect("a GICv3"),
        ));
        let stopping = StopSignal::default();
        let pending = Arc::new(PendingLines::new(1));

        let (_, reader, mut server) = call_pair(0);
        let fd = reader.as_raw_fd();
        let ready = Ready {
            fd,
            filter: Filter::Read,
        };
        let queue = ScriptedQueue::scripted(vec![vec![ready]]);
        let waits = queue.waits();
        let mut watch = CallWatch::with_queue(queue, vec![(0, reader)])
            .expect("the queue takes the descriptor")
            .expect("the call descriptor to watch");
        let handler = Mutex::new(ExitHandler::new(1).with_pending(Arc::clone(&pending)));

        let woken = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (sender, receiver) = std::sync::mpsc::channel();
        let waiter = std::thread::spawn({
            let timer = Arc::clone(&timer);
            let pending = Arc::clone(&pending);
            let stopping = stopping.clone();
            let gic = Arc::clone(&gic);
            move || {
                let wake = timer.wait(0, &MaskedTimer, &|| {
                    wake_requested(&stopping, false, &pending, &gic, 0)
                });
                sender
                    .send(matches!(wake, Ok(Wake::Woken)))
                    .expect("the test is listening");
            }
        });
        // The timer counts a round trip when it reaches the condition, which
        // is what says the waiter is parked before the call arrives.
        let deadline = Instant::now() + Duration::from_secs(2);
        while timer.round_trips() == 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(
            timer.round_trips() > 0,
            "the waiter never reached the condition"
        );

        server
            .write_all(&13_u64.to_le_bytes())
            .expect("one notification");
        handler.lock().unwrap().park(0);
        let mut target = TimerWake {
            timer: Arc::clone(&timer),
            signalled: Arc::clone(&woken),
        };
        let served = Instant::now();
        watch_until(&mut watch, &waits, 2, &handler, &mut target);
        assert!(woken.load(std::sync::atomic::Ordering::SeqCst));
        assert!(
            served.elapsed() < Duration::from_secs(1),
            "the watcher served the call without waiting out a park"
        );

        let woke = receiver
            .recv_timeout(Duration::from_secs(2))
            .expect("a call ends the park on a masked timer");
        assert!(woke, "the wait ended because a call was recorded");
        waiter.join().expect("the waiting thread");
        assert_eq!(pending.waiting(0), Some(true));
    }

    #[test]
    fn a_call_readiness_for_an_idle_vcpu_records_the_line_without_a_wake() {
        let (_, reader, mut server) = call_pair(0);
        let fd = reader.as_raw_fd();
        let ready = Ready {
            fd,
            filter: Filter::Read,
        };
        let queue = ScriptedQueue::scripted(vec![vec![ready]]);
        let waits = queue.waits();
        let mut watch = CallWatch::with_queue(queue, vec![(0, reader)])
            .expect("the queue takes the descriptor")
            .expect("the call descriptor to watch");
        let handler = Mutex::new(ExitHandler::new(1));
        let mut target = RecordingWake::default();

        server
            .write_all(&1_u64.to_le_bytes())
            .expect("one notification");
        watch_until(&mut watch, &waits, 2, &handler, &mut target);

        assert!(target.exits.is_empty());
        assert!(target.parks.is_empty());
        assert_eq!(handler.lock().unwrap().pending(0), Some(true));
        // The run that observes the line takes it, and the next one is told
        // there is nothing to inject.
        assert!(handler.lock().unwrap().enter(0));
        assert!(!handler.lock().unwrap().enter(0));
    }

    #[test]
    fn each_device_queue_is_served_by_the_vcpu_it_hashes_to() {
        // A machine with fewer vCPUs than a device has queues serves several
        // queues on one vCPU; one with more vCPUs leaves the extra vCPUs
        // without a call. The formula is the routing `call_descriptors` applies.
        assert_eq!(queue_vcpu(0, 1), 0);
        assert_eq!(queue_vcpu(3, 1), 0);
        assert_eq!(queue_vcpu(0, 2), 0);
        assert_eq!(queue_vcpu(3, 2), 1);
        assert_eq!(queue_vcpu(3, 8), 3);
    }

    #[test]
    fn a_closed_call_descriptor_ends_the_watch_instead_of_spinning() {
        // Dropping the server end of a real call pair makes the reading end
        // answer end of file, and a socket at end of file stays readable: a
        // watcher that treated the readiness as nothing to serve would wait
        // again and wake at once, spinning the single thread that serves every
        // call queue. The queue here reports the descriptor ready forever, so
        // a watcher without the fix never returns. The watch must end with an
        // error, which is what makes the machine record the run as failed.
        struct AlwaysReady {
            fd: i32,
            waits: Arc<std::sync::atomic::AtomicUsize>,
        }

        impl ReadyQueue for AlwaysReady {
            fn add(&self, _watch: Watch) -> std::result::Result<(), HvError> {
                Ok(())
            }

            fn wait(
                &self,
                ready: &mut [Ready],
                _timeout: Option<Duration>,
            ) -> std::result::Result<usize, HvError> {
                self.waits.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if ready.is_empty() {
                    return Ok(0);
                }
                ready[0] = Ready {
                    fd: self.fd,
                    filter: Filter::Read,
                };
                Ok(1)
            }
        }

        let (_, reader, server) = call_pair(0);
        let fd = reader.as_raw_fd();
        let waits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let queue = AlwaysReady {
            fd,
            waits: Arc::clone(&waits),
        };
        let mut watch = CallWatch::with_queue(queue, vec![(0, reader)])
            .expect("the queue takes the descriptor")
            .expect("the call descriptor to watch");
        let handler = Mutex::new(ExitHandler::new(1));
        let mut target = RecordingWake::default();
        drop(server);

        let result = watch.watch(&|| false, &handler, &mut target);

        let error = result.expect_err("a closed call descriptor fails the watch");
        assert!(matches!(error, Error::Io(_)), "the error names the closure");
        assert_eq!(
            waits.load(std::sync::atomic::Ordering::SeqCst),
            1,
            "the watcher stopped at the closure rather than waiting again"
        );
    }

    #[test]
    fn a_watch_with_no_call_descriptor_is_never_started() {
        // A wait with no room for a ready event returns at once without
        // entering `kevent`, so a watcher over an empty reader list would spin
        // a core. Both constructors refuse it, as the machine refuses to start
        // the network receiver without a descriptor.
        let queue = ScriptedQueue::default();
        let added = queue.added();
        assert!(matches!(CallWatch::with_queue(queue, Vec::new()), Ok(None)));
        assert_eq!(
            added.load(std::sync::atomic::Ordering::SeqCst),
            0,
            "a refused watch registers no descriptor"
        );
        assert!(matches!(CallWatch::new(Vec::new()), Ok(None)));
    }

    #[test]
    fn a_descriptor_the_queue_refuses_is_a_failure_rather_than_an_empty_watch() {
        // `None` means there is nothing to watch, and the machine starts no
        // thread for it. A descriptor the host refuses to watch is different:
        // the calls it carries would never be served, so it must fail the run
        // instead of booting a machine whose watcher sees nothing.
        struct RefusingQueue;

        impl ReadyQueue for RefusingQueue {
            fn add(&self, _watch: Watch) -> std::result::Result<(), HvError> {
                Err(HvError::Failed {
                    call: "kevent",
                    code: 1,
                })
            }

            fn wait(
                &self,
                _ready: &mut [Ready],
                _timeout: Option<Duration>,
            ) -> std::result::Result<usize, HvError> {
                Ok(0)
            }
        }

        let (_, reader, _server) = call_pair(0);
        assert!(CallWatch::with_queue(RefusingQueue, vec![(0, reader)]).is_err());
    }
}
