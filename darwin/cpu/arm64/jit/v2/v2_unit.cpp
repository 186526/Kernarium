// SPDX-License-Identifier: GPL-2.0-or-later
#include "cpu/arm64/jit/v2/v2_unit.hpp"

namespace uml::cpu::arm64::jit::v2 {

UnitBuilder::UnitBuilder(std::uint64_t pc, std::size_t length) noexcept
	: pc_{pc}, length_{length}
{
	if (length == 0 || length > maximum_unit_instructions) {
		failed_ = true;
		return;
	}
	emit(encode::sub_immediate(host_budget, host_budget,
				   static_cast<unsigned>(length)));
	/* The sign test leaves for the budget exit finish() places. */
	emit(encode::test_bit_nonzero(host_budget, 63));
}

void UnitBuilder::emit(std::uint32_t word) noexcept
{
	if (count_ == words_.size()) {
		failed_ = true;
		return;
	}
	words_[count_++] = word;
}

void UnitBuilder::load_constant(unsigned host, std::uint64_t value) noexcept
{
	bool first = true;
	for (unsigned halfword = 0; halfword < 4; ++halfword) {
		const auto part = static_cast<std::uint16_t>(value >> (16U * halfword));
		if (part == 0)
			continue;
		emit(first ? encode::movz(host, part, halfword)
			   : encode::movk(host, part, halfword));
		first = false;
	}
	if (first)
		emit(encode::movz(host, 0, 0));
}

void UnitBuilder::load_guest(unsigned host, unsigned guest) noexcept
{
	emit(encode::load_sp(host, guest_slot(guest)));
}

void UnitBuilder::store_guest(unsigned host, unsigned guest) noexcept
{
	emit(encode::store_sp(host, guest_slot(guest)));
}

std::size_t UnitBuilder::emit_forward(std::uint32_t word,
				      FixupKind kind) noexcept
{
	const auto index = count_;
	emit(word);
	/* The target is set when the label is bound. */
	if (!fixups_.add({.word = static_cast<std::uint16_t>(index), .kind = kind,
			  .external = false, .target = 0}))
		failed_ = true;
	return index;
}

void UnitBuilder::bind_forward(std::size_t word) noexcept
{
	/* Fixups are kept in the order they are added, so the one of `word` is
	 * found by its index. */
	auto &table = fixups_;
	for (std::size_t index = 0; index < table.size(); ++index) {
		if (table.fixups()[index].word == word &&
		    !table.fixups()[index].external) {
			table.retarget(index, static_cast<std::uint32_t>(count_));
			return;
		}
	}
	failed_ = true;
}

void UnitBuilder::branch_to_exit(ExitKind kind, std::uint32_t index) noexcept
{
	const auto row = exit_row(kind);
	if (!thunk_has_exit(row.event)) {
		failed_ = true;
		return;
	}
	const auto refund = exit_refund(kind, static_cast<std::uint32_t>(length_),
					index);
	if (refund != 0)
		emit(encode::add_immediate(host_budget, host_budget, refund));
	const auto word = count_;
	emit(encode::branch);
	if (!fixups_.add({.word = static_cast<std::uint16_t>(word),
			  .kind = FixupKind::branch26, .external = true,
			  .target = thunk_exit_offset(row.event)}))
		failed_ = true;
}

void UnitBuilder::exit(ExitKind kind, std::uint32_t index,
		       std::uint64_t target) noexcept
{
	load_constant(scratch0, exit_resume_pc(kind, pc_, index, target));
	branch_to_exit(kind, index);
}

void UnitBuilder::exit_register(ExitKind kind, std::uint32_t index) noexcept
{
	branch_to_exit(kind, index);
}

void UnitBuilder::finish() noexcept
{
	if (failed_)
		return;
	/* The charge's sign test (word 1) leaves for the exit that follows. */
	const auto stub = count_;
	if (!fixups_.add({.word = 1, .kind = FixupKind::test14, .external = false,
			  .target = static_cast<std::uint32_t>(stub)})) {
		failed_ = true;
		return;
	}
	exit(ExitKind::budget, 0);
}

} // namespace uml::cpu::arm64::jit::v2
