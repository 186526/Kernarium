// SPDX-License-Identifier: GPL-2.0-or-later
//! The guest's virtual timer, and how long a parked vCPU waits.
//!
//! The guest programs `CNTV_CVAL_EL0` and `CNTV_CTL_EL0`, which the hypervisor
//! exposes as system registers. The counter itself is not one of them, so a
//! guest-counter reading is `mach_absolute_time()` minus the host's
//! `CNTVOFF_EL2`, which `hv_vcpu_get_vtimer_offset` returns. The comparison
//! stays in counter ticks; only the park timeout becomes a duration.
//!
//! A deadline closer than one park-and-wake round trip spins instead, and the
//! cost is measured on the host that runs the mode rather than fixed here.

use std::time::Duration;

use hvf_sys::time::{Instant, ParkCost, Ticks, Timebase};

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

/// Which branch a deadline takes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Park {
    /// The deadline is far enough away that a park-and-wake costs less than
    /// spinning.
    Wait(Duration),
    /// The deadline is closer than one park round trip, so the vCPU spins and
    /// re-reads the counter until it passes.
    Spin(Ticks),
    /// No deadline is armed, so the vCPU waits for a notification or a stop
    /// with a bound the registers are re-read at.
    Bounded(Duration),
}

/// The timer one vCPU keeps.
#[derive(Clone, Copy, Debug)]
pub struct VirtualTimer {
    timebase: Timebase,
    park_cost: ParkCost,
}

impl VirtualTimer {
    /// Builds the timer with the timebase and measured park cost of this host.
    pub fn new(timebase: Timebase, park_cost: ParkCost) -> Self {
        VirtualTimer {
            timebase,
            park_cost,
        }
    }

    /// The guest counter's reading: the host's, less the host's offset.
    pub fn guest_counter(host_now: Instant, vtimer_offset: u64) -> u64 {
        host_now.ticks().saturating_sub(vtimer_offset)
    }

    /// The branch a park takes for these registers and counter reading.
    pub fn park(&self, registers: TimerRegisters, counter: u64) -> Park {
        match registers.ticks_until_deadline(counter) {
            None => Park::Bounded(UNARMED_TIMER_PARK),
            Some(0) => Park::Spin(Ticks::new(0)),
            Some(ticks) => {
                let cost = self.park_cost.ticks();
                if ticks < cost.get() {
                    Park::Spin(cost)
                } else {
                    Park::Wait(self.timebase.to_duration(ticks))
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn timer() -> VirtualTimer {
        VirtualTimer::new(
            Timebase::new(24_000_000, 125, 3),
            ParkCost::new(Ticks::new(10_000)),
        )
    }

    #[test]
    fn the_guest_counter_is_the_host_counter_less_the_offset() {
        let host = Instant::now().saturating_add_ticks(1_000);
        assert_eq!(VirtualTimer::guest_counter(host, 250), 750);
        assert_eq!(VirtualTimer::guest_counter(Instant::now(), 250), 0);
    }

    #[test]
    fn a_deadline_inside_the_park_cost_spins_and_one_outside_it_waits() {
        let near = TimerRegisters {
            compare_value: 5_000,
            control: CNTV_CTL_ENABLE,
        };
        let far = TimerRegisters {
            compare_value: 20_000,
            control: CNTV_CTL_ENABLE,
        };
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
    fn a_masked_timer_that_asserts_still_has_a_deadline_of_zero() {
        let registers = TimerRegisters {
            compare_value: 10,
            control: CNTV_CTL_ENABLE | CNTV_CTL_IMASK,
        };
        assert!(registers.is_asserting_at(10));
        assert!(registers.is_masked());
        assert!(matches!(timer().park(registers, 10), Park::Spin(_)));
    }
}
