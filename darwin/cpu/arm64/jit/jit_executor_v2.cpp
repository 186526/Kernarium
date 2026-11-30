// SPDX-License-Identifier: GPL-2.0-or-later
//
// The v2 side of the JIT executor (v2/): compiling a unit of the A64 words
// v2 lowers into the executor's arena as a cached block, and running it. A v2
// block is the cache's like any other (found by its key, validated by its
// saved words, replaced and cleared with the cache) but has no link record:
// every exit returns to the dispatcher.

#include "jit_executor_internal.hpp"
#include "jit_semantic_memory.hpp"
#include "jit_semantic_reservation.hpp"

#include "v2/v2_compiler.hpp"
#include "v2/v2_exclusive.hpp"
#include "v2/v2_runtime.hpp"

#include "cpu/arm64/jit/jit_emitter.hpp"

namespace uml::cpu::arm64 {

namespace {

namespace v2 = ::uml::cpu::arm64::jit::v2;

/* A dispatch enters a unit with the chain budget of the legacy backend, so a
 * unit (at most 64 instructions) can never fail its first charge. */
static_assert(v2::dispatch_budget ==
              static_cast<std::int64_t>(maximum_chain_instructions));
static_assert(v2::maximum_unit_instructions == maximum_block_instructions);

} // namespace

namespace {

/* The side records of a placed unit's cold stubs (v2_runtime.hpp). */
void register_sites(v2::SiteTable &table, const v2::UnitBuilder &unit,
                    const void *code) noexcept {
  const auto base = reinterpret_cast<std::uint64_t>(code);
  for (const auto &record : unit.sites()) {
    v2::MemSite site;
    site.pc = unit.pc() + 4U * std::uint64_t{record.index};
    /* The fault and the helper leave without retiring the instruction. */
    site.refund = static_cast<std::uint32_t>(unit.length()) - record.index;
    site.instruction = record.instruction;
    site.stub = base + 4U * std::uint64_t{record.stub_word};
    site.resume = record.terminal_only
                      ? 0U
                      : base + 4U * std::uint64_t{record.resume_word};
    site.helper = record.helper;
    site.write = record.write;
    site.span = record.span;
    site.align = record.align;
    site.sp_base = record.sp_base;
    table.add(site);
  }
}

#if UML_JIT_RUNTIME_DIAGNOSTICS
/* A diagnostics executor counts what its units' accesses do: the context's
 * entries are replaced by these, which count in the executor that is running
 * a unit on this thread and then do what the originals do. */
thread_local JitCacheValidationDiagnostics *counting = nullptr;

const v2::ContextEntries &original_entries() noexcept {
  static const v2::ContextEntries entries = v2::RuntimeContext{}.entries;
  return entries;
}

v2::RefillResult counting_refill(v2::RuntimeContext *context,
                                 ::uml::memory::Tlb *tlb, std::uint64_t stub,
                                 std::uint64_t address,
                                 std::uint64_t guest_sp) noexcept {
  if (counting != nullptr)
    ++counting->v2_refills;
  return original_entries().refill(context, tlb, stub, address, guest_sp);
}

std::uint64_t counting_terminal(CpuState *cpu, ::uml::memory::Tlb *tlb,
                                const v2::MemSite *site,
                                v2::RuntimeContext *context) noexcept {
  if (counting != nullptr)
    ++counting->v2_terminals;
  return original_entries().terminal(cpu, tlb, site, context);
}
#endif

} // namespace

[[nodiscard]] CompiledBlock *JitExecutor::Implementation::compile_v2_block(
    unsigned long generation, std::uint64_t changes, std::uint64_t key,
    std::uint64_t pc, std::span<const std::uint32_t> fetched) {
  const auto length = v2::unit_length(fetched);
  if (length == 0) {
#if UML_JIT_RUNTIME_DIAGNOSTICS
    ++cache_validation_diagnostics_.v2_handoffs_zero_length;
    if (!fetched.empty() && (fetched[0] & 0xffe0'001fU) == 0xd400'0001U)
      ++cache_validation_diagnostics_.v2_handoffs_zero_length_svc;
#endif
    return nullptr;
  }
  const bool tbi = (translation_key_mode(key) & translation_mode_tbi) != 0U;
  /* The executor's own builder: its 12 KiB are not on this frame. */
  auto &unit = v2_context_->unit;
  unit.reset(pc, length, tbi);
  v2::lower_unit(unit, fetched.first(length));
  /* The room for the unit's stubs' records is made before the unit is placed,
   * so that a placed unit always has them. */
  if (!unit.ok() || !v2_context_->sites.reserve_more(unit.sites().size())) {
#if UML_JIT_RUNTIME_DIAGNOSTICS
    ++cache_validation_diagnostics_.v2_handoffs_refused;
#endif
    return nullptr;
  }
  auto installed = v2::install(arena_, unit.words(), unit.fixups());
  if (installed.status == v2::InstallStatus::arena_full) {
    /* The cache's recycling, as a full arena takes the legacy backend's. */
#if UML_JIT_RUNTIME_DIAGNOSTICS
    ++cache_validation_diagnostics_.arena_resets;
#endif
    clear_cache();
    arena_.reset();
    installed = v2::install(arena_, unit.words(), unit.fixups());
  }
  if (installed.status != v2::InstallStatus::installed) {
#if UML_JIT_RUNTIME_DIAGNOSTICS
    ++cache_validation_diagnostics_.v2_handoffs_refused;
#endif
    return nullptr;
  }
  register_sites(v2_context_->sites, unit, installed.code);
#if UML_JIT_RUNTIME_DIAGNOSTICS
  if (!unit.sites().empty())
    v2_memory_unit_code_.insert(reinterpret_cast<std::uintptr_t>(installed.code));
  ++cache_validation_diagnostics_.v2_units;
  if (v2::decode_exclusive_run(fetched.first(length))) {
    ++cache_validation_diagnostics_.v2_exclusive_runs;
    v2_exclusive_run_code_.insert(
        reinterpret_cast<std::uintptr_t>(installed.code));
  }
  cache_validation_diagnostics_.v2_guest_instructions += length;
  cache_validation_diagnostics_.v2_words += unit.words().size();
#endif
  /* A store of the unit is a direct store of its block: it is published
   * (run_v2_block), and tracked while a reservation is held. */
  auto &block = store_native(
      generation, changes, key,
      sign_jit_function<JitFunction>(const_cast<void *>(installed.code)), 0,
      nullptr, {}, 0, fetched.first(length), length, length,
      unit.store_mask(), unit.store_mask(), unit.uses_vectors(), false,
      unit.uses_fp_environment(), false);
  block.v2 = true;
  return &block;
}

/* A unit that holds SIMD or FP words runs with the guest's vectors in
 * q0-q31, which the trampoline loads from CpuState: the lazily loaded image
 * is made current first, and the guest's FP environment is live in the
 * host's registers where the unit computes in floating point, as a legacy
 * block's is (the dispatch's restore commits it at the end of the run). */
void JitExecutor::Implementation::prepare_v2_fp_state(CpuState &cpu,
                                                      const CompiledBlock &block) {
  v2_context_->flags = 0;
  if (!block.accesses_fp_state)
    return;
  cpu.access_fp_state();
  v2_context_->flags = UML_V2_FLAG_VECTORS;
  if (block.native_fp)
    activate_native_fp_environment(cpu);
}

[[nodiscard]] Event JitExecutor::Implementation::enter_v2_unit(
    CpuState &cpu, CompiledBlock &block, bool one_block,
    std::size_t &executed) {
#if UML_JIT_RUNTIME_DIAGNOSTICS
  count_dispatch();
  ++cache_validation_diagnostics_.v2_dispatches;
#endif
  const auto *code = reinterpret_cast<const void *>(callable_address(
      reinterpret_cast<const void *>(block.function)));
  prepare_v2_fp_state(cpu, block);
  v2_context_->deferred_exclusive = 0;
#if UML_JIT_RUNTIME_DIAGNOSTICS
  if (v2_context_->entries.refill != &counting_refill)
    v2_context_->entries = {&counting_refill, &counting_terminal};
  cache_validation_diagnostics_.v2_memory_units +=
      v2_memory_unit_code_.contains(reinterpret_cast<std::uintptr_t>(code));
  cache_validation_diagnostics_.v2_exclusive_run_entries +=
      v2_exclusive_run_code_.contains(reinterpret_cast<std::uintptr_t>(code));
  counting = &cache_validation_diagnostics_;
#endif
  /* The AOT step never chains and runs only what the unit holds. */
  const auto result = v2::enter(cpu, tlb_, *v2_context_, code,
                                block.instruction_count, one_block);
#if UML_JIT_RUNTIME_DIAGNOSTICS
  counting = nullptr;
#endif
  debug_check_host_streaming_state(host_capabilities_);
  const auto [event, retired] = unpack_jit_result(result);
  executed = retired;
  if (event == Event::memory_fault)
    tlb_.discard(tlb_.fault_address);
  /* An atomic left to the dispatcher has not run: its own run reconciles. */
  if (v2_context_->deferred_exclusive == 0U)
    reconcile_reservation(cpu, executed);
  return event;
}

[[nodiscard]] Event JitExecutor::Implementation::enter_v2_tracked(
    CpuState &cpu, CompiledBlock &block, JitFunction tracked,
    std::size_t &executed) {
#if UML_JIT_RUNTIME_DIAGNOSTICS
  count_dispatch();
  ++cache_validation_diagnostics_.v2_handoffs_tracked;
#endif
  /* The legacy variant of the unit's words, with no link record, as the
   * legacy backend runs it with a reservation held. */
  tracked_store_ranges_.fill({});
  /* The legacy variant reads CpuState's vectors, so the image is current and
   * the environment live as for a legacy block. */
  if (block.accesses_fp_state) {
    cpu.access_fp_state();
    if (block.native_fp)
      activate_native_fp_environment(cpu);
  }
  JitChainState chain{
      .stores = tracked_store_ranges_.data(),
      .indirect_targets = indirect_targets_.get(),
      .indirect_target_tag = link_epoch_,
  };
  chain.link_selector = unlinked_chain_selector;
  const auto result = tracked(&cpu, &tlb_, &chain);
  debug_check_host_streaming_state(host_capabilities_);
  jit::semantic::invalidate_store_ranges(
      cpu, std::span<const JitStoreRange>{tracked_store_ranges_}.first(
               block.instruction_count));
  const auto [event, current_executed] = unpack_jit_result(result);
  executed = maximum_chain_instructions -
                 static_cast<std::size_t>(chain.remaining_instructions) +
             current_executed;
  if (event == Event::memory_fault)
    tlb_.discard(tlb_.fault_address);
  v2_context_->deferred_exclusive = chain.deferred_exclusive_instruction;
  if (v2_context_->deferred_exclusive == 0U)
    reconcile_reservation(cpu, executed);
  return event;
}

[[nodiscard]] Event JitExecutor::Implementation::run_v2_block(
    CpuState &cpu, StaticGuestMemory &memory, const ThreadCells &cells,
    CompiledBlock &block, bool one_block, std::size_t &executed) {
#if UML_JIT_RUNTIME_DIAGNOSTICS
  sample_dispatch();
#endif
  if (block.direct_memory_write_mask == 0)
    return enter_v2_unit(cpu, block, one_block, executed);
  Event event{};
  bool tracked_unavailable = false;
  {
    JitBlockPublication publication{store_participant_,
                                    *cells.store_participant};
    if (!publication.needs_tracking()) {
      event = enter_v2_unit(cpu, block, one_block, executed);
    } else {
      const auto tracked = tracked_store_function(block, memory);
      if (tracked == nullptr)
        tracked_unavailable = true;
      else
        event = enter_v2_tracked(cpu, block, tracked, executed);
    }
  }
  if (!tracked_unavailable) {
    /* An atomic whose fast path declined runs here, once the publication
     * has ended: the helper takes the reservation gate. */
    if (const auto deferred = v2_context_->deferred_exclusive; deferred != 0U) {
      const auto retired_prefix = executed;
      std::size_t exclusive_executed = 0;
      event = run_deferred_exclusive_instruction(cpu, deferred,
                                                 exclusive_executed);
      executed = retired_prefix + exclusive_executed;
      reconcile_reservation(cpu, executed);
    }
    return event;
  }
  /* Nothing has run: the unit's first instruction runs as the legacy
   * backend's own single translation, which republishes and tracks its
   * stores as a tracked block does. */
#if UML_JIT_RUNTIME_DIAGNOSTICS
  ++cache_validation_diagnostics_.v2_handoffs_tracked_single;
#endif
  std::uint32_t instruction{};
  if (!fetch_instruction(memory, cpu.pc, instruction))
    return Event::memory_fault;
  return run_single_instruction(cpu, instruction, executed);
}

} // namespace uml::cpu::arm64
