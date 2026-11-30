// SPDX-License-Identifier: GPL-2.0-or-later
#include "cpu/arm64/jit/v2/v2_runtime.hpp"

extern "C" {
/* The thunk and its layout table (v2_trampolines.S). */
extern const std::uint32_t uml_arm64_jit_v2_thunk[];
extern const std::uint32_t uml_arm64_jit_v2_thunk_layout[];
}

namespace uml::cpu::arm64::jit::v2 {

namespace {

/* The layout table's words: the thunk's size in bytes, then the offset of
 * each exit's entry, in this order. */
enum Layout : std::size_t {
	layout_bytes,
	layout_continued,
	layout_system_call,
	layout_memory_fault,
	layout_illegal,
	layout_breakpoint,
};

[[nodiscard]] bool exit_slot(Event event, std::size_t &slot) noexcept
{
	switch (event) {
	case Event::continued:
		slot = layout_continued;
		return true;
	case Event::system_call:
		slot = layout_system_call;
		return true;
	case Event::memory_fault:
		slot = layout_memory_fault;
		return true;
	case Event::illegal_instruction:
		slot = layout_illegal;
		return true;
	case Event::breakpoint:
		slot = layout_breakpoint;
		return true;
	default:
		return false;
	}
}

} // namespace

std::span<const std::uint32_t> thunk_words() noexcept
{
	return {uml_arm64_jit_v2_thunk,
		uml_arm64_jit_v2_thunk_layout[layout_bytes] / sizeof(std::uint32_t)};
}

bool thunk_has_exit(Event event) noexcept
{
	std::size_t slot{};
	return exit_slot(event, slot);
}

std::uint32_t thunk_exit_offset(Event event) noexcept
{
	std::size_t slot{};
	return exit_slot(event, slot) ? uml_arm64_jit_v2_thunk_layout[slot] : 0U;
}

Installed install(jit::detail::ExecutableArena &arena,
		  std::span<std::uint32_t> words,
		  const FixupTable &fixups) noexcept
{
	const auto place = arena.placement(words.size_bytes());
	if (!place)
		return {nullptr, InstallStatus::arena_full};
	/* Without slabs there is no thunk copy for the unit to branch to. */
	if (place.thunk == nullptr ||
	    !fixups.resolve(words, reinterpret_cast<std::uintptr_t>(place.code),
			    reinterpret_cast<std::uintptr_t>(place.thunk)))
		return {nullptr, InstallStatus::out_of_reach};
	const auto *code = arena.store(words);
	if (code != place.code)
		return {nullptr, InstallStatus::arena_full};
	return {code, InstallStatus::installed};
}

std::uint64_t enter(::uml::cpu::arm64::CpuState &cpu, ::uml::memory::Tlb &tlb,
		    const void *code, std::size_t length, bool step) noexcept
{
	if (!step)
		return uml_arm64_jit_v2_enter(&cpu, &tlb, code, dispatch_budget,
					      dispatch_budget);
	return uml_arm64_jit_v2_enter(
		&cpu, &tlb, static_cast<const std::byte *>(code) + charge_bytes,
		step_budget, step_b0(length));
}

} // namespace uml::cpu::arm64::jit::v2
