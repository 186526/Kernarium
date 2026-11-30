// SPDX-License-Identifier: GPL-2.0-or-later
#include "cpu/arm64/jit/v2/v2_memory.hpp"

#include "cpu/arm64/detail/instruction_primitives.hpp"
#include "memory/tlb.hpp"

#include <cstddef>

namespace uml::cpu::arm64::jit::v2 {

namespace {

namespace detail = ::uml::cpu::arm64::detail;

constexpr unsigned t0 = scratch0;
constexpr unsigned t1 = scratch1;
constexpr unsigned t2 = scratch2;

/* A guest page, as the TLB keys it. */
constexpr std::uint64_t page_bytes = 4096;

/* The probe's constants are the TLB's layout (memory/tlb.hpp): the key is the
 * address shifted by the page shift, the slot is its low `tlb_index_bits`
 * bits and 32 bytes wide, the read key and delta are the entry's first two
 * words and the write key and delta its next two. */
constexpr unsigned page_shift = 12;
constexpr unsigned slot_bits = 14;
constexpr unsigned slot_shift = 5;
constexpr unsigned write_half = 16;
using Tlb = ::uml::memory::Tlb;
using TlbEntry = ::uml::memory::TlbEntry;
static_assert(page_bytes == std::uint64_t{1} << page_shift);
static_assert(slot_bits == ::uml::memory::tlb_index_bits);
static_assert(sizeof(TlbEntry) == std::size_t{1} << slot_shift);
static_assert(offsetof(Tlb, entries) == 0);
static_assert(offsetof(TlbEntry, read_page) == 0);
static_assert(offsetof(TlbEntry, read_data_minus_address) == 8);
static_assert(offsetof(TlbEntry, write_page) == write_half);
static_assert(offsetof(TlbEntry, write_data_minus_address) == write_half + 8);
/* An empty way holds a key that no address reaches (address 0 is page 0). */
static_assert(::uml::memory::tlb_empty_key == ~std::uint64_t{0});

/* One access takes at most this many fixups: the two branches that leave for
 * its stub (SP's alignment, the probe) and the stub's own branch. */
static_assert(3 <= fixups_per_instruction);

/* Whether guest x`guest` lives in the frame, not in a host register. */
[[nodiscard]] constexpr bool is_virtual(unsigned guest) noexcept
{
	return guest != 31U && !guest_in_host(guest);
}

/* The host register that holds a guest register as an address operand: SP is
 * x23, a pinned register is its own, and a frame-resident one is loaded into
 * `scratch`. */
[[nodiscard]] unsigned address_register(UnitBuilder &unit, unsigned guest,
					unsigned scratch) noexcept
{
	if (guest == 31U)
		return host_guest_sp;
	if (is_virtual(guest)) {
		unit.load_guest(scratch, guest);
		return scratch;
	}
	return guest;
}

/* The host register that holds a stored register: xzr for 31. */
[[nodiscard]] unsigned data_source(UnitBuilder &unit, unsigned guest,
				   unsigned scratch) noexcept
{
	if (guest == 31U)
		return host_zero;
	if (is_virtual(guest)) {
		unit.load_guest(scratch, guest);
		return scratch;
	}
	return guest;
}

/* The host register a loaded register is written in: xzr for 31, and for a
 * frame-resident register the scratch that the spill after the access reads. */
[[nodiscard]] constexpr unsigned data_destination(unsigned guest,
						  unsigned scratch) noexcept
{
	if (guest == 31U)
		return host_zero;
	return is_virtual(guest) ? scratch : guest;
}

/* scratch0 = the address: `base` plus `displacement`, and untagged where the
 * guest's data addresses ignore their top byte. */
void emit_address(UnitBuilder &unit, unsigned base,
		  std::int64_t displacement) noexcept
{
	if (displacement == 0) {
		if (unit.tbi())
			unit.emit(encode::ubfx(t0, base, 0, 56));
		else if (base != t0)
			unit.emit(encode::move_x(t0, base));
		return;
	}
	const bool negative = displacement < 0;
	const auto magnitude = static_cast<std::uint64_t>(
		negative ? -displacement : displacement);
	if (magnitude >= (std::uint64_t{1} << 24)) {
		unit.fail();
		return;
	}
	const auto high = static_cast<unsigned>(magnitude >> 12U);
	const auto low = static_cast<unsigned>(magnitude & 0xfffU);
	unsigned source = base;
	if (high != 0U) {
		unit.emit(negative ? encode::sub_immediate_shifted(t0, source, high)
				   : encode::add_immediate_shifted(t0, source, high));
		source = t0;
	}
	if (low != 0U)
		unit.emit(negative ? encode::sub_immediate(t0, source, low)
				   : encode::add_immediate(t0, source, low));
	if (unit.tbi())
		unit.emit(encode::ubfx(t0, t0, 0, 56));
}

/* The probe of the TLB for the address in scratch0 (the design's section 3):
 * the slot of the last byte's page holds the key and the delta of the read
 * pair at +0 and of the write pair at +16, and the key must be the page of
 * the first byte, which also finds a crossing as a miss. `whole` says that
 * the address proof covers every byte, so the last byte's page is the first's.
 * Leaves with scratch2 = the delta and scratch0 = the address. Returns the
 * index of the branch that leaves for the stub. */
[[nodiscard]] std::size_t emit_probe(UnitBuilder &unit, bool write,
				     unsigned span, bool whole) noexcept
{
	unsigned last = t0;
	if (!whole && span > 1U) {
		unit.emit(encode::add_immediate(t1, t0, span - 1U));
		last = t1;
	}
	unit.emit(encode::ubfx(t2, last, page_shift, slot_bits));
	unit.emit(encode::add_shifted(t2, host_tlb, t2, slot_shift));
	unit.emit(encode::load_pair(t1, t2, t2, write ? write_half : 0));
	unit.emit(encode::eor_shifted_right(t1, t1, t0, page_shift));
	return unit.emit_forward(encode::compare_nonzero(t1),
				 FixupKind::condition19);
}

/* Guest SP is 16-byte aligned, or the access leaves for its stub. */
[[nodiscard]] std::size_t emit_sp_check(UnitBuilder &unit) noexcept
{
	unit.emit(encode::and_low_nibble(t1, host_guest_sp));
	return unit.emit_forward(encode::compare_nonzero(t1),
				 FixupKind::condition19);
}

/* The base register, moved by `displacement` after the access. */
void emit_writeback(UnitBuilder &unit, unsigned rn,
		    std::int64_t displacement) noexcept
{
	const bool negative = displacement < 0;
	const auto magnitude =
		static_cast<unsigned>(negative ? -displacement : displacement);
	const auto step = [&](unsigned destination, unsigned source) {
		unit.emit(negative
				  ? encode::sub_immediate(destination, source, magnitude)
				  : encode::add_immediate(destination, source, magnitude));
	};
	if (rn == 31U) {
		step(host_guest_sp, host_guest_sp);
	} else if (is_virtual(rn)) {
		unit.load_guest(t0, rn);
		step(t0, t0);
		unit.store_guest(t0, rn);
	} else {
		step(rn, rn);
	}
}

/* LDR/STR x[rt], [x[scratch2], x[scratch0]]: the host's own access through
 * the delta, with the size and opcode of the guest's. */
[[nodiscard]] constexpr std::uint32_t register_access(std::uint32_t bits,
						      unsigned rt) noexcept
{
	return 0x3820'6800U | (bits & 0xc0c0'0000U) | (t0 << 16U) | (t2 << 5U) |
	       rt;
}

/* LDP/STP x[rt], x[rt2], [x[scratch0]]. */
[[nodiscard]] constexpr std::uint32_t pair_access(std::uint32_t bits,
						  unsigned rt,
						  unsigned rt2) noexcept
{
	return 0x2900'0000U | (bits & 0xc040'0000U) | (rt2 << 10U) | (t0 << 5U) |
	       rt;
}

} // namespace

std::optional<MemoryForm> decode_memory(std::uint32_t word) noexcept
{
	/* SIMD&FP. */
	if ((word & 0x0400'0000U) != 0U)
		return std::nullopt;
	using Mode = MemoryForm::Mode;
	MemoryForm form;
	form.rt = static_cast<std::uint8_t>(word & 31U);
	form.rn = static_cast<std::uint8_t>((word >> 5) & 31U);

	/* LDP, STP, LDNP, STNP, LDPSW. */
	if ((word & 0x3a00'0000U) == 0x2800'0000U) {
		const unsigned opc = word >> 30;
		const unsigned type = (word >> 23) & 3U;
		const bool load = (word & 0x0040'0000U) != 0U;
		const unsigned second = (word >> 10) & 31U;
		/* opc 11 is the FEAT_LSUI pairs; LDPSW has no store and no
		 * non-temporal form; a load of one register twice is
		 * unpredictable. */
		if (opc == 3U || (opc == 1U && (!load || type == 0U)) ||
		    (load && form.rt == second))
			return std::nullopt;
		form.pair = true;
		form.load = load;
		form.bytes = opc == 2U ? 8U : 4U;
		form.rt2 = static_cast<std::uint8_t>(second);
		form.mode = type == 1U ? Mode::post_index
				       : type == 3U ? Mode::pre_index : Mode::offset;
		form.displacement = static_cast<std::int32_t>(
			detail::sign_extend((word >> 15) & 0x7fU, 7) * form.bytes);
		form.access = word & 0xc040'0000U;
		return form;
	}

	/* Literal loads; opc 11 is PRFM. */
	if ((word & 0x3b00'0000U) == 0x1800'0000U) {
		const unsigned opc = word >> 30;
		if (opc == 3U)
			return std::nullopt;
		form.mode = Mode::literal;
		form.load = true;
		form.bytes = opc == 1U ? 8U : 4U;
		form.displacement = static_cast<std::int32_t>(
			detail::sign_extend((word >> 5) & 0x7ffffU, 19) * 4);
		/* LDR w, LDR x, LDRSW as the register forms spell them. */
		form.access = opc == 0U   ? 0x8040'0000U
			      : opc == 1U ? 0xc040'0000U
					  : 0x8080'0000U;
		return form;
	}

	/* The other scalar forms: unsigned offset, unscaled, post-index,
	 * unprivileged, pre-index and register offset. */
	const bool unsigned_offset = (word & 0x3b00'0000U) == 0x3900'0000U;
	if (!unsigned_offset && (word & 0x3b00'0000U) != 0x3800'0000U)
		return std::nullopt;
	const unsigned size = word >> 30;
	const unsigned opc = (word >> 22) & 3U;
	/* PRFM, and the reserved size and opcode pairs. */
	if (size == 3U && opc >= 2U)
		return std::nullopt;
	if (size == 2U && opc == 3U)
		return std::nullopt;
	form.load = opc != 0U;
	form.bytes = static_cast<std::uint8_t>(1U << size);
	form.access = word & 0xc0c0'0000U;
	if (unsigned_offset) {
		form.displacement = static_cast<std::int32_t>(
			static_cast<std::uint64_t>((word >> 10) & 0xfffU) << size);
		return form;
	}
	const unsigned mode = (word >> 10) & 3U;
	if ((word & 0x0020'0000U) != 0U) {
		/* Register offset: the other cells of bit 21 hold the atomics,
		 * LDAPR, and the authenticated and undefined loads. */
		const unsigned option = (word >> 13) & 7U;
		if (mode != 2U || (option & 2U) == 0U)
			return std::nullopt;
		form.mode = Mode::register_offset;
		form.rm = static_cast<std::uint8_t>((word >> 16) & 31U);
		form.option = static_cast<std::uint8_t>(option);
		form.amount = static_cast<std::uint8_t>(
			(word & 0x1000U) != 0U ? size : 0U);
		return form;
	}
	form.displacement = static_cast<std::int32_t>(
		detail::sign_extend((word >> 12) & 0x1ffU, 9));
	form.mode = mode == 1U ? Mode::post_index
			       : mode == 3U ? Mode::pre_index : Mode::offset;
	return form;
}

void lower_memory(UnitBuilder &unit, std::uint32_t word,
		  const MemoryForm &form, std::uint32_t index) noexcept
{
	using Mode = MemoryForm::Mode;
	const std::uint64_t pc = unit.pc() + 4U * std::uint64_t{index};
	const bool literal = form.mode == Mode::literal;
	const bool sp_base = !literal && form.rn == 31U;
	const bool write = !form.load;
	const unsigned span = form.pair ? 2U * form.bytes : form.bytes;

	/* SP is checked before anything else of the access is observed. */
	std::uint16_t sp_branch = no_word;
	if (sp_base)
		sp_branch = static_cast<std::uint16_t>(emit_sp_check(unit));

	/* scratch0 = the address. `whole` says that the address proof covers
	 * the whole transfer, so that the probe need not look at its last byte:
	 * one byte; a literal whose bytes the compiler sees in one page; and an
	 * SP base, which is 16-byte aligned here, with a displacement the
	 * encoding holds whose transfer stays in its 16-byte block. */
	bool whole = span == 1U;
	if (literal) {
		const auto address =
			pc + static_cast<std::uint64_t>(
				     static_cast<std::int64_t>(form.displacement));
		unit.load_constant(t0, address);
		whole = whole || (address & (page_bytes - 1U)) + span <= page_bytes;
	} else if (form.mode == Mode::register_offset) {
		const auto base = address_register(unit, form.rn, t0);
		const auto offset = data_source(unit, form.rm, t1);
		unit.emit(encode::add_extended(t0, base, offset, form.option,
					       form.amount));
		if (unit.tbi())
			unit.emit(encode::ubfx(t0, t0, 0, 56));
	} else {
		const std::int64_t displacement =
			form.mode == Mode::post_index ? 0 : form.displacement;
		const auto base = address_register(unit, form.rn, t0);
		emit_address(unit, base, displacement);
		whole = whole ||
			(sp_base &&
			 (static_cast<std::uint64_t>(displacement) & 15U) + span <= 16U);
	}

	const auto miss_branch =
		static_cast<std::uint16_t>(emit_probe(unit, write, span, whole));

	/* After a refill the unit goes on at this label, with scratch0 the address
	 * and scratch2 the host's less the guest's. A pair has no register-offset
	 * form, so it first makes scratch0 the host address. A stored register
	 * that lives in the frame is loaded after the label: it reads the frame
	 * and nothing a refill could have changed. */
	const auto resume = static_cast<std::uint16_t>(unit.here());
	if (form.pair) {
		unit.emit(encode::add_shifted(t0, t0, t2, 0));
		unsigned first{};
		unsigned second{};
		if (form.load) {
			first = data_destination(form.rt, t1);
			second = data_destination(form.rt2, t2);
		} else {
			first = data_source(unit, form.rt, t1);
			second = data_source(unit, form.rt2, t2);
		}
		unit.emit(pair_access(form.access, first, second));
		if (form.load) {
			if (is_virtual(form.rt))
				unit.store_guest(t1, form.rt);
			if (is_virtual(form.rt2))
				unit.store_guest(t2, form.rt2);
		}
	} else if (form.load) {
		unit.emit(register_access(form.access,
					  data_destination(form.rt, t1)));
		if (is_virtual(form.rt))
			unit.store_guest(t1, form.rt);
	} else {
		unit.emit(register_access(form.access,
					  data_source(unit, form.rt, t1)));
	}
	/* Writeback runs once, after the access: the label is before it. A load
	 * into its own base keeps the loaded value. */
	if (form.mode == Mode::pre_index || form.mode == Mode::post_index) {
		const bool loaded_base =
			form.load && form.rn != 31U &&
			(form.rn == form.rt || (form.pair && form.rn == form.rt2));
		if (!loaded_base && form.displacement != 0)
			emit_writeback(unit, form.rn, form.displacement);
	}

	SiteRecord site;
	site.resume_word = resume;
	site.instruction = word;
	site.index = static_cast<std::uint8_t>(index);
	site.helper = form.pair ? Helper::pair : Helper::memory;
	site.write = write;
	site.sp_base = sp_base;
	site.span = static_cast<std::uint8_t>(span);
	unit.add_site(miss_branch, sp_branch, site);
	if (write)
		unit.note_store(index);
}

} // namespace uml::cpu::arm64::jit::v2
