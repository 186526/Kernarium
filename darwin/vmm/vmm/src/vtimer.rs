// SPDX-License-Identifier: GPL-2.0-or-later
//! The guest's virtual timer: how long a halted vCPU waits, what wakes it, and
//! how an expiry reaches the guest's interrupt controller.
//!
//! The guest programs `CNTV_CVAL_EL0` and `CNTV_CTL_EL0`, which the hypervisor
//! exposes as system registers. The counter itself is not one of them, so a
//! guest-counter reading is `mach_absolute_time()` minus the host's
//! `CNTVOFF_EL2`, which `hv_vcpu_get_vtimer_offset` returns. The comparison
//! stays in counter ticks; only the park timeout becomes a duration.
//!
//! A deadline closer than one park-and-wake round trip spins instead, and the
//! cost is measured on the host that runs the mode rather than fixed here.
//!
//! The park is one `pthread_cond_timedwait_relative_np` on a condition per
//! vCPU: the watcher signals the one whose queue the line belongs to, and the
//! stop path broadcasts all of them. The registers are read before each wait,
//! so a deadline the guest arms or moves is followed; a signal that a stale set
//! of registers would have ended early is re-read rather than reported as an
//! expiry, so a racing notification costs one wake and no lost interrupt.
//!
//! The controller the guest talks to may be in userspace, so an expiry is
//! delivered as an `HV_EXIT_REASON_VTIMER_ACTIVATED` exit: the mask is set
//! before the guest runs, and cleared only once the guest has handled the
//! interrupt, which keeps a timer that is still asserting from costing a clear
//! and a set per run. [`TimerDelivery`] carries that state.

use std::fmt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use hvf_sys::time::{Condition, Instant, ParkCost, Ticks, Timebase, WaitOutcome};
use hvf_sys::{HvError, SystemRegister, Vcpu};

use crate::Result;

/// `CNTV_CTL_EL0.ENABLE`.
pub const CNTV_CTL_ENABLE: u64 = 1 << 0;
/// `CNTV_CTL_EL0.IMASK`.
pub const CNTV_CTL_IMASK: u64 = 1 << 1;
/// `CNTV_CTL_EL0.ISTATUS`.
pub const CNTV_CTL_ISTATUS: u64 = 1 << 2;

/// The virtual timer's registers, as the run loop reads them.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct TimerRegisters {
    /// `CNTV_CVAL_EL0`, the compare value in counter ticks.
    pub compare_value: u64,
    /// `CNTV_CTL_EL0`.
    pub control: u64,
}

impl TimerRegisters {
    /// Whether the timer is enabled.
    pub fn is_enabled(self) -> bool {
        self.control & CNTV_CTL_ENABLE != 0
    }

    /// Whether the timer's condition is met, so the guest reads `ISTATUS` set.
    pub fn is_asserting_at(self, counter: u64) -> bool {
        self.is_enabled() && counter >= self.compare_value
    }

    /// Whether the guest masked the timer's own interrupt.
    pub fn is_masked(self) -> bool {
        self.control & CNTV_CTL_IMASK != 0
    }

    /// Whether the interrupt is asserted to the guest's controller: the timer
    /// is enabled, its condition is met and the guest did not mask it.
    pub fn asserts_line(self) -> bool {
        self.control & (CNTV_CTL_ENABLE | CNTV_CTL_IMASK | CNTV_CTL_ISTATUS)
            == CNTV_CTL_ENABLE | CNTV_CTL_ISTATUS
    }

    /// The ticks left before the deadline, or `None` when the timer is not
    /// enabled and so has no deadline.
    pub fn ticks_until_deadline(self, counter: u64) -> Option<u64> {
        if !self.is_enabled() {
            return None;
        }
        Some(self.compare_value.saturating_sub(counter))
    }
}

/// How a park ends when the guest leaves the timer enabled but masked, or
/// disables it: the wait is bounded and the registers are read again.
pub const UNARMED_TIMER_PARK: Duration = Duration::from_secs(1);

/// Which branch a park takes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Park {
    /// The deadline is far enough away that a park-and-wake costs less than
    /// spinning.
    Wait(Duration),
    /// The deadline is closer than one park round trip, so the vCPU spins and
    /// re-reads the counter until it passes. The value is the ticks left.
    Spin(Ticks),
    /// No deadline is armed, so the vCPU waits for a notification or a stop
    /// with a bound the registers are re-read at.
    Bounded(Duration),
    /// The guest masked the timer, so its expiry cannot be delivered: the
    /// vCPU waits until a notification or a stop, which is what the WFI
    /// semantics ask for.
    Indefinite,
}

/// How a wait ended.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Wake {
    /// The wait ended for a reason other than the guest's deadline arriving: a
    /// notification or a stop request was recorded, or the deadline was moved
    /// or disabled while the wait was in progress, or the timeout truncated to
    /// a whole nanosecond ended up to one nanosecond before it. Masking the
    /// interrupt is not one of them: `IMASK` leaves the deadline in place, so a
    /// masked timer whose compare value has passed answers [`Wake::Expired`].
    Woken,
    /// The guest's timer reached its deadline.
    Expired,
}

/// What the park reads. The implementation over a vCPU is the hypervisor's
/// four calls; a test supplies its own.
pub trait TimerSource {
    /// The host's counter reading.
    fn host_counter(&self) -> Instant;

    /// The host's `CNTVOFF_EL2`, which maps the host counter onto the guest's.
    fn vtimer_offset(&self) -> std::result::Result<u64, HvError>;

    /// `CNTV_CVAL_EL0` and `CNTV_CTL_EL0`.
    fn timer_registers(&self) -> std::result::Result<TimerRegisters, HvError>;
}

impl TimerSource for Vcpu {
    fn host_counter(&self) -> Instant {
        Instant::now()
    }

    fn vtimer_offset(&self) -> std::result::Result<u64, HvError> {
        Vcpu::vtimer_offset(self)
    }

    fn timer_registers(&self) -> std::result::Result<TimerRegisters, HvError> {
        Ok(TimerRegisters {
            compare_value: Vcpu::get_system_register(self, SystemRegister::CntvCvalEl0)?,
            control: Vcpu::get_system_register(self, SystemRegister::CntvCtlEl0)?,
        })
    }
}

/// The hypervisor call that sets or clears the virtual timer's exit mask.
pub trait TimerMask {
    /// Masks the timer's exit, or lets the guest take the interrupt directly.
    fn mask_vtimer(&self, masked: bool) -> std::result::Result<(), HvError>;
}

impl TimerMask for Vcpu {
    fn mask_vtimer(&self, masked: bool) -> std::result::Result<(), HvError> {
        Vcpu::set_vtimer_mask(self, masked)
    }
}

/// The line the virtual timer reaches the guest's controller on. A level
/// line, so it is both raised and lowered.
pub trait TimerLine {
    /// Raises or lowers the virtual timer's interrupt line.
    fn set_timer_line(&self, asserted: bool) -> Result<()>;
}

/// The timer one vCPU keeps.
pub struct VirtualTimer {
    timebase: Timebase,
    park_cost: ParkCost,
    conditions: Vec<Condition>,
    round_trips: AtomicU64,
}

impl fmt::Debug for VirtualTimer {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("VirtualTimer")
            .field("timebase", &self.timebase)
            .field("park_cost", &self.park_cost)
            .field("round_trips", &self.round_trips.load(Ordering::Relaxed))
            .finish()
    }
}

impl VirtualTimer {
    /// Builds the timer with the timebase and measured park cost of this host.
    ///
    /// One condition is created, which serves a machine of one vCPU; a machine
    /// of more calls [`with_vcpus`](Self::with_vcpus) so each carrier parks on
    /// its own.
    pub fn new(timebase: Timebase, park_cost: ParkCost) -> Result<Self> {
        Ok(VirtualTimer {
            timebase,
            park_cost,
            conditions: vec![Condition::new()?],
            round_trips: AtomicU64::new(0),
        })
    }

    /// Gives the timer one condition per vCPU, so a signal reaches the vCPU it
    /// names rather than one arbitrary waiter.
    ///
    /// A count of zero is treated as one: a machine always has at least one
    /// vCPU, and a timer with no condition could not park anything.
    pub fn with_vcpus(mut self, vcpu_count: u32) -> Result<Self> {
        let count = vcpu_count.max(1) as usize;
        while self.conditions.len() < count {
            self.conditions.push(Condition::new()?);
        }
        self.conditions.truncate(count);
        Ok(self)
    }

    /// Builds the timer from this host's own clock and a measurement of its
    /// park round trip.
    pub fn measured() -> Result<Self> {
        let timebase = Timebase::read()?;
        Self::new(timebase, ParkCost::measure(timebase)?)
    }

    /// The guest counter's reading: the host's, less the host's offset.
    pub fn guest_counter(host_now: Instant, vtimer_offset: u64) -> u64 {
        host_now.ticks().saturating_sub(vtimer_offset)
    }

    /// The timebase a tick interval is converted with.
    pub fn timebase(&self) -> Timebase {
        self.timebase
    }

    /// The measured cost of one park round trip on this host.
    pub fn park_cost(&self) -> ParkCost {
        self.park_cost
    }

    /// The park round trips this timer has made, which is what the spin
    /// threshold is measured against.
    pub fn round_trips(&self) -> u64 {
        self.round_trips.load(Ordering::Relaxed)
    }

    /// Wakes the vCPU parked at `index`, which the watcher calls after it
    /// records a pending line for that vCPU.
    ///
    /// Each vCPU has its own condition, so this releases exactly the carrier
    /// the line belongs to. An index the timer does not carry is refused
    /// rather than widened to another vCPU: waking the wrong one would leave
    /// the signalled vCPU asleep and deliver the line late.
    pub fn signal(&self, index: u32) -> Result<()> {
        let condition = self.condition_at(index)?;
        Ok(condition.signal()?)
    }

    /// Wakes every waiter, which a broadcast notification and the stop path
    /// call.
    pub fn wake_all(&self) -> Result<()> {
        for condition in &self.conditions {
            condition.broadcast()?;
        }
        Ok(())
    }

    /// The condition vCPU `index` parks on.
    fn condition_at(&self, index: u32) -> Result<&Condition> {
        self.conditions.get(index as usize).ok_or_else(|| {
            crate::Error::InvalidConfiguration(format!(
                "vCPU {index} is outside the {} the timer serves",
                self.conditions.len()
            ))
        })
    }

    /// The branch a park takes for these registers and counter reading.
    ///
    /// A masked timer never delivers, so it parks until a notification or a
    /// stop whatever its deadline is; that check comes first because an
    /// already-expired masked timer must not end the wait at once.
    pub fn park(&self, registers: TimerRegisters, counter: u64) -> Park {
        if registers.is_masked() {
            return Park::Indefinite;
        }
        match registers.ticks_until_deadline(counter) {
            None => Park::Bounded(UNARMED_TIMER_PARK),
            Some(0) => Park::Spin(Ticks::new(0)),
            Some(ticks) => {
                let cost = self.park_cost.ticks();
                if ticks < cost.get() {
                    Park::Spin(Ticks::new(ticks))
                } else {
                    Park::Wait(self.timebase.to_duration(ticks))
                }
            }
        }
    }

    /// Parks until the guest's timer expires, a notification is recorded or
    /// the run is asked to stop.
    ///
    /// `index` names the vCPU that is parking, whose condition this wait
    /// blocks on. `wake_requested` answers whether either of the first two is
    /// recorded. It runs while that condition's mutex is held, and
    /// [`signal`](Self::signal) and [`wake_all`](Self::wake_all) take the same
    /// mutex before signalling, so the predicate itself must not call either:
    /// the mutex is not recursive, so that call would deadlock the waiter on
    /// its own condition. A signal from another thread, such as the stop
    /// path's broadcast, takes the mutex first and is what a predicate reads.
    /// A notification or a stop ends the wait without reading the registers
    /// and answers [`Wake::Woken`]. Only a wait that ended because the bound
    /// computed from those registers elapsed reads them again, so a deadline
    /// the guest moved or disabled while it waited also answers
    /// [`Wake::Woken`], and only a deadline that has arrived is reported as
    /// [`Wake::Expired`]. Masking is not an exit of its own: an `IMASK`-set
    /// timer whose compare value has passed still answers [`Wake::Expired`].
    pub fn wait(
        &self,
        index: u32,
        source: &dyn TimerSource,
        wake_requested: &dyn Fn() -> bool,
    ) -> Result<Wake> {
        let condition = self.condition_at(index)?;
        let vtimer_offset = source.vtimer_offset()?;
        loop {
            if wake_requested() {
                return Ok(Wake::Woken);
            }
            let counter = Self::guest_counter(source.host_counter(), vtimer_offset);
            let registers = source.timer_registers()?;
            match self.park(registers, counter) {
                Park::Indefinite => {
                    if self.park_once(condition, None, wake_requested)? == WaitOutcome::Ready {
                        return Ok(Wake::Woken);
                    }
                }
                Park::Bounded(timeout) => {
                    if self.park_once(condition, Some(timeout), wake_requested)?
                        == WaitOutcome::Ready
                    {
                        return Ok(Wake::Woken);
                    }
                }
                Park::Wait(timeout) => {
                    return match self.park_once(condition, Some(timeout), wake_requested)? {
                        WaitOutcome::Ready => Ok(Wake::Woken),
                        WaitOutcome::TimedOut => self.expired_or_moved(source, vtimer_offset),
                    };
                }
                Park::Spin(ticks) => {
                    let deadline = counter.saturating_add(ticks.get());
                    match self.spin(source, vtimer_offset, deadline) {
                        SpinEnd::Expired => return Ok(Wake::Expired),
                        SpinEnd::BudgetSpent(remaining) => {
                            let timeout = self.timebase.to_duration(remaining);
                            return match self.park_once(condition, Some(timeout), wake_requested)? {
                                WaitOutcome::Ready => Ok(Wake::Woken),
                                WaitOutcome::TimedOut => {
                                    self.expired_or_moved(source, vtimer_offset)
                                }
                            };
                        }
                    }
                }
            }
        }
    }

    /// Answers a park that ended by its timeout.
    ///
    /// The timeout was computed from the registers read before the wait, and
    /// the guest may have moved, disabled or masked the timer since. The
    /// registers and the counter are read again, so only a deadline that has
    /// actually arrived is reported as an expiry.
    fn expired_or_moved(&self, source: &dyn TimerSource, vtimer_offset: u64) -> Result<Wake> {
        let registers = source.timer_registers()?;
        let counter = Self::guest_counter(source.host_counter(), vtimer_offset);
        if registers.ticks_until_deadline(counter) == Some(0) {
            Ok(Wake::Expired)
        } else {
            Ok(Wake::Woken)
        }
    }

    /// One condition wait, counted as the park round trip it is.
    fn park_once(
        &self,
        condition: &Condition,
        timeout: Option<Duration>,
        wake_requested: &dyn Fn() -> bool,
    ) -> Result<WaitOutcome> {
        self.round_trips.fetch_add(1, Ordering::Relaxed);
        Ok(condition.wait(timeout, wake_requested)?)
    }

    /// Spins on the counter read until the deadline passes or the cost of a
    /// park round trip is spent, whichever comes first.
    fn spin(&self, source: &dyn TimerSource, vtimer_offset: u64, deadline: u64) -> SpinEnd {
        let budget = self.park_cost.ticks().get().max(1);
        let start = source.host_counter();
        loop {
            let now = source.host_counter();
            let counter = Self::guest_counter(now, vtimer_offset);
            if counter >= deadline {
                return SpinEnd::Expired;
            }
            if now.ticks_since(start) >= budget {
                return SpinEnd::BudgetSpent(deadline - counter);
            }
        }
    }
}

/// How a bounded spin ended.
enum SpinEnd {
    /// The counter passed the deadline.
    Expired,
    /// The park cost was spent with the deadline still ahead, and this many
    /// ticks were left.
    BudgetSpent(u64),
}

/// Where the virtual timer's exit mask stands relative to the guest.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Mask {
    /// The timer exits are off; the guest takes the interrupt directly or
    /// none is pending.
    Unmasked,
    /// The mask is set so an expiry arrives as an exit.
    Armed,
    /// An expiry arrived and the line is up until the guest handles it.
    Delivered,
}

/// One vCPU's virtual-timer delivery.
///
/// A userspace controller cannot see the timer, so the mask is what makes an
/// expiry reach the run loop: it is set before the guest runs and cleared only
/// once `CNTV_CTL_EL0` no longer has both `ENABLE` and `ISTATUS` set. While
/// the guest has not handled the interrupt the mask stays set, so a second run
/// with the timer still asserting costs no hypervisor call here.
pub struct TimerDelivery {
    mask: Mask,
}

impl TimerDelivery {
    /// A delivery whose mask is off.
    pub fn new() -> Self {
        TimerDelivery {
            mask: Mask::Unmasked,
        }
    }

    /// Whether the exit mask is set.
    pub fn is_masked(&self) -> bool {
        self.mask != Mask::Unmasked
    }

    /// Sets the mask if it is not already set, so the next expiry arrives as
    /// an exit.
    pub fn ensure_masked(&mut self, mask: &dyn TimerMask) -> Result<()> {
        if self.mask != Mask::Unmasked {
            return Ok(());
        }
        mask.mask_vtimer(true)?;
        self.mask = Mask::Armed;
        Ok(())
    }

    /// Records one exit and brings the line in step with the registers.
    ///
    /// A `VTIMER_ACTIVATED` exit means an expiry was delivered; any other exit
    /// is where a delivered expiry is retired. The line is asserted while the
    /// timer asserts it and lowered when it does not, and the mask is cleared
    /// only on that second transition, so a run with the timer still asserting
    /// spends no hypervisor call here.
    ///
    /// The mask is also cleared when the guest masks the timer with `IMASK`
    /// while it is still expired: the guest then never takes the interrupt, and
    /// leaving the mask set would make every run return another activation
    /// exit. QEMU's `hvf_sync_vtimer` (`target/arm/hvf/hvf.c`) lowers the line
    /// and clears the mask on the same two conditions.
    pub fn on_exit(
        &mut self,
        activated: bool,
        source: &dyn TimerSource,
        mask: &dyn TimerMask,
        line: &dyn TimerLine,
    ) -> Result<()> {
        if activated {
            self.mask = Mask::Delivered;
        }
        if self.mask != Mask::Delivered {
            return Ok(());
        }
        let registers = source.timer_registers()?;
        let asserted = registers.asserts_line();
        line.set_timer_line(asserted)?;
        if !asserted {
            mask.mask_vtimer(false)?;
            self.mask = Mask::Unmasked;
        }
        Ok(())
    }
}

impl Default for TimerDelivery {
    fn default() -> Self {
        TimerDelivery::new()
    }
}

impl fmt::Debug for TimerDelivery {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("TimerDelivery")
            .field("mask", &self.mask)
            .finish()
    }
}

#[cfg(test)]
mod tests {
    use std::cell::{Cell, RefCell};

    use super::*;

    /// The three calls E2a stubs: the counter reading, the offset and the
    /// timer registers.
    struct StubSource {
        host: Cell<u64>,
        /// Ticks the counter advances on each reading.
        step: u64,
        offset: u64,
        registers: Cell<TimerRegisters>,
        reads: Cell<u32>,
    }

    impl StubSource {
        fn new(host: u64, step: u64, registers: TimerRegisters) -> Self {
            StubSource {
                host: Cell::new(host),
                step,
                offset: 0,
                registers: Cell::new(registers),
                reads: Cell::new(0),
            }
        }
    }

    impl TimerSource for StubSource {
        fn host_counter(&self) -> Instant {
            let now = self.host.get();
            self.host.set(now.saturating_add(self.step));
            self.reads.set(self.reads.get() + 1);
            Instant::default().saturating_add_ticks(now)
        }

        fn vtimer_offset(&self) -> std::result::Result<u64, HvError> {
            Ok(self.offset)
        }

        fn timer_registers(&self) -> std::result::Result<TimerRegisters, HvError> {
            self.reads.set(self.reads.get() + 1);
            Ok(self.registers.get())
        }
    }

    struct StubMask {
        calls: RefCell<Vec<bool>>,
    }

    impl StubMask {
        fn new() -> Self {
            StubMask {
                calls: RefCell::new(Vec::new()),
            }
        }

        fn calls(&self) -> Vec<bool> {
            self.calls.borrow().clone()
        }
    }

    impl TimerMask for StubMask {
        fn mask_vtimer(&self, masked: bool) -> std::result::Result<(), HvError> {
            self.calls.borrow_mut().push(masked);
            Ok(())
        }
    }

    #[derive(Default)]
    struct StubLine {
        calls: RefCell<Vec<bool>>,
    }

    impl StubLine {
        fn calls(&self) -> Vec<bool> {
            self.calls.borrow().clone()
        }
    }

    impl TimerLine for StubLine {
        fn set_timer_line(&self, asserted: bool) -> Result<()> {
            self.calls.borrow_mut().push(asserted);
            Ok(())
        }
    }

    /// A timer whose park cost is ten ticks of a 24 MHz counter.
    fn timer() -> VirtualTimer {
        VirtualTimer::new(
            Timebase::new(24_000_000, 125, 3),
            ParkCost::new(Ticks::new(10_000)),
        )
        .expect("the host creates a condition")
    }

    fn armed(compare_value: u64) -> TimerRegisters {
        TimerRegisters {
            compare_value,
            control: CNTV_CTL_ENABLE,
        }
    }

    #[test]
    fn the_guest_counter_is_the_host_counter_less_the_offset() {
        let host = Instant::default().saturating_add_ticks(1_000);
        assert_eq!(VirtualTimer::guest_counter(host, 250), 750);
        assert_eq!(VirtualTimer::guest_counter(Instant::default(), 250), 0);
    }

    #[test]
    fn a_deadline_inside_the_park_cost_spins_and_one_outside_it_waits() {
        let near = armed(5_000);
        let far = armed(20_000);
        assert!(matches!(timer().park(near, 0), Park::Spin(_)));
        assert!(matches!(timer().park(near, 4_999), Park::Spin(_)));
        assert!(matches!(timer().park(far, 0), Park::Wait(d) if d > Duration::ZERO));
    }

    #[test]
    fn a_clear_enable_has_no_deadline_and_bounds_the_park() {
        let registers = TimerRegisters {
            compare_value: 5_000,
            control: 0,
        };
        assert_eq!(
            timer().park(registers, 0),
            Park::Bounded(UNARMED_TIMER_PARK)
        );
    }

    #[test]
    fn a_masked_timer_parks_until_a_notification_even_when_it_asserts() {
        let asserting = TimerRegisters {
            compare_value: 10,
            control: CNTV_CTL_ENABLE | CNTV_CTL_IMASK | CNTV_CTL_ISTATUS,
        };
        assert!(asserting.is_asserting_at(10));
        assert!(!asserting.asserts_line());
        assert_eq!(timer().park(asserting, 10), Park::Indefinite);

        let far = TimerRegisters {
            compare_value: 10_000_000,
            control: CNTV_CTL_ENABLE | CNTV_CTL_IMASK,
        };
        assert_eq!(timer().park(far, 0), Park::Indefinite);
    }

    #[test]
    fn a_masked_timer_that_already_expired_does_not_spin_or_expire() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        // The deadline has passed and the guest masked the line, so no expiry
        // can be delivered: the wait must block until the signal, with no spin
        // and no `Expired` answer.
        let timer = Arc::new(timer());
        let source = StubSource::new(
            0,
            0,
            TimerRegisters {
                compare_value: 0,
                control: CNTV_CTL_ENABLE | CNTV_CTL_IMASK | CNTV_CTL_ISTATUS,
            },
        );
        let ready = Arc::new(AtomicBool::new(false));
        let signaller = Arc::clone(&timer);
        let flag = Arc::clone(&ready);
        let thread = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(20));
            flag.store(true, Ordering::SeqCst);
            signaller.signal(0).expect("the signal is made");
        });
        let start = std::time::Instant::now();
        let wake = timer
            .wait(0, &source, &|| ready.load(Ordering::SeqCst))
            .expect("the wait is made");
        thread.join().expect("the signaller finishes");
        assert_eq!(wake, Wake::Woken);
        assert!(start.elapsed() >= Duration::from_millis(15));
    }

    #[test]
    fn a_guest_that_masks_a_live_expiry_gets_the_mask_cleared() {
        // The guest set `IMASK` while the timer is expired, so it will never
        // take this interrupt: the line is lowered and the mask cleared, or
        // every run would return another activation exit.
        let mut delivery = TimerDelivery::new();
        let mask = StubMask::new();
        let line = StubLine::default();
        let live = StubSource::new(
            0,
            0,
            TimerRegisters {
                compare_value: 10,
                control: CNTV_CTL_ENABLE | CNTV_CTL_ISTATUS,
            },
        );
        delivery.ensure_masked(&mask).expect("the mask is set");
        delivery
            .on_exit(true, &live, &mask, &line)
            .expect("the expiry is recorded");
        assert!(delivery.is_masked());

        live.registers.set(TimerRegisters {
            compare_value: 10,
            control: CNTV_CTL_ENABLE | CNTV_CTL_IMASK | CNTV_CTL_ISTATUS,
        });
        delivery
            .on_exit(false, &live, &mask, &line)
            .expect("the exit is recorded");
        assert!(!delivery.is_masked());
        assert_eq!(line.calls(), vec![true, false]);
        assert_eq!(mask.calls(), vec![true, false]);
    }

    #[test]
    fn only_an_enabled_unmasked_expired_timer_asserts_the_line() {
        let asserting = TimerRegisters {
            compare_value: 10,
            control: CNTV_CTL_ENABLE | CNTV_CTL_ISTATUS,
        };
        assert!(asserting.asserts_line());
        let masked = TimerRegisters {
            control: CNTV_CTL_ENABLE | CNTV_CTL_IMASK | CNTV_CTL_ISTATUS,
            ..asserting
        };
        assert!(!masked.asserts_line());
        let live = TimerRegisters {
            control: CNTV_CTL_ENABLE,
            ..asserting
        };
        assert!(!live.asserts_line());
    }

    #[test]
    fn a_spin_that_passes_the_deadline_ends_the_wait_without_a_park() {
        let timer = timer();
        // Ten ticks of park cost, and a deadline four ticks ahead, reached on
        // the fifth counter reading.
        let source = StubSource::new(100, 1, armed(104));
        let wake = timer.wait(0, &source, &|| false).expect("the wait is made");
        assert_eq!(wake, Wake::Expired);
        assert_eq!(timer.round_trips(), 0);
        assert!(source.reads.get() >= 5);
    }

    #[test]
    fn a_signal_ends_a_park_whose_deadline_is_a_minute_away() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        let timer = Arc::new(timer());
        // A deadline a minute out in a 24 MHz timebase.
        let source = StubSource::new(0, 0, armed(24_000_000 * 60));
        let ready = Arc::new(AtomicBool::new(false));
        let signaller = Arc::clone(&timer);
        let flag = Arc::clone(&ready);
        let thread = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(20));
            flag.store(true, Ordering::SeqCst);
            signaller.signal(0).expect("the signal is made");
        });
        let start = std::time::Instant::now();
        let wake = timer
            .wait(0, &source, &|| ready.load(Ordering::SeqCst))
            .expect("the wait is made");
        thread.join().expect("the signaller finishes");
        assert_eq!(wake, Wake::Woken);
        assert!(timer.round_trips() >= 1);
        assert!(start.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn a_signal_wakes_the_vcpu_it_names_and_no_other() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        // Two vCPUs park on a masked timer, which has no deadline of its own,
        // so only a signal ends either wait. The signal names vCPU 1: it must
        // end that wait and leave vCPU 0 asleep, or a call would reach the
        // wrong core and the target would wait out its bound.
        let timer = Arc::new(timer().with_vcpus(2).expect("two conditions"));
        let first = Arc::new(AtomicBool::new(false));
        let second = Arc::new(AtomicBool::new(false));
        let (woken, wakes) = std::sync::mpsc::channel();
        let parks: Vec<std::thread::JoinHandle<()>> = [0_u32, 1]
            .into_iter()
            .map(|index| {
                let timer = Arc::clone(&timer);
                let ready = Arc::clone(if index == 0 { &first } else { &second });
                let woken = woken.clone();
                std::thread::spawn(move || {
                    // The registers never change and the counter never
                    // advances, so the park has no deadline to end on.
                    let source = StubSource::new(
                        0,
                        0,
                        TimerRegisters {
                            compare_value: 0,
                            control: CNTV_CTL_ENABLE | CNTV_CTL_IMASK,
                        },
                    );
                    let wake = timer
                        .wait(index, &source, &|| ready.load(Ordering::SeqCst))
                        .expect("the wait is made");
                    woken.send((index, wake)).expect("the test listens");
                })
            })
            .collect();
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while timer.round_trips() < 2 && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(
            timer.round_trips() >= 2,
            "both vCPUs reached their conditions"
        );

        second.store(true, Ordering::SeqCst);
        timer.signal(1).expect("the signal is made");
        let (index, wake) = wakes
            .recv_timeout(Duration::from_secs(2))
            .expect("the named vCPU wakes");
        assert_eq!(index, 1);
        assert_eq!(wake, Wake::Woken);
        assert!(wakes.try_recv().is_err(), "the other vCPU is still parked");

        first.store(true, Ordering::SeqCst);
        timer.signal(0).expect("the second signal");
        let (index, _) = wakes
            .recv_timeout(Duration::from_secs(2))
            .expect("the other vCPU wakes");
        assert_eq!(index, 0);
        for park in parks {
            park.join().expect("a parked carrier");
        }
    }

    #[test]
    fn a_signal_for_a_vcpu_the_timer_does_not_carry_is_refused() {
        let timer = timer();
        assert!(timer.signal(1).is_err(), "one condition serves vCPU 0");
        assert!(
            timer
                .wait(1, &StubSource::new(0, 0, armed(10)), &|| false)
                .is_err()
        );
    }

    #[test]
    fn a_park_that_ends_by_its_timeout_re_reads_the_registers() {
        // The host counter starts at 0 and advances 5_000 ticks per reading.
        // The register read that plans the park answers a deadline 11_000
        // ticks out; the read that follows it answers the guest moving the
        // deadline to 12_000. The timeout elapses at 5_000 with no expiry
        // due, so the answer is the re-read, not the timeout.
        struct MovingSource {
            reads: Cell<u32>,
        }

        impl TimerSource for MovingSource {
            fn host_counter(&self) -> Instant {
                let reads = self.reads.get();
                self.reads.set(reads + 1);
                Instant::default().saturating_add_ticks(u64::from(reads) * 5_000)
            }

            fn vtimer_offset(&self) -> std::result::Result<u64, HvError> {
                Ok(0)
            }

            fn timer_registers(&self) -> std::result::Result<TimerRegisters, HvError> {
                let compare_value = if self.reads.get() <= 1 {
                    11_000
                } else {
                    12_000
                };
                Ok(armed(compare_value))
            }
        }

        let timer = timer();
        let source = MovingSource {
            reads: Cell::new(0),
        };
        let wake = timer.wait(0, &source, &|| false).expect("the wait is made");
        assert_eq!(wake, Wake::Woken);
        assert_eq!(timer.round_trips(), 1);
    }

    #[test]
    fn a_park_that_ends_by_its_timeout_reports_the_arrived_deadline() {
        // The same park, with the counter at the deadline on the reading that
        // follows the one that planned it: the timeout elapses because the
        // timer reached its deadline, and the re-read says so.
        struct ArrivingSource {
            reads: Cell<u32>,
        }

        impl TimerSource for ArrivingSource {
            fn host_counter(&self) -> Instant {
                let reads = self.reads.get();
                self.reads.set(reads + 1);
                let counter = if reads == 0 { 0 } else { 20_000 };
                Instant::default().saturating_add_ticks(counter)
            }

            fn vtimer_offset(&self) -> std::result::Result<u64, HvError> {
                Ok(0)
            }

            fn timer_registers(&self) -> std::result::Result<TimerRegisters, HvError> {
                Ok(armed(20_000))
            }
        }

        let timer = timer();
        let source = ArrivingSource {
            reads: Cell::new(0),
        };
        let wake = timer.wait(0, &source, &|| false).expect("the wait is made");
        assert_eq!(wake, Wake::Expired);
        assert_eq!(timer.round_trips(), 1);
    }

    #[test]
    fn a_bound_that_elapses_reads_the_registers_again() {
        // A clear `ENABLE` gives the wait no deadline, so it parks for the
        // one-second bound. This source answers clear `ENABLE` while the
        // bound is planned and an expired, enabled timer afterwards, so the
        // wait answers `Expired` only if it read the registers once the
        // bound had elapsed: trusting the planning read would park a second
        // time, which the round-trip count catches.
        struct BoundSource {
            reads: Cell<u32>,
            planning_reads: Cell<u32>,
        }

        impl TimerSource for BoundSource {
            fn host_counter(&self) -> Instant {
                let reads = self.reads.get();
                self.reads.set(reads + 1);
                Instant::default()
            }

            fn vtimer_offset(&self) -> std::result::Result<u64, HvError> {
                Ok(0)
            }

            fn timer_registers(&self) -> std::result::Result<TimerRegisters, HvError> {
                let reads = self.reads.get();
                self.reads.set(reads + 1);
                if self.planning_reads.get() == 0 {
                    self.planning_reads.set(reads + 1);
                    return Ok(TimerRegisters {
                        compare_value: 0,
                        control: 0,
                    });
                }
                Ok(armed(0))
            }
        }

        let timer = timer();
        let source = BoundSource {
            reads: Cell::new(0),
            planning_reads: Cell::new(0),
        };
        let wake = timer.wait(0, &source, &|| false).expect("the wait is made");
        assert_eq!(wake, Wake::Expired);
        // One round trip: the bound, and no second park from a stale read.
        assert_eq!(timer.round_trips(), 1);
        // The counter read and the register read that planned the bound.
        assert_eq!(source.planning_reads.get(), 2);
        // A counter read and a register read once the bound elapsed.
        assert!(
            source.reads.get() >= source.planning_reads.get() + 2,
            "the registers were read {} times around a planning read at {}",
            source.reads.get(),
            source.planning_reads.get()
        );
    }

    #[test]
    fn setting_the_mask_once_keeps_the_next_run_from_setting_it_again() {
        let mut delivery = TimerDelivery::new();
        let mask = StubMask::new();
        let line = StubLine::default();
        let asserting = StubSource::new(
            0,
            0,
            TimerRegisters {
                compare_value: 10,
                control: CNTV_CTL_ENABLE | CNTV_CTL_ISTATUS,
            },
        );

        assert!(!delivery.is_masked());
        delivery.ensure_masked(&mask).expect("the mask is set");
        delivery
            .ensure_masked(&mask)
            .expect("the mask is already set");
        assert!(delivery.is_masked());
        assert_eq!(mask.calls(), vec![true]);

        delivery
            .on_exit(true, &asserting, &mask, &line)
            .expect("the expiry is recorded");
        assert_eq!(line.calls(), vec![true]);

        // The guest has not handled the interrupt yet, so nothing changes and
        // no hypervisor call is spent.
        delivery
            .on_exit(false, &asserting, &mask, &line)
            .expect("the second exit is recorded");
        assert_eq!(line.calls(), vec![true, true]);
        assert_eq!(mask.calls(), vec![true]);
    }

    #[test]
    fn the_mask_is_cleared_only_once_the_guest_handled_the_expiry() {
        let mut delivery = TimerDelivery::new();
        let mask = StubMask::new();
        let line = StubLine::default();
        let source = StubSource::new(
            0,
            0,
            TimerRegisters {
                compare_value: 10,
                control: CNTV_CTL_ENABLE | CNTV_CTL_ISTATUS,
            },
        );
        delivery.ensure_masked(&mask).expect("the mask is set");
        delivery
            .on_exit(true, &source, &mask, &line)
            .expect("the expiry is recorded");
        assert!(delivery.is_masked());

        // The guest reprogrammed the timer, so `ENABLE` alone is left.
        source.registers.set(TimerRegisters {
            compare_value: 1_000_000,
            control: CNTV_CTL_ENABLE,
        });
        delivery
            .on_exit(false, &source, &mask, &line)
            .expect("the exit is recorded");
        assert!(!delivery.is_masked());
        assert_eq!(line.calls(), vec![true, false]);
        assert_eq!(mask.calls(), vec![true, false]);

        // The next run arms it again, which is the one set a handled expiry
        // costs.
        delivery.ensure_masked(&mask).expect("the mask is set");
        assert_eq!(mask.calls(), vec![true, false, true]);
    }
}
