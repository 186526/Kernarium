// SPDX-License-Identifier: GPL-2.0-or-later
#include "jit_arena.hpp"

#include "cpu/jit_memory/executable_memory.hpp"

#include <array>
#include <cstddef>
#include <cstring>
#include <limits>
#include <memory>

namespace uml::cpu::arm64::jit::detail {

namespace {

/* The finished bytes of an arena that wait for their entries to be given back
 * (jit_memory::retire_written_pages), so that no more than this and a page
 * of each arena holds one. The call costs about as much as a page's first
 * write, and a chunk spreads it over many stores. */
constexpr std::size_t retire_chunk = 256U * 1024U;
static_assert(retire_chunk % jit_memory::host_page_bytes == 0);

} // namespace

ExecutableArena::ExecutableArena(std::size_t size) noexcept : size_{size}
{
	mapping_ = jit_memory::allocate(size_);
	writable_ = static_cast<std::byte *>(jit_memory::writable_alias(mapping_));
}

ExecutableArena::~ExecutableArena()
{
	if (mapping_ != nullptr)
		jit_memory::release(mapping_, size_);
}

bool ExecutableArena::valid() const noexcept
{
	return mapping_ != nullptr;
}

void *ExecutableArena::store(
	std::span<const std::uint32_t> words) noexcept
{
	const auto bytes = words.size_bytes();
	const auto aligned = (used_ + 15U) & ~std::size_t{15};
	if (mapping_ == nullptr || bytes == 0 || aligned > size_ ||
	    bytes > size_ - aligned)
		return nullptr;
	auto *destination = static_cast<std::byte *>(mapping_) + aligned;
	jit_memory::set_writable(true);
	std::memcpy(writable_ + aligned, words.data(), bytes);
	jit_memory::set_writable(false);
	jit_memory::invalidate_instruction_cache(destination, bytes);
	used_ = aligned + bytes;
	retire_completed();
	return destination;
}

ExecutableArena::StoredBlock ExecutableArena::store_block(
	std::uint64_t key,
	std::span<const std::uint32_t> words,
	std::span<const JitRelocation> relocations,
	std::span<const std::uintptr_t> values,
	JitBlockLinkTable &links,
	JitBlockLink &empty_link,
	unsigned long generation) noexcept
{
	if (!values.empty() && relocations.size() != values.size())
		return {};
	const auto bytes = words.size_bytes();
	const auto aligned = (used_ + 15U) & ~std::size_t{15};
	std::array<std::uint64_t, maximum_block_instructions + 1U>
		missing_keys{};
	std::size_t missing_count = 0;
	const auto add_missing = [&](std::uint64_t wanted) noexcept {
		if (links.find(wanted, generation) != nullptr)
			return true;
		for (std::size_t index = 0; index < missing_count; ++index)
			if (missing_keys[index] == wanted)
				return true;
		if (missing_count == missing_keys.size())
			return false;
		missing_keys[missing_count++] = wanted;
		return true;
	};
	if (!add_missing(key))
		return {};
	for (const auto &relocation : relocations) {
		if (relocation.word + 1U >= words.size())
			return {};
		switch (relocation.kind) {
		case JitRelocationKind::direct_link:
			if (!add_missing(relocation.key))
				return {};
			break;
		case JitRelocationKind::indirect_link:
			break;
		default:
			return {};
		}
	}
	if (mapping_ == nullptr || bytes == 0 || aligned > size_ ||
	    bytes > size_ - aligned)
		return {};
	if (links.size() != 0 &&
	    missing_count > links.capacity() - links.size())
		return {.links_exhausted = true};
	const auto code_end = aligned + bytes;
	for (std::size_t index = 0; index < missing_count; ++index)
		(void)links.find_or_create(missing_keys[index], generation);
	auto *destination = static_cast<std::byte *>(mapping_) + aligned;
	jit_memory::set_writable(true);
	std::memcpy(writable_ + aligned, words.data(), bytes);
	auto *stored = reinterpret_cast<std::uint32_t *>(writable_ + aligned);
	auto *target_link = links.find(key, generation);
	std::size_t direct_refusals = 0;
	for (std::size_t index = 0; index < relocations.size(); ++index) {
		const auto &relocation = relocations[index];
		std::uint64_t value = 0;
		if (relocation.kind == JitRelocationKind::direct_link) {
			auto *record = links.find(relocation.key, generation);
			if (record == nullptr) {
				++direct_refusals;
				record = &empty_link;
			}
			value = reinterpret_cast<std::uintptr_t>(record);
		} else if (values.empty()) {
			continue;
		} else {
			value = values[index];
		}
		stored[relocation.word] =
			static_cast<std::uint32_t>(value);
		stored[relocation.word + 1U] =
			static_cast<std::uint32_t>(value >> 32U);
	}
	jit_memory::set_writable(false);
	jit_memory::invalidate_instruction_cache(destination, bytes);
	used_ = code_end;
	retire_completed();
	return {
		.code = destination,
		.target_link = target_link,
		.direct_link_refusals = direct_refusals,
	};
}

void ExecutableArena::activate_link(
	JitBlockLink &link,
	const JitBlockLinkActivation &activation) noexcept
{
	link.instruction_count = activation.instruction_count;
	link.internal_entry = activation.internal_entry;
	/* Generated code tests only the selectors before it branches to the
	 * entry, so a record has them only with an entry. */
	link.allowed_selectors =
		activation.internal_entry != 0 ? activation.allowed_selectors : 0U;
	link.activation_epoch = activation.epoch;
	link.guest_span_bytes = activation.guest_span_bytes;
}

void ExecutableArena::deactivate_links(
	std::span<JitBlockLink *const> active_targets) noexcept
{
	for (auto *link : active_targets) {
		link->instruction_count = 0;
		link->internal_entry = 0;
		link->allowed_selectors = 0;
		link->activation_epoch = 0;
		link->listed = 0;
	}
}

void ExecutableArena::retire_completed() noexcept
{
	const auto done = used_ - used_ % jit_memory::host_page_bytes;
	if (done - retired_ < retire_chunk)
		return;
	jit_memory::retire_written_pages(
		static_cast<std::byte *>(mapping_) + retired_, done - retired_);
	retired_ = done;
}

void ExecutableArena::reset() noexcept
{
	/* A fill that ends before the next one would pass it leaves its pages
	 * charged, so those written since the last retirement go now. A fill of
	 * less than a chunk has none to give back and makes no call. The arena
	 * owns the whole host page that holds used_: the allocation is whole
	 * pages. */
	if (retired_ != 0 && used_ > retired_) {
		const auto end = (used_ + jit_memory::host_page_bytes - 1U) &
			~(jit_memory::host_page_bytes - 1U);
		jit_memory::retire_written_pages(
			static_cast<std::byte *>(mapping_) + retired_, end - retired_);
	}
	used_ = 0;
	retired_ = 0;
}

bool ExecutableArena::available() noexcept
{
	return jit_memory::available();
}

} // namespace uml::cpu::arm64::jit::detail
