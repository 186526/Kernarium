// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/jit/jit_arena.hpp"
#include "cpu/arm64/jit/v2/v2_abi.hpp"
#include "cpu/arm64/jit/v2/v2_fixups.hpp"
#include "memory/tlb.hpp"

#include <cstddef>
#include <cstdint>
#include <span>

namespace uml::cpu::arm64::jit::v2 {

/* An arena's slabs for v2 are as large as the range of B, so that the thunk
 * copy at a slab's start is within reach of every unit in it (the design's
 * 64 MiB: half of B's 128 MiB, with the whole slab between a unit and it). */
inline constexpr std::size_t slab_bytes = std::size_t{64} * 1024 * 1024;

/* The code every slab of a v2 arena begins with: the exits of units. */
[[nodiscard]] std::span<const std::uint32_t> thunk_words() noexcept;

/* Makes `arena` a v2 arena: slabs of slab_bytes, each with the thunks. */
inline void use_slabs(jit::detail::ExecutableArena &arena) noexcept
{
	arena.enable_slabs(thunk_words(), slab_bytes);
}

enum class InstallStatus : std::uint8_t {
	installed,
	/* The arena has no room for the unit. */
	arena_full,
	/* A displacement of the unit does not reach: the unit is refused and
	 * none of it is stored. An arena without slabs has no thunks to reach. */
	out_of_reach,
};

struct Installed final {
	const void *code{};
	InstallStatus status{InstallStatus::arena_full};
};

/* Places the unit `words` in `arena`, resolves its fixups for that place and
 * the thunk copy of its slab, and stores it. `words` hold the resolved unit
 * afterwards. */
[[nodiscard]] Installed install(jit::detail::ExecutableArena &arena,
				std::span<std::uint32_t> words,
				const FixupTable &fixups) noexcept;

/* Runs the unit of `length` instructions at `code`: a dispatch enters at its
 * charge with the dispatch's budget, and the AOT step (`step`) past it with a
 * budget no charge can empty, so that it retires exactly the unit's own
 * instructions and never chains. Returns pack_jit_result(event, retired). */
[[nodiscard]] std::uint64_t enter(::uml::cpu::arm64::CpuState &cpu,
				  ::uml::memory::Tlb &tlb, const void *code,
				  std::size_t length, bool step) noexcept;

} // namespace uml::cpu::arm64::jit::v2

extern "C" {
/* Runs the unit at `entry` on `cpu` and returns pack_jit_result(event,
 * retired): see v2_trampolines.S. The first word of a unit is its charge, so
 * a dispatch enters at the unit with dispatch_budget for both budgets and the
 * AOT step at charge_bytes with step_budget and step_b0(). */
[[nodiscard]] std::uint64_t uml_arm64_jit_v2_enter(
	::uml::cpu::arm64::CpuState *cpu, ::uml::memory::Tlb *tlb,
	const void *entry, std::int64_t budget, std::int64_t b0) noexcept;
}
