// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/cpu_state.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <limits>

/*
 * How long a software reservation may stay open.
 *
 * A load-exclusive the executor runs itself opens a software reservation
 * (CpuState's exclusive fields), and while one is open every vCPU tracks its
 * stores and refuses AOT code. A guest that never completes the pair (a lock
 * stub whose fused run took a side exit and branched away) would hold that
 * for the rest of its quantum, so the executor ends a reservation that has
 * outlived a bound.
 *
 * The bound: the reservation is cleared at the first dispatch end that finds
 * it older than reservation_bound_dispatches dispatches or
 * reservation_bound_instructions guest instructions, counted from the end of
 * the dispatch that ran the load-exclusive. Which instructions came between
 * does not matter, so a call or a return is no different from any other
 * instruction. The count is of the executor's own dispatches (a load-exclusive
 * and a store-exclusive each end one), never of a side exit, which the
 * recursive-lock stub depends on: its side exit runs into a second
 * store-exclusive of the same reservation.
 *
 * Safety: clearing is what a store-exclusive's own failure does, so it can
 * only make a later store-exclusive fail, which the architecture allows at any
 * time. Nothing here keeps, restores or edits a monitor. Only a reservation
 * the executor opened itself in the run under way ages: a monitor a run was
 * handed (a host test's) is left as it is.
 *
 * Progress: a sequence that completes without the bound must still complete,
 * whatever runs between its slices. A reservation opened at a site in
 * `long_sites` is never cleared by the bound, so an attempt there runs
 * exactly as it did before the bound: its reservation stays open, AOT code
 * stays out, and its slice ends where it always ended. A site joins the set
 * on the first of two things the executor sees after a cut and before the
 * guest's next exclusive, CLREX or entry (`cleared` is that window):
 * - a store-exclusive runs: the guest was completing a sequence the bound is
 *   too short for;
 * - the slice ends (a tick: an instruction-budget or interrupt exit). A
 *   sequence under AOT code is charged tens of units per return once the cut
 *   lets AOT in, so its slice ends between the cut and its store-exclusive,
 *   and the entry that resumes it clears the monitor. Whether the same task
 *   comes back, on this vCPU or another, behind other tasks or signals, is
 *   not known and not needed: the site is marked here, at the tick.
 * One attempt that reaches the cut on a vCPU is therefore enough there, and a
 * task that is moved between vCPUs needs one on each. The set only ever grows
 * (bits are never cleared, a collision only exempts more sites) and lives in
 * the vCPU's CpuState, which no executor, guest entry or other vCPU's
 * sequence resets. The price is the abandoned reservation that a tick ends
 * before the guest's next exclusive: its site is exempt from then on and
 * costs what it cost before the bound. A reservation abandoned within its
 * slice, which is the lock stub's, is still cut every time.
 */

namespace uml::cpu::arm64 {

inline constexpr std::uint32_t reservation_bound_dispatches = 4;
inline constexpr std::uint32_t reservation_bound_instructions = 64;

namespace reservation_life_detail {

/* The bit of the filter that stands for `site`: a multiplicative hash of the
 * site's PC (key) to eight bits, four words of 64. */
struct FilterBit final {
  std::size_t word;
  std::uint64_t mask;
};

[[nodiscard]] constexpr FilterBit filter_bit(std::uint64_t site) noexcept {
  const auto hash = (site * 0x9e37'79b9'7f4a'7c15ULL) >> 56U;
  return {static_cast<std::size_t>(hash >> 6U),
          std::uint64_t{1} << (hash & 63U)};
}

[[nodiscard]] constexpr std::uint32_t saturating_add(
    std::uint32_t value, std::size_t amount) noexcept {
  constexpr std::size_t ceiling = std::numeric_limits<std::uint32_t>::max();
  return static_cast<std::uint32_t>(std::min<std::size_t>(
      ceiling, static_cast<std::size_t>(value) + amount));
}

/* The unanswered clearing, if any, is answered: its site joins the set. */
constexpr void answer_clearing(JitReservationLife &life) noexcept {
  if (!life.cleared)
    return;
  life.cleared = false;
  const auto bit = filter_bit(life.cleared_site);
  life.long_sites[bit.word] |= bit.mask;
}

} // namespace reservation_life_detail

/* Whether the reservation opened at `site` has outlived the bound before and
 * was then completed, so that the bound leaves it alone. */
[[nodiscard]] constexpr bool reservation_site_is_long(
    const JitReservationLife &life, std::uint64_t site) noexcept {
  const auto bit = reservation_life_detail::filter_bit(site);
  return (life.long_sites[bit.word] & bit.mask) != 0U;
}

/* The byte of CpuState that generated code stores zero to where the guest
 * clears its monitor (a CLREX, the end of a fused run). */
inline constexpr std::size_t reservation_cleared_offset =
    offsetof(CpuState, jit_reservation) +
    offsetof(JitReservationLife, cleared);

/* A load-exclusive at `site` opened a reservation. It ends the dispatch it
 * ran in, which does not age it. */
constexpr void note_reservation_opened(CpuState &cpu,
                                       std::uint64_t site) noexcept {
  auto &life = cpu.jit_reservation;
  life.site = site;
  life.open = true;
  life.fresh = true;
  life.cleared = false;
}

/* A store-exclusive ran. When the bound had cleared the reservation it
 * belonged to, the guest was completing a sequence longer than the bound. */
constexpr void note_store_exclusive(CpuState &cpu) noexcept {
  reservation_life_detail::answer_clearing(cpu.jit_reservation);
}

/* The slice ended in a tick with the clearing still unanswered: the sequence
 * the bound cut is long, or was abandoned for a long run. Either way the
 * bound leaves its site alone from now on. */
constexpr void note_tick(CpuState &cpu) noexcept {
  reservation_life_detail::answer_clearing(cpu.jit_reservation);
}

/* A dispatch that retired `retired` guest instructions ended with the
 * reservation still open. Clears the monitor, and says so, when the bound has
 * passed. */
[[nodiscard]] inline bool age_reservation(CpuState &cpu,
                                          std::size_t retired) noexcept {
  auto &life = cpu.jit_reservation;
  if (!life.open)
    return false;
  if (life.fresh) {
    life.fresh = false;
    life.dispatches = 0;
    life.instructions = 0;
    return false;
  }
  if (reservation_site_is_long(life, life.site))
    return false;
  life.dispatches =
      reservation_life_detail::saturating_add(life.dispatches, 1U);
  life.instructions =
      reservation_life_detail::saturating_add(life.instructions, retired);
  if (life.dispatches <= reservation_bound_dispatches &&
      life.instructions <= reservation_bound_instructions)
    return false;
  life.open = false;
  life.cleared = true;
  life.cleared_site = life.site;
  cpu.clear_exclusive_monitor();
  return true;
}

} // namespace uml::cpu::arm64
