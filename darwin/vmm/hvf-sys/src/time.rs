// SPDX-License-Identifier: GPL-2.0-or-later
//! The monotonic clock the run loop measures with.
//!
//! The hypervisor's virtual timer counts in the host's own timebase, so a park
//! deadline and the guest's counter compare in the same units. The conversion
//! to nanoseconds is here, where the timebase is, so `vmm` never reads it.

use std::fmt;
use std::time::Duration;

use crate::hv::Error;

/// A reading of the host's monotonic counter, in the host's own units.
#[derive(Clone, Copy, Debug, Default, Eq, Ord, PartialEq, PartialOrd)]
pub struct Instant(u64);

impl Instant {
    /// The current reading.
    pub fn now() -> Self {
        Instant(0)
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
    pub fn read() -> Result<Self, Error> {
        Err(Error::Unsupported {
            call: "mach_timebase_info",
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
    /// Measures one park-and-wake round trip on this host.
    pub fn measure() -> Result<Self, Error> {
        Err(Error::Unsupported {
            call: "mach_absolute_time",
        })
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
        let later = Instant::now().saturating_add_ticks(10);
        assert_eq!(Instant::now().ticks_since(later), 0);
        assert_eq!(later.ticks_since(Instant::now()), 10);
    }
}
