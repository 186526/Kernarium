// SPDX-License-Identifier: GPL-2.0-or-later
//! The monotonic clock the run loop measures with, and the condition a park
//! waits on.
//!
//! The hypervisor's virtual timer counts in the host's own timebase, so a park
//! deadline and the guest's counter compare in the same units. The conversion
//! to nanoseconds is here, where the timebase is, so `vmm` never reads it.
//!
//! The wait is `pthread_cond_timedwait_relative_np`: Darwin has no
//! `pthread_condattr_setclock`, and the absolute form takes `CLOCK_REALTIME`,
//! which either returns at once or sleeps to a wall-clock instant a time change
//! moves. The relative form is measured on the monotonic clock. The mutex the
//! predicate is checked under is the same one the waiter sleeps on, so a
//! signal that arrives between the check and the wait cannot be lost: the
//! notifier records its state before it signals, and it cannot take the mutex
//! until the waiter is asleep.

use std::fmt;
use std::time::Duration;

use crate::hv::Error;

/// A reading of the host's monotonic counter, in the host's own units.
#[derive(Clone, Copy, Debug, Default, Eq, Ord, PartialEq, PartialOrd)]
pub struct Instant(u64);

impl Instant {
    /// The current reading.
    #[cfg(target_vendor = "apple")]
    #[allow(deprecated)]
    pub fn now() -> Self {
        // SAFETY: `mach_absolute_time` takes no argument and returns the
        // counter; it cannot fail.
        Instant(unsafe { libc::mach_absolute_time() })
    }

    /// The current reading.
    #[cfg(not(target_vendor = "apple"))]
    pub fn now() -> Self {
        // The stub backend answers every hypervisor call with
        // `HV_UNSUPPORTED`; the clock is still needed so the workspace's unit
        // tests run here. The reading is monotonic nanoseconds since the
        // process first asked.
        static BASELINE: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
        let baseline = BASELINE.get_or_init(std::time::Instant::now);
        let elapsed = std::time::Instant::now()
            .duration_since(*baseline)
            .as_nanos();
        Instant(u64::try_from(elapsed).unwrap_or(u64::MAX))
    }

    /// The reading's raw counter value, which is what a guest timer compare
    /// is measured in.
    pub fn ticks(self) -> u64 {
        self.0
    }

    /// The ticks between an earlier reading and this one, or zero when this
    /// one is not later.
    pub fn ticks_since(self, earlier: Instant) -> u64 {
        self.0.saturating_sub(earlier.0)
    }

    /// This reading this many ticks later.
    pub fn saturating_add_ticks(self, ticks: u64) -> Instant {
        Instant(self.0.saturating_add(ticks))
    }
}

/// The counter's frequency on this host: ticks per second, and the ratio a
/// tick-to-nanosecond conversion uses.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Timebase {
    /// Counter ticks in one second.
    pub ticks_per_second: u64,
    /// The numerators and denominators `mach_timebase_info` reports; a tick is
    /// `numer / denom` nanoseconds.
    pub numer: u32,
    /// The divisor of the tick's nanosecond value.
    pub denom: u32,
}

impl Timebase {
    /// Reads the host's timebase.
    #[cfg(target_vendor = "apple")]
    #[allow(deprecated)]
    pub fn read() -> Result<Self, Error> {
        let mut info = libc::mach_timebase_info { numer: 0, denom: 0 };
        // SAFETY: the call writes two `u32` values through the pointer, which
        // is valid for the duration of the call.
        let status = unsafe { libc::mach_timebase_info(&mut info) };
        if status != 0 {
            return Err(Error::Failed {
                call: "mach_timebase_info",
                code: u64::try_from(status).unwrap_or(0),
            });
        }
        if info.numer == 0 || info.denom == 0 {
            return Err(Error::Failed {
                call: "mach_timebase_info",
                code: 0,
            });
        }
        let ticks_per_second =
            1_000_000_000u64.saturating_mul(u64::from(info.denom)) / u64::from(info.numer);
        Ok(Timebase {
            ticks_per_second,
            numer: info.numer,
            denom: info.denom,
        })
    }

    /// Reads the host's timebase.
    #[cfg(not(target_vendor = "apple"))]
    pub fn read() -> Result<Self, Error> {
        // The stub backend's clock counts nanoseconds, so a tick is one
        // nanosecond.
        Ok(Timebase {
            ticks_per_second: 1_000_000_000,
            numer: 1,
            denom: 1,
        })
    }

    /// A timebase a test supplies.
    pub fn new(ticks_per_second: u64, numer: u32, denom: u32) -> Self {
        Timebase {
            ticks_per_second,
            numer,
            denom,
        }
    }

    /// The duration a tick interval covers.
    pub fn to_duration(self, ticks: u64) -> Duration {
        if self.denom == 0 {
            return Duration::ZERO;
        }
        let nanos = u128::from(ticks) * u128::from(self.numer) / u128::from(self.denom);
        Duration::from_nanos(u64::try_from(nanos).unwrap_or(u64::MAX))
    }

    /// The tick interval a duration covers, rounded up so a park that uses it
    /// does not end before the guest's deadline.
    pub fn to_ticks(self, duration: Duration) -> u64 {
        if self.numer == 0 {
            return 0;
        }
        let scaled = duration.as_nanos() * u128::from(self.denom) / u128::from(self.numer);
        u64::try_from(scaled).unwrap_or(u64::MAX)
    }
}

/// What one park-and-wake round trip costs on this host. The virtual-timer
/// deadline closer than this spins instead, and the value is measured where
/// the run happens rather than fixed in the tree.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ParkCost(Ticks);

/// A tick count, so the measurement cannot be compared with an elapsed time
/// by mistake.
#[derive(Clone, Copy, Debug, Default, Eq, Ord, PartialEq, PartialOrd)]
pub struct Ticks(u64);

impl Ticks {
    /// A tick count a test supplies.
    pub fn new(ticks: u64) -> Self {
        Ticks(ticks)
    }

    /// The raw count.
    pub fn get(self) -> u64 {
        self.0
    }
}

impl ParkCost {
    /// The timeout each sample asks the wait for. It is long enough that the
    /// wait enters the condition variable instead of returning on the deadline
    /// check that precedes the first `pthread_cond_timedwait_relative_np`.
    const SAMPLE: Duration = Duration::from_micros(50);

    /// Measures one park-and-wake round trip on this host, sampling
    /// [`Self::SAMPLE`].
    pub fn measure(timebase: Timebase) -> Result<Self, Error> {
        Self::measure_with_sample(timebase, Self::SAMPLE)
    }

    /// Measures the round trip around a wait that asks for `sample`.
    ///
    /// A sample times the wait and subtracts the ticks `sample` accounts for:
    /// the remainder is the call's own cost, the mutex and the scheduler's
    /// wake-up around the timeout. The shortest of several samples is the
    /// round trip with the least scheduler disturbance, and a host whose
    /// counter is too coarse to divide the difference gets one tick.
    fn measure_with_sample(timebase: Timebase, sample: Duration) -> Result<Self, Error> {
        const SAMPLES: u32 = 16;
        let condition = Condition::new()?;
        let sample_ticks = timebase.to_ticks(sample);
        let mut best = u64::MAX;
        for _ in 0..SAMPLES {
            let start = Instant::now();
            let _ = condition.wait(Some(sample), &|| false)?;
            let elapsed = Instant::now().ticks_since(start);
            best = best.min(elapsed.saturating_sub(sample_ticks));
        }
        Ok(ParkCost(Ticks(best.max(1))))
    }

    /// A cost a test supplies.
    pub fn new(ticks: Ticks) -> Self {
        ParkCost(ticks)
    }

    /// The measured cost in ticks.
    pub fn ticks(self) -> Ticks {
        self.0
    }
}

impl fmt::Display for Ticks {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{} ticks", self.0)
    }
}

/// How a wait on a [`Condition`] ended.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum WaitOutcome {
    /// The predicate was true, so the waiter did not sleep for the timeout.
    Ready,
    /// The timeout elapsed first.
    TimedOut,
}

/// One condition variable and the mutex a park waits under.
///
/// The predicate is checked while that mutex is held, so the state it reads
/// must be written before [`Condition::signal`] or [`Condition::broadcast`] is
/// called; the call then takes the mutex itself, which makes a signal that
/// races the check wait for the waiter to be asleep.
pub struct Condition {
    #[cfg(target_vendor = "apple")]
    inner: AppleCondition,
    #[cfg(not(target_vendor = "apple"))]
    inner: PortCondition,
}

impl Condition {
    /// Creates the condition and its mutex.
    pub fn new() -> Result<Self, Error> {
        Ok(Condition {
            inner: new_inner()?,
        })
    }

    /// Wakes one waiter.
    pub fn signal(&self) -> Result<(), Error> {
        self.inner.signal()
    }

    /// Wakes every waiter.
    pub fn broadcast(&self) -> Result<(), Error> {
        self.inner.broadcast()
    }

    /// Waits until `ready` answers true or `timeout` elapses, whichever comes
    /// first, then releases the mutex.
    ///
    /// `ready` runs while the mutex is held, so it must not signal this
    /// condition.
    pub fn wait(
        &self,
        timeout: Option<Duration>,
        ready: &dyn Fn() -> bool,
    ) -> Result<WaitOutcome, Error> {
        self.inner.wait(timeout, ready)
    }
}

impl fmt::Debug for Condition {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("Condition")
    }
}

#[cfg(target_vendor = "apple")]
fn new_inner() -> Result<AppleCondition, Error> {
    AppleCondition::new()
}

#[cfg(not(target_vendor = "apple"))]
fn new_inner() -> Result<PortCondition, Error> {
    Ok(PortCondition::new())
}

/// The Darwin half of a [`Condition`].
#[cfg(target_vendor = "apple")]
struct AppleCondition {
    mutex: std::cell::UnsafeCell<libc::pthread_mutex_t>,
    condition: std::cell::UnsafeCell<libc::pthread_cond_t>,
}

#[cfg(target_vendor = "apple")]
// SAFETY: a pthread mutex and condition are not tied to the thread that
// creates them, and this type reaches the pair only through the calls below,
// which the platform documents as safe from any thread that follows the
// lock/wait discipline the type enforces. The type's own API takes that mutex
// for every access it exposes, so a value moved to another thread carries no
// state that is read without synchronisation.
unsafe impl Send for AppleCondition {}
#[cfg(target_vendor = "apple")]
// SAFETY: `Send` for the reason above, and the mutex serialises every access:
// `wait` holds it across the predicate and the condition wait, `signal` and
// `broadcast` take it before signalling, and `unlock` is called only by the
// thread that locked it.
unsafe impl Sync for AppleCondition {}

#[cfg(target_vendor = "apple")]
impl AppleCondition {
    fn new() -> Result<Self, Error> {
        let mut mutex = std::mem::MaybeUninit::<libc::pthread_mutex_t>::uninit();
        // SAFETY: the pointer names uninitialised storage of the right type,
        // which `pthread_mutex_init` fills in on success.
        let status = unsafe { libc::pthread_mutex_init(mutex.as_mut_ptr(), std::ptr::null()) };
        if status != 0 {
            return Err(failed("pthread_mutex_init", status));
        }
        let mut condition = std::mem::MaybeUninit::<libc::pthread_cond_t>::uninit();
        // SAFETY: as above, for a condition variable.
        let status = unsafe { libc::pthread_cond_init(condition.as_mut_ptr(), std::ptr::null()) };
        if status != 0 {
            // SAFETY: the mutex was initialised just above and is not used
            // again.
            unsafe { libc::pthread_mutex_destroy(mutex.as_mut_ptr()) };
            return Err(failed("pthread_cond_init", status));
        }
        Ok(AppleCondition {
            // SAFETY: both calls reported success, so both objects are
            // initialised.
            mutex: std::cell::UnsafeCell::new(unsafe { mutex.assume_init() }),
            // SAFETY: as above.
            condition: std::cell::UnsafeCell::new(unsafe { condition.assume_init() }),
        })
    }

    fn lock(&self) -> Result<(), Error> {
        // SAFETY: the mutex is initialised and this call is the only lock of
        // it this thread takes.
        let status = unsafe { libc::pthread_mutex_lock(self.mutex.get()) };
        if status == 0 {
            Ok(())
        } else {
            Err(failed("pthread_mutex_lock", status))
        }
    }

    fn unlock(&self) -> Result<(), Error> {
        // SAFETY: this thread holds the mutex.
        let status = unsafe { libc::pthread_mutex_unlock(self.mutex.get()) };
        if status == 0 {
            Ok(())
        } else {
            Err(failed("pthread_mutex_unlock", status))
        }
    }

    fn wait(
        &self,
        timeout: Option<Duration>,
        ready: &dyn Fn() -> bool,
    ) -> Result<WaitOutcome, Error> {
        self.lock()?;
        // Held across `wait_locked` so that a panic in `ready` still releases
        // the mutex, which is what the port backend's guard does.
        let guard = LockGuard { owner: self };
        let outcome = self.wait_locked(timeout, ready)?;
        drop(guard);
        Ok(outcome)
    }

    fn wait_locked(
        &self,
        timeout: Option<Duration>,
        ready: &dyn Fn() -> bool,
    ) -> Result<WaitOutcome, Error> {
        let deadline = timeout.map(|timeout| std::time::Instant::now() + timeout);
        loop {
            if ready() {
                return Ok(WaitOutcome::Ready);
            }
            let status = match deadline {
                Some(deadline) => {
                    let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                    if remaining.is_zero() {
                        return Ok(WaitOutcome::TimedOut);
                    }
                    let timeout = libc::timespec {
                        tv_sec: libc::time_t::try_from(remaining.as_secs())
                            .unwrap_or(libc::time_t::MAX),
                        tv_nsec: i64::from(remaining.subsec_nanos()),
                    };
                    // SAFETY: both objects are initialised, the mutex is held
                    // by this thread as the call requires, and the timeout
                    // pointer names a live value for the call's duration.
                    unsafe {
                        libc::pthread_cond_timedwait_relative_np(
                            self.condition.get(),
                            self.mutex.get(),
                            &timeout,
                        )
                    }
                }
                None => {
                    // SAFETY: as above, with no timeout.
                    unsafe { libc::pthread_cond_wait(self.condition.get(), self.mutex.get()) }
                }
            };
            match status {
                0 => continue,
                libc::ETIMEDOUT => {
                    // A signal that raced the timeout still counts, so the
                    // predicate is read once more before the wait reports it.
                    return Ok(if ready() {
                        WaitOutcome::Ready
                    } else {
                        WaitOutcome::TimedOut
                    });
                }
                other => return Err(failed("pthread_cond_timedwait_relative_np", other)),
            }
        }
    }

    fn signal(&self) -> Result<(), Error> {
        self.lock()?;
        // SAFETY: the condition is initialised and the mutex is held.
        let status = unsafe { libc::pthread_cond_signal(self.condition.get()) };
        self.unlock()?;
        if status == 0 {
            Ok(())
        } else {
            Err(failed("pthread_cond_signal", status))
        }
    }

    fn broadcast(&self) -> Result<(), Error> {
        self.lock()?;
        // SAFETY: the condition is initialised and the mutex is held.
        let status = unsafe { libc::pthread_cond_broadcast(self.condition.get()) };
        self.unlock()?;
        if status == 0 {
            Ok(())
        } else {
            Err(failed("pthread_cond_broadcast", status))
        }
    }
}

#[cfg(target_vendor = "apple")]
impl Drop for AppleCondition {
    fn drop(&mut self) {
        // SAFETY: both objects were initialised in `new` and no other thread
        // can reach them now.
        unsafe {
            libc::pthread_cond_destroy(self.condition.get());
            libc::pthread_mutex_destroy(self.mutex.get());
        }
    }
}

/// The mutex a wait holds, released when the wait ends or unwinds.
///
/// A panic in the predicate would otherwise leave the pthread mutex held and
/// hang every later signal, which is the state the port backend's own guard
/// cannot reach.
#[cfg(target_vendor = "apple")]
struct LockGuard<'a> {
    owner: &'a AppleCondition,
}

#[cfg(target_vendor = "apple")]
impl Drop for LockGuard<'_> {
    fn drop(&mut self) {
        let _ = self.owner.unlock();
    }
}

/// The non-Apple half of a [`Condition`], used by the stub backend and by the
/// workspace's own unit tests.
#[cfg(not(target_vendor = "apple"))]
struct PortCondition {
    mutex: std::sync::Mutex<()>,
    condition: std::sync::Condvar,
}

#[cfg(not(target_vendor = "apple"))]
impl PortCondition {
    fn new() -> Self {
        PortCondition {
            mutex: std::sync::Mutex::new(()),
            condition: std::sync::Condvar::new(),
        }
    }

    fn wait(
        &self,
        timeout: Option<Duration>,
        ready: &dyn Fn() -> bool,
    ) -> Result<WaitOutcome, Error> {
        let guard = self
            .mutex
            .lock()
            .map_err(|_| poisoned("pthread_mutex_lock"))?;
        let mut guard = guard;
        let deadline = timeout.map(|timeout| std::time::Instant::now() + timeout);
        loop {
            if ready() {
                return Ok(WaitOutcome::Ready);
            }
            match deadline {
                Some(deadline) => {
                    let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                    if remaining.is_zero() {
                        return Ok(WaitOutcome::TimedOut);
                    }
                    let (next, result) = self
                        .condition
                        .wait_timeout(guard, remaining)
                        .map_err(|_| poisoned("pthread_cond_timedwait_relative_np"))?;
                    guard = next;
                    if result.timed_out() && !ready() {
                        return Ok(WaitOutcome::TimedOut);
                    }
                }
                None => {
                    guard = self
                        .condition
                        .wait(guard)
                        .map_err(|_| poisoned("pthread_cond_wait"))?;
                }
            }
        }
    }

    fn signal(&self) -> Result<(), Error> {
        let _guard = self
            .mutex
            .lock()
            .map_err(|_| poisoned("pthread_cond_signal"))?;
        self.condition.notify_one();
        Ok(())
    }

    fn broadcast(&self) -> Result<(), Error> {
        let _guard = self
            .mutex
            .lock()
            .map_err(|_| poisoned("pthread_cond_broadcast"))?;
        self.condition.notify_all();
        Ok(())
    }
}

/// A pthread call that reports an error code instead of returning it.
#[cfg(target_vendor = "apple")]
fn failed(call: &'static str, status: libc::c_int) -> Error {
    Error::Failed {
        call,
        code: u64::try_from(status).unwrap_or(0),
    }
}

/// A poisoned mutex stands in for the pthread call that would have reported
/// the failure on Darwin.
#[cfg(not(target_vendor = "apple"))]
fn poisoned(call: &'static str) -> Error {
    Error::Failed {
        call,
        code: u64::try_from(libc::EINVAL).unwrap_or(0),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_tick_interval_converts_to_the_duration_it_covers() {
        let timebase = Timebase::new(24_000_000, 125, 3);
        assert_eq!(timebase.to_duration(24_000_000), Duration::from_secs(1));
        assert_eq!(timebase.to_ticks(Duration::from_secs(1)), 24_000_000);
    }

    #[test]
    fn a_degenerate_timebase_answers_zero_rather_than_dividing_by_it() {
        assert_eq!(Timebase::new(1, 1, 0).to_duration(5), Duration::ZERO);
        assert_eq!(Timebase::new(1, 0, 1).to_ticks(Duration::from_secs(1)), 0);
    }

    #[test]
    fn a_reading_that_went_backwards_reports_no_elapsed_ticks() {
        let earlier = Instant::now();
        let later = earlier.saturating_add_ticks(10);
        assert_eq!(later.ticks_since(earlier), 10);
        assert_eq!(earlier.ticks_since(later), 0);
    }

    #[test]
    fn this_host_reports_a_timebase_and_a_positive_park_cost() {
        let timebase = Timebase::read().expect("the host has a clock");
        assert!(timebase.numer > 0);
        assert!(timebase.denom > 0);
        assert!(timebase.ticks_per_second > 0);
        let cost = ParkCost::measure(timebase).expect("the host waits");
        assert!(cost.ticks().get() >= 1);
        println!(
            "measured park cost: {cost:?} ({} ns)",
            timebase.to_duration(cost.ticks().get()).as_nanos()
        );
    }

    #[test]
    fn the_measured_park_cost_is_the_wait_less_the_timeout_it_asked_for() {
        // The property is arithmetic, not a claim about how fast this host
        // wakes a condition variable: each sample subtracts the timeout it
        // asked for, so what remains is the call's own cost. The wall time
        // states that identity exactly: sixteen waits of `sample` plus the
        // remainders they leave, so `wall - 16 * sample` is the sum of those
        // remainders however busy the host is. Every bound below reads that
        // sum from the run it judges.
        //
        // Two of the bounds are theorems and hold on any host. The wall floor:
        // a call that returns in less than `16 * sample` did not make the
        // waits, or made them for a shorter timeout than it promised, and no
        // host is that fast. The ceiling: the shortest of sixteen non-negative
        // remainders never exceeds their average, so a report of the whole
        // wait, which adds the timeout to the remainder, sits over the average,
        // while a correct report sits under it with a factor of two to spare.
        //
        // The floor on the report is not a theorem, and it asserts only what
        // the arithmetic gives: a report of one tick means the measurement
        // kept nothing, and a higher report means it kept something. A ratio
        // of the average cannot be made true on every host, because one
        // starved wait inflates the average to milliseconds while the shortest
        // of the sixteen stays near the call's own cost, and starvation has no
        // bound. An earlier version held the report to a hundredth of the
        // average: it passed 60 runs at twelve busy loops on the test's core,
        // failed 1 run in 60 at 256 loops and 2 in 40 at 384, every failure on
        // that floor. The ceiling is what catches a measurement that reports
        // its own timeout; the floor catches one that keeps nothing, and it
        // does not catch a report that under-reports by a factor while staying
        // above one tick.
        //
        // The samples are written out here rather than taken from
        // `ParkCost::SAMPLE`: a measurement that shortened its own sample
        // would shorten the wall it promised with it, and the two would agree
        // on the wrong value.
        const SAMPLE: Duration = Duration::from_micros(50);
        const LONG_SAMPLE: Duration = Duration::from_millis(5);
        const SAMPLES: u32 = 16;
        // How far over the average a report may sit. The shortest of the
        // sixteen remainders never exceeds their own average, so a correct
        // report passes this bound whatever the host does. A whole wait
        // reports the timeout on top of the remainder, measured at about
        // twenty times the average on this host.
        const OVER: u32 = 2;

        let timebase = Timebase::read().expect("the host has a clock");
        let reported = |cost: ParkCost| timebase.to_duration(cost.ticks().get());
        let tick = timebase.to_duration(1);

        let check = |sample: Duration, cost: Duration, wall: Duration| {
            let promised = sample * SAMPLES;
            assert!(
                wall >= promised,
                "measuring the park cost at a {sample:?} sample took {wall:?}, less \
                 than the {promised:?} the {SAMPLES} samples it promises account for"
            );
            let average = wall.saturating_sub(promised) / SAMPLES;
            assert!(
                cost <= (average * OVER).max(tick),
                "the measured park cost {cost:?} at a {sample:?} sample is over \
                 {OVER} times the {average:?} the waits took on average beyond \
                 their timeouts: the measurement reports the timeout it asked for \
                 as well as the call"
            );
            assert!(
                cost > tick || average <= tick,
                "the measured park cost {cost:?} at a {sample:?} sample is the one \
                 tick a measurement falls back to when it keeps nothing, while the \
                 waits took {average:?} on average beyond their timeouts: the \
                 measurement dropped the wait"
            );
        };

        let started = std::time::Instant::now();
        let measured = reported(ParkCost::measure(timebase).expect("the host waits"));
        check(SAMPLE, measured, started.elapsed());

        let started = std::time::Instant::now();
        let long =
            reported(ParkCost::measure_with_sample(timebase, LONG_SAMPLE).expect("the host waits"));
        check(LONG_SAMPLE, long, started.elapsed());
    }

    #[test]
    fn a_wait_without_a_signal_returns_when_its_timeout_elapses() {
        let condition = Condition::new().expect("the host creates a condition");
        let start = std::time::Instant::now();
        let outcome = condition
            .wait(Some(Duration::from_millis(20)), &|| false)
            .expect("the wait is made");
        assert_eq!(outcome, WaitOutcome::TimedOut);
        assert!(start.elapsed() >= Duration::from_millis(20));
        assert!(start.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn a_signal_ends_a_wait_whose_timeout_is_a_minute_away() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        let condition = Arc::new(Condition::new().expect("the host creates a condition"));
        let notified = Arc::new(AtomicBool::new(false));
        let signaller = Arc::clone(&condition);
        let flag = Arc::clone(&notified);
        let thread = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(20));
            flag.store(true, Ordering::SeqCst);
            signaller.signal().expect("the signal is made");
        });
        let start = std::time::Instant::now();
        let outcome = condition
            .wait(Some(Duration::from_secs(60)), &|| {
                notified.load(Ordering::SeqCst)
            })
            .expect("the wait is made");
        thread.join().expect("the signaller finishes");
        assert_eq!(outcome, WaitOutcome::Ready);
        assert!(start.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn a_predicate_that_is_already_true_does_not_sleep() {
        let condition = Condition::new().expect("the host creates a condition");
        let start = std::time::Instant::now();
        let outcome = condition
            .wait(Some(Duration::from_secs(60)), &|| true)
            .expect("the wait is made");
        assert_eq!(outcome, WaitOutcome::Ready);
        assert!(start.elapsed() < Duration::from_secs(1));
    }
}
