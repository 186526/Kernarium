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
 * Progress: a sequence that succeeds without the bound must still succeed. If
 * a store-exclusive runs after the bound has cleared its reservation and
 * before any other exclusive, the guest was completing a sequence the bound
 * is too short for, so the site of its load-exclusive joins `long_sites`, and
 * a reservation opened at a site in the set is never cleared by the bound. The
 * set only ever grows (bits are never cleared, a collision only exempts more
 * sites) and lives in the vCPU's CpuState, which no executor, guest entry or
 * other vCPU's sequence resets. A sequence the bound cuts therefore fails once
 * at most, then runs exactly as it did before the bound; a reservation that is
 * abandoned never reaches a store-exclusive, so it never joins the set and the
 * bound keeps cutting it.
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

} // namespace reservation_life_detail

/* Whether the reservation opened at `site` has outlived the bound before and
 * was then completed, so that the bound leaves it alone. */
[[nodiscard]] constexpr bool reservation_site_is_long(
    const JitReservationLife &life, std::uint64_t site) noexcept {
  const auto bit = reservation_life_detail::filter_bit(site);
  return (life.long_sites[bit.word] & bit.mask) != 0U;
}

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
  auto &life = cpu.jit_reservation;
  if (!life.cleared)
    return;
  life.cleared = false;
  const auto bit = reservation_life_detail::filter_bit(life.cleared_site);
  life.long_sites[bit.word] |= bit.mask;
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
