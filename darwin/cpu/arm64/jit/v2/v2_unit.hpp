// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/jit/v2/v2_abi.hpp"
#include "cpu/arm64/jit/v2/v2_fixups.hpp"

#include <array>
#include <cstddef>
#include <cstdint>
#include <span>

namespace uml::cpu::arm64::jit::v2 {

/* The A64 words a unit is made of that are not the guest's own. */
namespace encode {

[[nodiscard]] constexpr std::uint32_t movz(unsigned rd, std::uint16_t imm,
					   unsigned halfword) noexcept
{
	return 0xd280'0000U | (halfword << 21U) | (std::uint32_t{imm} << 5U) | rd;
}

[[nodiscard]] constexpr std::uint32_t movk(unsigned rd, std::uint16_t imm,
					   unsigned halfword) noexcept
{
	return 0xf280'0000U | (halfword << 21U) | (std::uint32_t{imm} << 5U) | rd;
}

/* x[rd] = x[rn] -/+ imm12, rn and rd not SP. */
[[nodiscard]] constexpr std::uint32_t sub_immediate(unsigned rd, unsigned rn,
						    unsigned imm12) noexcept
{
	return 0xd100'0000U | (imm12 << 10U) | (rn << 5U) | rd;
}

[[nodiscard]] constexpr std::uint32_t add_immediate(unsigned rd, unsigned rn,
						    unsigned imm12) noexcept
{
	return 0x9100'0000U | (imm12 << 10U) | (rn << 5U) | rd;
}

/* x[rt] = [sp + offset], offset a multiple of 8. */
[[nodiscard]] constexpr std::uint32_t load_sp(unsigned rt,
					      unsigned offset) noexcept
{
	return 0xf940'03e0U | ((offset / 8U) << 10U) | rt;
}

[[nodiscard]] constexpr std::uint32_t store_sp(unsigned rt,
					       unsigned offset) noexcept
{
	return 0xf900'03e0U | ((offset / 8U) << 10U) | rt;
}

/* x[rd] = x[rm], and x[rd] = xzr when rm is 31. */
[[nodiscard]] constexpr std::uint32_t move_x(unsigned rd,
					     unsigned rm) noexcept
{
	return 0xaa00'03e0U | (rm << 16U) | rd;
}

/* TBNZ x[rt], #bit, with the displacement left to a fixup. */
[[nodiscard]] constexpr std::uint32_t test_bit_nonzero(unsigned rt,
						       unsigned bit) noexcept
{
	return 0x3700'0000U | ((bit >> 5U) << 31U) | ((bit & 31U) << 19U) | rt;
}

inline constexpr std::uint32_t branch = 0x1400'0000U;

} // namespace encode

/*
 * A unit under construction: the words of one translation of up to 64 guest
 * instructions and the fixups of its branches, with the shapes every unit
 * shares. A unit begins with its charge (`sub budget, budget, #length`, then
 * a test of the sign that leaves for the budget exit), holds the lowering of
 * its guest instructions, and ends by leaving through ExitKind exits, each of
 * which adds back its refund, puts the guest PC to resume at in scratch0 and
 * branches to the exit of its slab's thunk copy. Nothing in the unit knows
 * where it will be placed: displacements are fixups, resolved at install().
 */
class UnitBuilder final {
public:
	static constexpr std::size_t capacity_words = 512;

	/* A unit of `length` instructions, 1 to 64, at guest `pc`. */
	UnitBuilder(std::uint64_t pc, std::size_t length) noexcept;

	/* False once a lowering overflowed the words or the fixups: the unit is
	 * then not to be installed. */
	[[nodiscard]] bool ok() const noexcept { return !failed_; }
	/* Marks the unit refused: a lowering found a form it cannot give. */
	void fail() noexcept { failed_ = true; }
	[[nodiscard]] std::uint64_t pc() const noexcept { return pc_; }
	[[nodiscard]] std::size_t length() const noexcept { return length_; }
	[[nodiscard]] std::span<std::uint32_t> words() noexcept
	{
		return {words_.data(), count_};
	}
	[[nodiscard]] const FixupTable &fixups() const noexcept { return fixups_; }

	void emit(std::uint32_t word) noexcept;
	/* `host` = value, in as few words as MOVZ and MOVK take. */
	void load_constant(unsigned host, std::uint64_t value) noexcept;
	/* host = guest x`guest`, or guest x`guest` = host, for a register that
	 * lives in the frame. */
	void load_guest(unsigned host, unsigned guest) noexcept;
	void store_guest(unsigned host, unsigned guest) noexcept;
	/* Emits `word`, a branch whose displacement is left to a fixup of
	 * `kind`, to a word of the unit that bind_forward() names later. */
	[[nodiscard]] std::size_t emit_forward(std::uint32_t word,
					       FixupKind kind) noexcept;
	void bind_forward(std::size_t word) noexcept;

	/* Leaves at instruction `index` with the exit table's row for `kind`
	 * (v2_abi.hpp): `target` is where a branch goes. exit_register() leaves
	 * with the target already in scratch0. */
	void exit(ExitKind kind, std::uint32_t index,
		  std::uint64_t target = 0) noexcept;
	void exit_register(ExitKind kind, std::uint32_t index) noexcept;

	/* Ends the unit with the budget exit its charge leaves for. */
	void finish() noexcept;

private:
	void branch_to_exit(ExitKind kind, std::uint32_t index) noexcept;

	std::array<std::uint32_t, capacity_words> words_{};
	std::size_t count_{};
	FixupTable fixups_;
	std::uint64_t pc_{};
	std::size_t length_{};
	bool failed_{};
};

} // namespace uml::cpu::arm64::jit::v2
