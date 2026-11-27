// SPDX-License-Identifier: GPL-2.0-or-later
/* How long the JIT's software reservation may stay open
 * (cpu/arm64/jit/jit_reservation_life.hpp):
 *
 * - the counting rule at its edges, on the rule itself: the dispatch that
 *   opens a reservation does not age it, exactly the bound does not clear it
 *   and one past does, a store-exclusive after a clearing marks the site and
 *   nothing else does;
 * - the executor on real guest code in A64, A32 and T32: an abandoned
 *   reservation ends within the bound and takes the vCPU's registration with
 *   it, and every sequence the bound does not cut (a short one, the recursive
 *   lock's side exit into a second store-exclusive, a short call between the
 *   load and the store) completes untouched;
 * - progress: a sequence longer than the bound, or with a long call in it,
 *   fails once and then completes, and a reservation that is only ever
 *   abandoned is cut every time;
 * - a guest exit, a quantum boundary and a signal inside the window never
 *   carry an age or a clearing into the next entry, while a tick (an
 *   instruction-budget or interrupt exit) after a cut marks its site, so
 *   that a long pair whose slice ends at the cut completes under every
 *   schedule of other tasks, signals and carriers, through the engine's own
 *   loop;
 * - a CLREX and the store-exclusive of a fused run end the evidence of a cut
 *   as they end the monitor, and a guest that leaves the entry after every
 *   failed store keeps what it learned;
 * - vCPUs that contend through sequences the bound cuts still exclude each
 *   other, a plain store of the same value included, and a signal handler's
 *   own pair inside the window leaves the interrupted site alone. */
#include "jit_test_support.hpp"
#include "runtime_test_route.hpp"

#include "cpu/arm64/aarch32/guest_key.hpp"
#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/engine_execution.hpp"
#include "cpu/arm64/jit/a32/a32_loop.hpp"
#include "cpu/arm64/jit/jit_cache_geometry.hpp"
#include "cpu/arm64/jit/jit_executor.hpp"
#include "cpu/arm64/jit/jit_publication.hpp"
#include "cpu/arm64/jit/jit_reservation_life.hpp"
#include "cpu/arm64/jit/jit_test_api.hpp"
#include "memory/static_guest_memory.hpp"
#include "runtime/guest_entry.hpp"

#include <array>
#include <atomic>
#include <barrier>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <memory>
#include <thread>
#include <vector>

using namespace uml::emulator::tests;

namespace {

namespace arm64 = uml::cpu::arm64;
namespace key = uml::cpu::arm64::aarch32;
using uml::cpu::EngineEvent;
using uml::cpu::arm64::JitExecutor;
using uml::memory::StaticGuestMemory;

constexpr std::size_t page = DARWIN_UML_GUEST_PAGE_SIZE;
constexpr std::uint32_t code_base = 0x00f0'0000U;
constexpr std::uint32_t data_offset = 2U * page;
constexpr std::uint32_t callee_offset = 0x800U;
constexpr std::uint32_t stored_value = 0x1234'5678U;
constexpr std::uint32_t lock_held = 1U;

enum class Isa { a64, a32, t32 };

[[nodiscard]] const char *name(Isa isa) noexcept
{
	return isa == Isa::a64 ? "A64" : isa == Isa::a32 ? "A32" : "T32";
}

/* A code region of three pages at `base`: the program at its start, a
 * callee at callee_offset, the data word in the page after the code. */
class Region final {
public:
	Region(unsigned long generation, std::uint32_t base)
		: generation_{generation}, base_{base}, backing_{3},
		  mapping_{generation, base, backing_, 3}
	{
	}

	void put32(std::size_t offset, std::uint32_t word)
	{
		backing_.put32(offset, word);
	}
	void put16(std::size_t offset, std::uint16_t half)
	{
		backing_.put(offset, std::as_bytes(std::span{&half, 1}));
	}
	[[nodiscard]] std::uint32_t get32(std::size_t offset) const
	{
		std::uint32_t word;
		backing_.get(offset, std::as_writable_bytes(std::span{&word, 1}));
		return word;
	}
	void changed(std::size_t offset, std::size_t length) const
	{
		require(darwin_uml_static_vm_invalidate_code_generation(
			generation_, base_ + offset, length) == 0);
	}
	[[nodiscard]] unsigned long generation() const noexcept
	{
		return generation_;
	}
	[[nodiscard]] std::uint32_t base() const noexcept { return base_; }

private:
	unsigned long generation_;
	std::uint32_t base_;
	JitBacking backing_;
	JitMapping mapping_;
};

/* A program: the words (A64, A32) or halfwords (T32) of a unit of code. */
using Units = std::vector<std::uint32_t>;

void write(Region &region, Isa isa, const Units &units, std::size_t offset = 0)
{
	const auto unit = isa == Isa::t32 ? 2U : 4U;
	for (std::size_t index = 0; index < units.size(); ++index) {
		if (isa == Isa::t32)
			region.put16(offset + index * unit,
				     static_cast<std::uint16_t>(units[index]));
		else
			region.put32(offset + index * unit, units[index]);
	}
	region.changed(offset, units.size() * unit);
}

[[nodiscard]] std::uint32_t signed_field(int value, unsigned bits) noexcept
{
	return static_cast<std::uint32_t>(value) & ((1U << bits) - 1U);
}

/* The A64 forms. x1 holds the data address, w4 the stored value, x6 counts
 * attempts and x0 the body's instructions; the exclusive pair is the 32-bit
 * LDXR/STXR with status w5. */
namespace a64 {
constexpr std::uint32_t ldxr = 0x885f'7c23U;     // ldxr w3, [x1]
constexpr std::uint32_t ldaxr_w2 = 0x885f'fc22U; // ldaxr w2, [x1]
constexpr std::uint32_t stxr = 0x8805'7c24U;     // stxr w5, w4, [x1]
constexpr std::uint32_t stxr_w3 = 0x8803'7c22U;  // stxr w3, w2, [x1]
constexpr std::uint32_t body = 0x9100'0400U;     // add x0, x0, #1
constexpr std::uint32_t attempt = 0x9100'04c6U;  // add x6, x6, #1
constexpr std::uint32_t add_w2 = 0x1100'0442U;   // add w2, w2, #1
constexpr std::uint32_t svc = 0xd400'0001U;
constexpr std::uint32_t ret = 0xd65f'03c0U;
constexpr std::uint32_t cmp_x6_6 = 0xf100'18dfU; // cmp x6, #6
[[nodiscard]] constexpr std::uint32_t cbnz_w(unsigned rt, int words)
{
	return 0x3500'0000U | (signed_field(words, 19) << 5) | rt;
}
[[nodiscard]] constexpr std::uint32_t cbnz_x7(int words)
{
	return 0xb500'0000U | (signed_field(words, 19) << 5) | 7U;
}
[[nodiscard]] constexpr std::uint32_t b_lt(int words)
{
	return 0x5400'000bU | (signed_field(words, 19) << 5);
}
[[nodiscard]] constexpr std::uint32_t bl(int words)
{
	return 0x9400'0000U | signed_field(words, 26);
}
/* The second word (x2, in A32 and T32 r8) and the words that use it. */
constexpr std::uint32_t clrex = 0xd503'3f5fU;
constexpr std::uint32_t stxr_second = 0x8805'7c44U;  // stxr w5, w4, [x2]
constexpr std::uint32_t ldxr_second = 0x885f'7c46U;  // ldxr w6, [x2]
constexpr std::uint32_t add_w6 = 0x1100'04c6U;       // add w6, w6, #1
constexpr std::uint32_t stxr_w7 = 0x8807'7c46U;      // stxr w7, w6, [x2]
constexpr std::uint32_t str_w6 = 0xb900'0026U;       // str w6, [x1]
constexpr std::uint32_t branch_next = 0x1400'0001U;  // b .+4
} // namespace a64

/* The A32 forms: r0 holds the data address, r1 the stored value, r4 counts
 * the body and r5 the attempts. */
namespace a32 {
constexpr std::uint32_t ldrex = 0xe190'2f9fU;   // ldrex r2, [r0]
constexpr std::uint32_t strex = 0xe180'3f91U;   // strex r3, r1, [r0]
constexpr std::uint32_t body = 0xe284'4001U;    // add r4, r4, #1
constexpr std::uint32_t attempt = 0xe285'5001U; // add r5, r5, #1
constexpr std::uint32_t cmp_r3 = 0xe353'0000U;  // cmp r3, #0
constexpr std::uint32_t cmp_r5_6 = 0xe355'0006U;
constexpr std::uint32_t svc = 0xef00'0000U;
constexpr std::uint32_t bx_lr = 0xe12f'ff1eU;
[[nodiscard]] constexpr std::uint32_t branch(std::uint32_t condition,
					     int from, int to)
{
	return (condition << 28) | 0x0a00'0000U |
	       signed_field(to - (from + 2), 24);
}
constexpr std::uint32_t ne = 1, lt = 11;
constexpr std::uint32_t clrex = 0xf57f'f01fU;
constexpr std::uint32_t strex_second = 0xe188'3f91U; // strex r3, r1, [r8]
constexpr std::uint32_t ldrex_second = 0xe198'6f9fU; // ldrex r6, [r8]
constexpr std::uint32_t add_r6 = 0xe286'6001U;       // add r6, r6, #1
constexpr std::uint32_t strex_r7 = 0xe188'7f96U;     // strex r7, r6, [r8]
[[nodiscard]] constexpr std::uint32_t bl(int from, int to)
{
	return 0xeb00'0000U | signed_field(to - (from + 2), 24);
}
} // namespace a32

/* The T32 forms, in halfwords, with the registers of the A32 forms. */
namespace t32 {
constexpr std::uint32_t ldrex_1 = 0xe850U, ldrex_2 = 0x2f00U; // r2, [r0]
constexpr std::uint32_t strex_1 = 0xe840U, strex_2 = 0x1300U; // r3, r1, [r0]
constexpr std::uint32_t body = 0x3401U;     // adds r4, #1
constexpr std::uint32_t attempt = 0x3501U;  // adds r5, #1
constexpr std::uint32_t cmp_r3 = 0x2b00U;   // cmp r3, #0
constexpr std::uint32_t cmp_r5_6 = 0x2d06U; // cmp r5, #6
constexpr std::uint32_t svc = 0xdf00U;
[[nodiscard]] constexpr std::uint32_t conditional(unsigned condition, int from,
						  int to)
{
	return 0xd000U | (condition << 8) | signed_field(to - (from + 2), 8);
}
constexpr unsigned eq = 0, ge = 10;
constexpr std::uint32_t clrex_1 = 0xf3bfU, clrex_2 = 0x8f2fU;
constexpr std::uint32_t strex_second_1 = 0xe848U, strex_second_2 = 0x1300U;
[[nodiscard]] constexpr std::uint32_t jump(int from, int to)
{
	return 0xe000U | signed_field(to - (from + 2), 11);
}
} // namespace t32

void repeat(Units &units, std::uint32_t word, unsigned count)
{
	units.insert(units.end(), count, word);
}

/* A load-exclusive, `body` instructions and the SVC: the pair is never
 * completed. */
[[nodiscard]] Units abandoned(Isa isa, unsigned body)
{
	Units units;
	switch (isa) {
	case Isa::a64:
		units.push_back(a64::ldxr);
		repeat(units, a64::body, body);
		units.push_back(a64::svc);
		break;
	case Isa::a32:
		units.push_back(a32::ldrex);
		repeat(units, a32::body, body);
		units.push_back(a32::svc);
		break;
	case Isa::t32:
		units.insert(units.end(), {t32::ldrex_1, t32::ldrex_2});
		repeat(units, t32::body, body);
		units.push_back(t32::svc);
		break;
	}
	return units;
}

/* A load-exclusive, `body` instructions, one store-exclusive (status in w5,
 * r3) and the SVC. */
[[nodiscard]] Units sequence(Isa isa, unsigned body)
{
	Units units;
	switch (isa) {
	case Isa::a64:
		units.push_back(a64::ldxr);
		repeat(units, a64::body, body);
		units.insert(units.end(), {a64::stxr, a64::svc});
		break;
	case Isa::a32:
		units.push_back(a32::ldrex);
		repeat(units, a32::body, body);
		units.insert(units.end(), {a32::strex, a32::svc});
		break;
	case Isa::t32:
		units.insert(units.end(), {t32::ldrex_1, t32::ldrex_2});
		repeat(units, t32::body, body);
		units.insert(units.end(),
			     {t32::strex_1, t32::strex_2, t32::svc});
		break;
	}
	return units;
}

/* The retry loop of a guest: count the attempt, load, `body` instructions,
 * store and run again while the store failed. The status ends zero. */
[[nodiscard]] Units retry_loop(Isa isa, unsigned body)
{
	const int n = static_cast<int>(body);
	Units units;
	switch (isa) {
	case Isa::a64:
		units.insert(units.end(), {a64::attempt, a64::ldxr});
		repeat(units, a64::body, body);
		units.insert(units.end(),
			     {a64::stxr, a64::cbnz_w(5, -(n + 3)), a64::svc});
		break;
	case Isa::a32:
		units.insert(units.end(), {a32::attempt, a32::ldrex});
		repeat(units, a32::body, body);
		units.insert(units.end(),
			     {a32::strex, a32::cmp_r3,
			      a32::branch(a32::ne, n + 4, 0), a32::svc});
		break;
	case Isa::t32:
		/* A conditional branch reaches 128 halfwords back, so the loop
		 * leaves by a short forward branch and returns by a jump. */
		units.insert(units.end(),
			     {t32::attempt, t32::ldrex_1, t32::ldrex_2});
		repeat(units, t32::body, body);
		units.insert(units.end(),
			     {t32::strex_1, t32::strex_2, t32::cmp_r3,
			      t32::conditional(t32::eq, n + 6, n + 8),
			      t32::jump(n + 7, 0), t32::svc});
		break;
	}
	return units;
}

/* A load-exclusive and `body` instructions that are never followed by a
 * store-exclusive, run six times at the one site. */
[[nodiscard]] Units abandon_loop(Isa isa, unsigned body)
{
	const int n = static_cast<int>(body);
	Units units;
	switch (isa) {
	case Isa::a64:
		units.insert(units.end(), {a64::attempt, a64::ldxr});
		repeat(units, a64::body, body);
		units.insert(units.end(), {a64::cmp_x6_6,
					   a64::b_lt(-(n + 3)), a64::svc});
		break;
	case Isa::a32:
		units.insert(units.end(), {a32::attempt, a32::ldrex});
		repeat(units, a32::body, body);
		units.insert(units.end(),
			     {a32::cmp_r5_6, a32::branch(a32::lt, n + 3, 0),
			      a32::svc});
		break;
	case Isa::t32:
		units.insert(units.end(),
			     {t32::attempt, t32::ldrex_1, t32::ldrex_2});
		repeat(units, t32::body, body);
		units.insert(units.end(),
			     {t32::cmp_r5_6,
			      t32::conditional(t32::ge, n + 4, n + 6),
			      t32::jump(n + 5, 0), t32::svc});
		break;
	}
	return units;
}

/* A load-exclusive, `body` instructions, a CLREX, a store-exclusive to the
 * second word (x2, r8) and the SVC: the guest abandoned its pair and stores
 * somewhere else. */
[[nodiscard]] Units clrex_then_store(Isa isa, unsigned body)
{
	Units units;
	switch (isa) {
	case Isa::a64:
		units.push_back(a64::ldxr);
		repeat(units, a64::body, body);
		units.insert(units.end(),
			     {a64::clrex, a64::stxr_second, a64::svc});
		break;
	case Isa::a32:
		units.push_back(a32::ldrex);
		repeat(units, a32::body, body);
		units.insert(units.end(),
			     {a32::clrex, a32::strex_second, a32::svc});
		break;
	case Isa::t32:
		units.insert(units.end(), {t32::ldrex_1, t32::ldrex_2});
		repeat(units, t32::body, body);
		units.insert(units.end(),
			     {t32::clrex_1, t32::clrex_2, t32::strex_second_1,
			      t32::strex_second_2, t32::svc});
		break;
	}
	return units;
}

/* A load-exclusive, `body` instructions, a branch to the next instruction
 * (so that a block starts there), a pair on the second word that the engine
 * runs natively (an increment), and a store-exclusive of the first word's
 * pair: the fused run ended the monitor, so the store fails. A64 and A32. */
[[nodiscard]] Units fused_then_store(Isa isa, unsigned body)
{
	const int n = static_cast<int>(body);
	Units units;
	if (isa == Isa::a64) {
		units.push_back(a64::ldxr);
		repeat(units, a64::body, body);
		units.insert(units.end(),
			     {a64::branch_next, a64::ldxr_second, a64::add_w6,
			      a64::stxr_w7, a64::stxr, a64::svc});
	} else {
		units.push_back(a32::ldrex);
		repeat(units, a32::body, body);
		units.insert(units.end(),
			     {a32::branch(14, n + 1, n + 2), a32::ldrex_second,
			      a32::add_r6, a32::strex_r7, a32::strex,
			      a32::svc});
	}
	return units;
}

/* The retry loop with a call between the load and the store, to a callee at
 * callee_offset of `callee_body` instructions (A64 and A32). */
[[nodiscard]] Units call_loop(Isa isa)
{
	Units units;
	if (isa == Isa::a64) {
		units = {a64::attempt, a64::ldxr, a64::bl(
				 static_cast<int>(callee_offset / 4U) - 2),
			 a64::stxr, a64::cbnz_w(5, -4), a64::svc};
	} else {
		units = {a32::attempt, a32::ldrex,
			 a32::bl(2, static_cast<int>(callee_offset / 4U)),
			 a32::strex, a32::cmp_r3,
			 a32::branch(a32::ne, 5, 0), a32::svc};
	}
	return units;
}

[[nodiscard]] Units callee(Isa isa, unsigned body)
{
	Units units;
	repeat(units, isa == Isa::a64 ? a64::body : a32::body, body);
	units.push_back(isa == Isa::a64 ? a64::ret : a32::bx_lr);
	return units;
}

/* The recursive lock of the Android runtime: the lock word is held, so the
 * fused run side-exits at the branch and the guest stores through the same
 * reservation at the branch's target.
 *
 *   ldaxr w2, [x1]; cbnz w2, held; stxr w3, w4, [x1]; svc;
 *   nop; held: add w2, w2, #1; stxr w3, w2, [x1]; svc */
[[nodiscard]] Units recursive_lock()
{
	return {a64::ldaxr_w2, a64::cbnz_w(2, 4), 0x8803'7c24U, a64::svc,
		0xd503'201fU, a64::add_w2, a64::stxr_w3, a64::svc};
}

/* One guest and the executor that runs it: the engine's dispatches, one run_block at a
 * time, so that a test sees the monitor between two of them. */
class Session final {
public:
	Session(Isa isa, Region &region, std::uint32_t entry = 0)
		: isa_{isa}, region_{region}
	{
		const auto data = region.base() + data_offset;
		const auto address = region.base() + entry;
		if (isa == Isa::a64) {
			cpu_.pc = address;
			cpu_.registers[1] = data;
			cpu_.registers[4] = stored_value;
			cpu_.registers[7] = 1;
			cpu_.tbi_enabled = true;
		} else {
			cpu_.a32 = 1;
			cpu_.pc = isa == Isa::t32 ? key::t32_key(address)
						  : key::a32_key(address);
			cpu_.registers[0] = data;
			cpu_.registers[1] = stored_value;
		}
	}

	void begin()
	{
		require(executor_.begin_execution(region_.generation(), cpu_.pc));
	}
	void end() { executor_.end_execution(); }

	struct Dispatch final {
		EngineEvent event{};
		std::size_t executed{};
	};
	[[nodiscard]] Dispatch dispatch()
	{
		Dispatch result;
		result.event = isa_ == Isa::a64
			? executor_.run_block(cpu_, memory_, region_.generation(),
					      result.executed)
			: executor_.run_a32_block(cpu_, memory_,
						  region_.generation(),
						  result.executed);
		if (result.event != EngineEvent::continued &&
		    result.event != EngineEvent::system_call)
			std::printf("unexpected event %d at pc %#llx\n",
				    static_cast<int>(result.event),
				    static_cast<unsigned long long>(cpu_.pc));
		require(result.event == EngineEvent::continued ||
			result.event == EngineEvent::system_call);
		return result;
	}

	/* One run of the engine's own loop from an entry, as the runtime makes
	 * it: the entry clears the monitor, and the loop ends at the budget, at
	 * the first block boundary where `poll` answers true (an interrupt), or
	 * at an exit of the guest. */
	[[nodiscard]] uml::cpu::ExecutionResult run(
		std::size_t budget, uml::cpu::InterruptPoll poll = nullptr)
	{
		uml::runtime::clear_entry_monitor(cpu_);
		uml::cpu::ExecutionRequest request{
			.cpu = cpu_,
			.memory = memory_,
			.translated_memory = &memory_,
			.generation = region_.generation(),
			.instruction_budget = budget,
			.interrupt = {.poll = poll, .poll_context = &cpu_},
		};
		return isa_ == Isa::a64
			? arm64::detail::run_translated(executor_, request)
			: arm64::jit::a32::run_a32_loop(executor_, request);
	}
	/* The guest's second word, which x2 (r8) holds. */
	void use_second_word()
	{
		cpu_.registers[isa_ == Isa::a64 ? 2 : 8] =
			region_.base() + data_offset + 64U;
	}

	JitExecutor &executor() { return executor_; }
	arm64::CpuState &cpu() { return cpu_; }
	[[nodiscard]] bool open() const { return cpu_.exclusive_size != 0; }
	/* The architectural status register of the store-exclusive. */
	[[nodiscard]] std::uint64_t status() const
	{
		return cpu_.registers[isa_ == Isa::a64 ? 5 : 3];
	}
	[[nodiscard]] std::uint64_t body_count() const
	{
		return cpu_.registers[isa_ == Isa::a64 ? 0 : 4];
	}
	[[nodiscard]] std::uint64_t attempts() const
	{
		return cpu_.registers[isa_ == Isa::a64 ? 6 : 5];
	}
	/* The PC of the program's first instruction, as the guest's site key. */
	[[nodiscard]] std::uint64_t site(std::uint32_t offset) const
	{
		const auto address = region_.base() + offset;
		return isa_ == Isa::a64 ? address
			: isa_ == Isa::t32 ? key::t32_key(address)
					   : key::a32_key(address);
	}

private:
	Isa isa_;
	Region &region_;
	JitExecutor executor_;
	StaticGuestMemory memory_;
	arm64::CpuState cpu_{};
};

[[nodiscard]] unsigned active_reservations()
{
	return arm64::jit::testing::exclusive_monitor_state_for_testing()
		.active_reservations;
}

[[nodiscard]] std::uint32_t data_word(const Region &region)
{
	return region.get32(data_offset);
}

/* Dispatches until the SVC, with a bound that fails a loop that never ends.
 * Returns the number of dispatches. */
unsigned run_to_svc(Session &session, unsigned limit = 4096)
{
	for (unsigned count = 1; count <= limit; ++count)
		if (session.dispatch().event == EngineEvent::system_call)
			return count;
	require(false, "the guest did not reach its SVC");
	return 0;
}

/* The rule on its own, without an executor. */
void the_rule_at_its_edges()
{
	arm64::CpuState cpu{};
	constexpr std::uint64_t site = 0x1000;
	const auto open = [&](std::uint64_t at) {
		cpu.exclusive_size = 4;
		cpu.exclusive_key = 0x40;
		arm64::note_reservation_opened(cpu, at);
	};

	/* A monitor the executor did not open is never aged, whatever passes. */
	cpu.exclusive_size = 4;
	cpu.exclusive_key = 0x40;
	for (unsigned dispatch = 0; dispatch < 1000; ++dispatch)
		require(!arm64::age_reservation(cpu, 1000U));
	require(cpu.exclusive_size == 4 && cpu.exclusive_key == 0x40);
	cpu.clear_exclusive_monitor();

	/* The dispatch that ran the load-exclusive does not age it, however
	 * many instructions it retired before the load. */
	open(site);
	require(!arm64::age_reservation(cpu, 100000U));
	require(cpu.jit_reservation.dispatches == 0 &&
		cpu.jit_reservation.instructions == 0);

	/* Exactly the instruction bound stays; one more is cleared. */
	require(!arm64::age_reservation(cpu, arm64::reservation_bound_instructions));
	require(cpu.exclusive_size == 4);
	require(arm64::age_reservation(cpu, 1U));
	require(cpu.exclusive_size == 0 && cpu.exclusive_key == 0 &&
		cpu.exclusive_address == ~std::uint64_t{0});

	/* The same bound reached in several dispatches. */
	open(site);
	require(!arm64::age_reservation(cpu, 0));
	require(!arm64::age_reservation(cpu, 30U));
	require(!arm64::age_reservation(cpu, 34U));
	require(arm64::age_reservation(cpu, 1U));

	/* Exactly the dispatch bound stays; one more is cleared, whatever the
	 * dispatches retired. */
	open(site);
	require(!arm64::age_reservation(cpu, 0)); // the opening dispatch
	for (unsigned dispatch = 0; dispatch < arm64::reservation_bound_dispatches;
	     ++dispatch)
		require(!arm64::age_reservation(cpu, 0));
	require(cpu.exclusive_size == 4);
	require(arm64::age_reservation(cpu, 0));

	/* A count too large to add saturates, and clears. */
	open(site);
	require(!arm64::age_reservation(cpu, 0));
	require(arm64::age_reservation(
		cpu, std::numeric_limits<std::size_t>::max()));

	/* A store-exclusive after a clearing marks the site that was cleared,
	 * and only after one. */
	open(site);
	arm64::note_store_exclusive(cpu);
	require(!arm64::reservation_site_is_long(cpu.jit_reservation, site));
	require(!arm64::age_reservation(cpu, 0));
	require(arm64::age_reservation(cpu, 1000U));
	require(cpu.jit_reservation.cleared);
	require(!arm64::reservation_site_is_long(cpu.jit_reservation, site));
	arm64::note_store_exclusive(cpu);
	require(!cpu.jit_reservation.cleared);
	require(arm64::reservation_site_is_long(cpu.jit_reservation, site));

	/* The marked site is never cleared by the bound again, at any age. */
	open(site);
	require(!arm64::age_reservation(cpu, 0));
	for (unsigned dispatch = 0; dispatch < 1000; ++dispatch)
		require(!arm64::age_reservation(cpu, 1000U));
	require(cpu.exclusive_size == 4);

	/* An open at another site is cut as before; a new load-exclusive after a
	 * clearing ends the clearing's evidence. */
	constexpr std::uint64_t other = 0x2004;
	using arm64::reservation_life_detail::filter_bit;
	static_assert(filter_bit(site).word != filter_bit(other).word ||
		      filter_bit(site).mask != filter_bit(other).mask);
	open(other);
	require(!arm64::age_reservation(cpu, 0));
	require(arm64::age_reservation(cpu, 1000U));
	open(other);
	require(!cpu.jit_reservation.cleared);
	arm64::note_store_exclusive(cpu);
	require(!arm64::reservation_site_is_long(cpu.jit_reservation, other));

	/* A tick (the end of the slice) with a clearing still unanswered
	 * answers it as a store-exclusive does: the site joins the set. A tick
	 * with nothing to answer marks nothing, and nor does a second one. */
	arm64::CpuState ticked{};
	ticked.exclusive_size = 4;
	ticked.exclusive_key = 0x40;
	arm64::note_reservation_opened(ticked, site);
	require(!arm64::age_reservation(ticked, 0));
	require(arm64::age_reservation(ticked, 1000U));
	require(!arm64::reservation_site_is_long(ticked.jit_reservation, site));
	arm64::note_tick(ticked);
	require(!ticked.jit_reservation.cleared &&
		arm64::reservation_site_is_long(ticked.jit_reservation, site),
		"a tick after a cut left the site to be cut again");
	arm64::CpuState quiet{};
	arm64::note_tick(quiet);
	require(!arm64::reservation_site_is_long(quiet.jit_reservation, 0) &&
		quiet.jit_reservation.long_sites == decltype(
			quiet.jit_reservation.long_sites){},
		"a tick with no clearing marked a site");
	arm64::CpuState open_at_the_tick{};
	open_at_the_tick.exclusive_size = 4;
	open_at_the_tick.exclusive_key = 0x40;
	arm64::note_reservation_opened(open_at_the_tick, site);
	arm64::note_tick(open_at_the_tick);
	require(!arm64::reservation_site_is_long(
		open_at_the_tick.jit_reservation, site),
		"a tick marked the site of a reservation that was never cut");
	/* A load-exclusive after the cut ends its evidence before a tick can
	 * answer it. */
	arm64::CpuState replaced{};
	replaced.exclusive_size = 4;
	replaced.exclusive_key = 0x40;
	arm64::note_reservation_opened(replaced, site);
	require(!arm64::age_reservation(replaced, 0));
	require(arm64::age_reservation(replaced, 1000U));
	replaced.exclusive_size = 4;
	replaced.exclusive_key = 0x40;
	arm64::note_reservation_opened(replaced, other);
	arm64::note_tick(replaced);
	require(!arm64::reservation_site_is_long(replaced.jit_reservation, site),
		"a tick answered a clearing that a later sequence replaced");
	std::printf("the counting rule at its edges\n");
}

/* One dispatch per instruction: the reservation ends at the fifth dispatch
 * that finds it open, not the fourth, and takes its registration with it. */
void single_steps_count_dispatches(unsigned long generation)
{
	Region region{generation, code_base};
	write(region, Isa::a64, abandoned(Isa::a64, 20));
	Session session{Isa::a64, region};
	session.executor().set_single_step(true);
	session.begin();
	require(active_reservations() == 0);
	require(session.dispatch().executed == 1);
	require(session.open() && active_reservations() == 1);
	for (unsigned dispatch = 1;
	     dispatch <= arm64::reservation_bound_dispatches; ++dispatch) {
		require(session.dispatch().executed == 1);
		require(session.open(), "an age within the bound clears");
		require(active_reservations() == 1);
	}
	require(session.dispatch().executed == 1);
	require(!session.open(), "the dispatch past the bound does not clear");
	require(session.cpu().exclusive_key == 0);
	require(active_reservations() == 0, "the registration outlives the monitor");
	session.end();
	std::printf("single steps count dispatches\n");
}

/* The dispatches of a run, observed: the model of the rule is the sum of the
 * dispatches after the one that opened the reservation. */
void an_abandoned_reservation_is_cleared(Isa isa, unsigned long generation)
{
	Region region{generation, code_base};
	write(region, isa, abandoned(isa, 400));
	Session session{isa, region};
	session.begin();
	bool opened = false;
	bool cleared = false;
	unsigned dispatches = 0;
	std::size_t instructions = 0;
	for (unsigned count = 0; count < 4096; ++count) {
		const auto result = session.dispatch();
		if (!opened) {
			opened = session.open();
			if (opened)
				require(active_reservations() == 1);
		} else if (!cleared) {
			++dispatches;
			instructions += result.executed;
			const bool expected =
				dispatches > arm64::reservation_bound_dispatches ||
				instructions > arm64::reservation_bound_instructions;
			if (result.event == EngineEvent::system_call)
				break;
			require(session.open() == !expected,
				"the monitor does not follow the bound");
			cleared = !session.open();
			require(active_reservations() == (cleared ? 0U : 1U));
		}
		if (result.event == EngineEvent::system_call)
			break;
	}
	require(opened && cleared, "an abandoned reservation outlived its bound");
	require(session.cpu().exclusive_key == 0);
	require(!session.open());
	session.end();
	require(active_reservations() == 0);
	std::printf("%s abandoned reservation is cleared within the bound\n",
		    name(isa));
}

/* The first dispatch after the load retires exactly the bound in a block of
 * 64: the reservation stays; the next block ends it. */
void exactly_the_bound_stays(unsigned long generation)
{
	Region region{generation, code_base};
	Units units{a64::ldxr};
	repeat(units, a64::body, 128);
	units.push_back(a64::svc);
	write(region, Isa::a64, units);
	Session session{Isa::a64, region};
	session.begin();
	(void)session.dispatch();
	require(session.open());
	const auto first = session.dispatch();
	require(first.executed == arm64::reservation_bound_instructions,
		"a block of the bound's size is not what the dispatch ran");
	require(session.open(), "exactly the bound clears");
	(void)session.dispatch();
	require(!session.open(), "one past the bound stays");
	session.end();
	std::printf("exactly the bound stays\n");
}

/* A sequence the bound does not touch, and the recursive lock's. */
void a_short_sequence_completes(Isa isa, unsigned long generation)
{
	Region region{generation, code_base};
	write(region, isa, sequence(isa, 8));
	region.put32(data_offset, 0);
	Session session{isa, region};
	session.begin();
	(void)run_to_svc(session);
	require(session.status() == 0, "a short pair failed");
	require(data_word(region) == stored_value);
	require(!session.cpu().jit_reservation.cleared);
	session.end();
	std::printf("%s short sequence completes\n", name(isa));
}

void the_recursive_lock_takes_its_lock(unsigned long generation)
{
	Region region{generation, code_base};
	write(region, Isa::a64, recursive_lock());
	region.put32(data_offset, lock_held);
	Session session{Isa::a64, region};
	session.begin();
	(void)run_to_svc(session);
	require(session.cpu().registers[3] == 0, "the second store-exclusive failed");
	require(data_word(region) == lock_held + 1U);
	require(!session.cpu().jit_reservation.cleared);
	session.end();
	std::printf("the recursive lock takes its lock\n");
}

/* A single store-exclusive after the bound has cleared: it fails, and the
 * guest's loop is what completes. */
void a_cleared_store_exclusive_fails(Isa isa, unsigned long generation)
{
	Region region{generation, code_base};
	write(region, isa, sequence(isa, 200));
	region.put32(data_offset, 0);
	Session session{isa, region};
	session.begin();
	(void)run_to_svc(session);
	require(session.status() == 1, "a store-exclusive after the bound passed");
	require(data_word(region) == 0, "a cleared reservation stored");
	/* It was completing the sequence: the site is known as long now. */
	require(arm64::reservation_site_is_long(session.cpu().jit_reservation,
						session.site(0)),
		"a store-exclusive after the cut did not mark the site");
	session.end();
	std::printf("%s store-exclusive after the bound fails\n", name(isa));
}

/* Progress: a sequence longer than the bound fails once and completes. */
void a_long_sequence_completes(Isa isa, unsigned body, unsigned long generation)
{
	Region region{generation, code_base};
	write(region, isa, retry_loop(isa, body));
	region.put32(data_offset, 0);
	Session session{isa, region};
	session.begin();
	(void)run_to_svc(session);
	require(session.status() == 0);
	require(data_word(region) == stored_value);
	require(session.attempts() == 2,
		"a long sequence took other than one failure and one success");
	require(session.body_count() == 2U * body);
	/* The first attempt's load-exclusive sits at the second unit. */
	require(arm64::reservation_site_is_long(
		session.cpu().jit_reservation,
		session.site(isa == Isa::t32 ? 2U : 4U)));
	session.end();
	require(active_reservations() == 0);
	std::printf("%s sequence of %u instructions completes\n", name(isa), body);
}

/* A call between the load and the store: a short callee completes at the
 * first attempt, a long one after one failure. */
void a_call_between_load_and_store(Isa isa, unsigned callee_body,
				   unsigned attempts, unsigned long generation)
{
	Region region{generation, code_base};
	write(region, isa, call_loop(isa));
	write(region, isa, callee(isa, callee_body), callee_offset);
	region.put32(data_offset, 0);
	Session session{isa, region};
	session.begin();
	(void)run_to_svc(session);
	require(session.status() == 0);
	require(data_word(region) == stored_value);
	require(session.attempts() == attempts,
		"a call between the load and the store");
	session.end();
	std::printf("%s call of %u instructions between load and store completes "
		    "in %u attempt(s)\n",
		    name(isa), callee_body, attempts);
}

/* A reservation only ever abandoned is cut every time, not only the first:
 * evidence, not the clearing, marks a site. */
void abandonment_is_cut_every_time(Isa isa, unsigned long generation)
{
	Region region{generation, code_base};
	/* One instruction a dispatch, so that every pass has the boundaries a
	 * first pass of linked blocks has, and the cut is not a matter of how
	 * far a chain ran. */
	write(region, isa, abandon_loop(isa, 12));
	Session session{isa, region};
	session.executor().set_single_step(true);
	session.begin();
	unsigned cuts = 0;
	bool was_open = false;
	for (unsigned count = 0; count < 4096; ++count) {
		const auto result = session.dispatch();
		const bool is_open = session.open();
		if (was_open && !is_open)
			++cuts;
		was_open = is_open;
		if (result.event == EngineEvent::system_call)
			break;
	}
	require(session.attempts() == 6);
	require(cuts == 6, "an abandoned site stopped being cut");
	require(!arm64::reservation_site_is_long(session.cpu().jit_reservation,
						 session.site(isa == Isa::t32 ? 2U : 4U)));
	session.end();
	std::printf("%s abandonment is cut every time\n", name(isa));
}

/* A guest exit, and the entry that follows, begin a reservation's account
 * afresh: the monitor is cleared at every entry, as the runtime does. */
void an_exit_does_not_carry_an_age(unsigned long generation)
{
	Region region{generation, code_base};
	/* A, 50 instructions, an SVC; B, 50 instructions, an SVC. */
	Units units{a64::ldxr};
	repeat(units, a64::body, 50);
	units.push_back(a64::svc);
	const auto second = static_cast<std::uint32_t>(units.size() * 4U);
	units.push_back(a64::ldxr);
	repeat(units, a64::body, 50);
	units.push_back(a64::svc);
	write(region, Isa::a64, units);
	Session session{Isa::a64, region};
	session.begin();
	(void)run_to_svc(session);
	require(session.open(), "the first window was cut");
	session.end();
	/* Entry: the kernel returns to the other site with no monitor. */
	uml::runtime::clear_entry_monitor(session.cpu());
	session.cpu().pc = region.base() + second;
	session.begin();
	(void)run_to_svc(session);
	require(session.open(), "an age carried over an exit");
	session.end();
	std::printf("an exit does not carry an age\n");
}

/* A signal that arrives after the bound has cleared a reservation, handled
 * by code with no exclusive, and returned from: the interrupted sequence's
 * store-exclusive fails because the entry cleared the monitor, which is no
 * evidence about the site. The loop then takes the bound's own failure
 * (which is evidence) and completes: three attempts, where a clearing that
 * outlived the signal would take two. */
void a_signal_inside_the_window(Isa isa, unsigned long generation)
{
	constexpr std::uint32_t handler = 0xa00U;
	Region region{generation, code_base};
	write(region, isa, retry_loop(isa, 200));
	Units plain;
	repeat(plain, isa == Isa::a64 ? a64::body
		       : isa == Isa::a32 ? a32::body : t32::body, 4);
	plain.push_back(isa == Isa::a64 ? a64::svc
			: isa == Isa::a32 ? a32::svc : t32::svc);
	write(region, isa, plain, handler);
	region.put32(data_offset, 0);
	Session session{isa, region};
	/* One instruction a dispatch: each attempt has the boundaries of a first
	 * pass whether or not its blocks are linked yet. */
	session.executor().set_single_step(true);
	session.begin();
	unsigned count = 0;
	while (!(session.cpu().jit_reservation.cleared && !session.open())) {
		require(++count < 4096, "the bound never cleared");
		(void)session.dispatch();
	}
	require(session.attempts() == 1);
	const auto interrupted = session.cpu().pc;
	session.end();
	/* The signal's entry: no monitor, the handler's frame. */
	uml::runtime::clear_entry_monitor(session.cpu());
	session.cpu().pc = session.site(handler);
	session.begin();
	(void)run_to_svc(session, 100000);
	session.end();
	/* Its return resumes the interrupted instruction. */
	session.cpu().pc = interrupted;
	session.begin();
	(void)run_to_svc(session, 100000);
	require(session.status() == 0);
	require(data_word(region) == stored_value);
	require(session.attempts() == 3,
		"a clearing carried across the signal's entry");
	session.end();
	std::printf("%s signal inside the window\n", name(isa));
}

/* The signal's store-exclusive is not the evidence of the bound: with the
 * monitor cleared by an entry, not by the bound, the site stays unmarked. */
void an_entry_clear_marks_nothing(unsigned long generation)
{
	Region region{generation, code_base};
	write(region, Isa::a64, sequence(Isa::a64, 8));
	region.put32(data_offset, 0);
	Session session{Isa::a64, region};
	session.begin();
	(void)session.dispatch();
	require(session.open());
	session.end();
	uml::runtime::clear_entry_monitor(session.cpu());
	session.begin();
	(void)run_to_svc(session);
	require(session.status() == 1, "the entry did not end the reservation");
	require(!arm64::reservation_site_is_long(session.cpu().jit_reservation,
						 session.site(0)));
	session.end();
	std::printf("an entry's clear marks no site\n");
}

/* A clearing in one run is not the evidence of the next run's store-exclusive. */
void a_clearing_does_not_outlive_its_run(unsigned long generation)
{
	Region region{generation, code_base};
	write(region, Isa::a64, abandoned(Isa::a64, 200));
	/* The next run's store-exclusive, with no load before it. */
	const auto stray = static_cast<std::uint32_t>(abandoned(Isa::a64, 200).size() * 4U);
	region.put32(stray, a64::stxr);
	region.put32(stray + 4U, a64::svc);
	region.changed(stray, 8);
	Session session{Isa::a64, region};
	session.begin();
	unsigned count = 0;
	while (!session.cpu().jit_reservation.cleared) {
		require(++count < 4096);
		(void)session.dispatch();
	}
	session.end();
	uml::runtime::clear_entry_monitor(session.cpu());
	session.cpu().pc = region.base() + stray;
	session.begin();
	(void)run_to_svc(session);
	require(!arm64::reservation_site_is_long(session.cpu().jit_reservation,
						 session.site(0)),
		"a clearing of an earlier run marked a site");
	session.end();
	std::printf("a clearing does not outlive its run\n");
}

/* Two vCPUs increment a word through a sequence the bound cuts, each from
 * its own executor on its own thread: every increment lands exactly once. */
void contending_vcpus_exclude_each_other(unsigned long generation)
{
	constexpr unsigned increments = 300;
	Region region{generation, code_base};
	Units units{a64::ldxr, 0x1100'0463U /* add w3, w3, #1 */};
	repeat(units, a64::body, 100);
	units.insert(units.end(),
		     {0x8805'7c23U /* stxr w5, w3, [x1] */,
		      a64::cbnz_w(5, -(103)),
		      0xd100'04e7U /* sub x7, x7, #1 */,
		      a64::cbnz_x7(-(105)), a64::svc});
	write(region, Isa::a64, units);
	region.put32(data_offset, 0);
	std::barrier start{2};
	std::atomic<bool> failed{false};
	const auto worker = [&] {
		Session session{Isa::a64, region};
		session.cpu().registers[7] = increments;
		session.begin();
		start.arrive_and_wait();
		for (unsigned count = 0; count < 2'000'000; ++count)
			if (session.dispatch().event == EngineEvent::system_call)
				break;
		if (session.cpu().registers[7] != 0)
			failed = true;
		session.end();
	};
	std::thread other{worker};
	worker();
	other.join();
	require(!failed.load(), "a vCPU did not finish its increments");
	require(data_word(region) == 2U * increments,
		"an increment was lost or repeated");
	require(active_reservations() == 0);
	std::printf("two vCPUs contending through cut sequences exclude each "
		    "other\n");
}


/* A poll that answers true once the bound has cleared a reservation: an
 * interrupt that arrives between the cut and the store-exclusive. */
bool after_the_cut(void *context) noexcept
{
	const auto &cpu = *static_cast<const arm64::CpuState *>(context);
	return cpu.jit_reservation.cleared && cpu.exclusive_size == 0;
}

/* A poll that answers true while a reservation is open: an interrupt that
 * arrives before the cut. */
bool while_open(void *context) noexcept
{
	return static_cast<const arm64::CpuState *>(context)->exclusive_size != 0;
}

constexpr std::size_t unbounded = std::size_t{1} << 40;

enum class Tick { interrupt, budget };

[[nodiscard]] const char *name(Tick tick) noexcept
{
	return tick == Tick::interrupt ? "interrupt" : "instruction-budget";
}

/* The budget at which a run of `isa`'s retry loop ends right after the bound
 * has cleared the reservation: measured on a run of its own, whose
 * interrupt ends at the cut. */
[[nodiscard]] std::size_t budget_at_the_cut(Isa isa, unsigned long generation)
{
	Region region{generation, code_base};
	write(region, isa, retry_loop(isa, 200));
	Session session{isa, region};
	const auto result = session.run(unbounded, after_the_cut);
	require(result.reason == uml::cpu::ExitReason::interrupt,
		"the bound never cleared the reservation");
	return result.retired_instructions;
}

/* A run that a tick ends after the bound cut the reservation and before its
 * store-exclusive: the tick marks the site, so the retry completes at its
 * second attempt, as it does when nothing ends the slice. A long sequence
 * under AOT code ticks there at every attempt, since each return the cut lets
 * in is charged tens of units. */
void a_tick_after_the_cut_exempts_the_site(Isa isa, Tick tick,
					   unsigned long generation)
{
	const auto budget = tick == Tick::budget
		? budget_at_the_cut(isa, generation + 0x1000UL) : 0U;
	Region region{generation, code_base};
	write(region, isa, retry_loop(isa, 200));
	region.put32(data_offset, 0);
	Session session{isa, region};
	const auto site = session.site(isa == Isa::t32 ? 2U : 4U);
	const auto first = tick == Tick::interrupt
		? session.run(unbounded, after_the_cut)
		: session.run(budget);
	require(first.reason == (tick == Tick::interrupt
		? uml::cpu::ExitReason::interrupt
		: uml::cpu::ExitReason::instruction_budget));
	const auto &life = session.cpu().jit_reservation;
	require(!session.open() && session.attempts() == 1 &&
		data_word(region) == 0,
		"the run did not end between the cut and the store");
	require(!life.cleared, "a tick left the clearing unanswered");
	require(arm64::reservation_site_is_long(life, site),
		"a tick after a cut left the site to be cut again");
	const auto second = session.run(unbounded);
	require(second.reason == uml::cpu::ExitReason::system_call);
	require(session.status() == 0 && data_word(region) == stored_value);
	require(session.attempts() == 2,
		"a retry after a tick took more than one failure");
	std::printf("%s %s tick after the cut exempts the site\n", name(isa),
		    name(tick));
}

/* A tick before the cut is no evidence of anything: the entry that follows
 * cleared the monitor, the store-exclusive fails on that, and the bound cuts
 * the next attempt. The loop still completes, at the third attempt. */
void a_tick_before_the_cut_is_no_evidence(Isa isa, Tick tick,
					  unsigned long generation)
{
	Region region{generation, code_base};
	write(region, isa, retry_loop(isa, 200));
	region.put32(data_offset, 0);
	Session session{isa, region};
	const auto first = tick == Tick::interrupt
		? session.run(unbounded, while_open)
		: session.run(2);
	require(first.reason == (tick == Tick::interrupt
		? uml::cpu::ExitReason::interrupt
		: uml::cpu::ExitReason::instruction_budget));
	require(session.open() && !session.cpu().jit_reservation.cleared,
		"the run did not end inside the window, before the cut");
	require(!arm64::reservation_site_is_long(
		session.cpu().jit_reservation,
		session.site(isa == Isa::t32 ? 2U : 4U)),
		"a tick before the cut marked a site");
	const auto second = session.run(unbounded);
	require(second.reason == uml::cpu::ExitReason::system_call);
	require(session.status() == 0 && data_word(region) == stored_value);
	require(session.attempts() == 3,
		"a tick before the cut took other than three attempts");
	std::printf("%s %s tick before the cut completes in three attempts\n",
		    name(isa), name(tick));
}

/* What the kernel does between the end of a slice and the resumption of the
 * task, which the executor cannot know: another task's entry on the carrier,
 * a signal's handler, the task coming back on another carrier, and whether
 * the first slice ended before the cut. */
struct Schedule final {
	bool other_task{};
	bool signal{};
	bool carrier{};
	bool early{};
	/* The first slice ends in an instruction-budget exit at the cut,
	 * not an interrupt. */
	bool budget{};
	/* The move to the other carrier comes first, then the signal, then
	 * the other task. */
	bool reversed{};
};

/* The architectural state of a task, which the kernel loads into whichever
 * carrier it runs on; the carrier's own account of reservations stays. */
void move_task(Session &from, Session &to)
{
	auto &source = from.cpu();
	auto &target = to.cpu();
	target.registers = source.registers;
	target.sp = source.sp;
	target.pc = source.pc;
	target.nzcv = source.nzcv;
	target.tls = source.tls;
	target.a32 = source.a32;
	target.a32_q = source.a32_q;
	target.a32_itstate = source.a32_itstate;
	target.a32_ge_mask = source.a32_ge_mask;
	target.a32_fpscr_nzcv = source.a32_fpscr_nzcv;
	target.a32_tpidruro = source.a32_tpidruro;
}

[[nodiscard]] std::uint32_t svc_unit(Isa isa) noexcept
{
	return isa == Isa::a64 ? a64::svc
		: isa == Isa::a32 ? a32::svc : t32::svc;
}

/* A long pair that is cut and ends its slice at the cut, as one under AOT
 * code does, completes under every schedule of what the kernel does at the
 * end of the slice, within one attempt on each carrier it visits and one more.
 * Before the tick marked the site, another task's entry or a move to another
 * carrier at every slice end left it failing for good, which the code before
 * the bound completed at its first attempt. */
void a_long_pair_completes_under_every_schedule(Isa isa, Schedule schedule,
						unsigned long generation)
{
	constexpr std::uint32_t handler = 0xa00U;
	constexpr std::uint32_t other = 0xb00U;
	Region region{generation, code_base};
	write(region, isa, retry_loop(isa, 200));
	Units plain;
	repeat(plain, isa == Isa::a64 ? a64::body
		       : isa == Isa::a32 ? a32::body : t32::body, 4);
	plain.push_back(svc_unit(isa));
	write(region, isa, plain, handler);
	write(region, isa, {svc_unit(isa)}, other);
	region.put32(data_offset, 0);
	/* The schedule's bits, in the order of the struct, for a failure. */
	char label[8]{};
	{
		const bool bits[]{schedule.other_task, schedule.signal,
				  schedule.carrier, schedule.early,
				  schedule.budget, schedule.reversed};
		for (std::size_t index = 0; index < std::size(bits); ++index)
			label[index] = bits[index] ? '1' : '0';
	}
	const auto first_budget = schedule.budget
		? budget_at_the_cut(isa, generation + 0x1000UL) : 0U;
	std::array<std::unique_ptr<Session>, 2> carriers{
		std::make_unique<Session>(isa, region),
		std::make_unique<Session>(isa, region)};
	Session *at = carriers[0].get();
	const auto run_other = [&] {
		at->cpu().pc = at->site(other);
		require(at->run(unbounded).reason ==
			uml::cpu::ExitReason::system_call);
	};
	const auto run_handler = [&] {
		at->cpu().pc = at->site(handler);
		require(at->run(unbounded).reason ==
			uml::cpu::ExitReason::system_call);
	};
	const auto change_carrier = [&](std::uint64_t resume_at) {
		at->cpu().pc = resume_at;
		Session *to = at == carriers[0].get() ? carriers[1].get()
						       : carriers[0].get();
		move_task(*at, *to);
		at = to;
	};
	for (unsigned slices = 0;; ++slices) {
		if (slices >= 12)
			std::printf("%s schedule %s\n", name(isa), label);
		require(slices < 12, "a long pair never completed");
		const auto result = slices == 0 && schedule.budget
			? at->run(first_budget)
			: at->run(unbounded,
				  slices == 0 && schedule.early ? while_open
								: after_the_cut);
		if (result.reason == uml::cpu::ExitReason::system_call)
			break;
		require(result.reason == (slices == 0 && schedule.budget
			? uml::cpu::ExitReason::instruction_budget
			: uml::cpu::ExitReason::interrupt));
		const auto resume_at = at->cpu().pc;
		if (schedule.reversed) {
			if (schedule.carrier)
				change_carrier(resume_at);
			if (schedule.signal)
				run_handler();
			if (schedule.other_task)
				run_other();
		} else {
			if (schedule.other_task)
				run_other();
			if (schedule.signal)
				run_handler();
			if (schedule.carrier)
				change_carrier(resume_at);
		}
		at->cpu().pc = resume_at;
	}
	require(at->status() == 0 && data_word(region) == stored_value);
	const unsigned limit = (schedule.carrier ? 2U : 1U) + 1U +
			       (schedule.early ? 1U : 0U);
	if (at->attempts() > limit)
		std::printf("%s schedule %s: %llu attempts, at most %u "
			    "expected\n",
			    name(isa), label,
			    static_cast<unsigned long long>(at->attempts()),
			    limit);
	require(at->attempts() <= limit,
		"a long pair took more attempts than carriers it visited");
	std::printf("%s long pair under the schedule %s completes in %llu "
		    "attempts\n",
		    name(isa), label,
		    static_cast<unsigned long long>(at->attempts()));
}

/* A reservation at a site the tick exempted is what an open reservation was
 * before the bound: a write by another vCPU between the load-exclusive and
 * the store-exclusive, of the value that is there already included, still
 * fails the store-exclusive. Without `learn` the pair is short and the bound
 * never touches it, which is the control. */
void a_write_in_an_exempt_pair_is_noticed(Isa isa, unsigned long generation,
					  bool learn = true)
{
	constexpr std::uint32_t holder_entry = 0x400U;
	constexpr std::uint32_t writer_entry = 0xe00U;
	Region region{generation, code_base};
	write(region, isa, sequence(isa, learn ? 300 : 8), holder_entry);
	Units store;
	switch (isa) {
	case Isa::a64:
		store = {a64::str_w6, a64::svc};
		break;
	case Isa::a32:
		store = {0xe580'6000U /* str r6, [r0] */, a32::svc};
		break;
	case Isa::t32:
		store = {0x6006U /* str r6, [r0] */, t32::svc};
		break;
	}
	write(region, isa, store, writer_entry);
	region.put32(data_offset, 0);
	std::atomic<unsigned> turn{0};
	const auto step = [&](unsigned number, auto &&body) {
		const auto until = std::chrono::steady_clock::now() +
				   std::chrono::seconds{20};
		while (turn.load(std::memory_order_acquire) != number) {
			require(std::chrono::steady_clock::now() < until,
				"a vCPU waited for its turn too long");
			std::this_thread::yield();
		}
		body();
		turn.store(number + 1U, std::memory_order_release);
	};
	std::thread holder{[&] {
		Session session{isa, region, holder_entry};
		/* The cut and the tick that follows it mark the site. */
		if (learn) {
			require(session.run(unbounded, after_the_cut).reason ==
				uml::cpu::ExitReason::interrupt);
			require(arm64::reservation_site_is_long(
					session.cpu().jit_reservation,
					session.site(holder_entry)),
				"the tick after the cut did not mark the site");
			session.cpu().pc = session.site(holder_entry);
			uml::runtime::clear_entry_monitor(session.cpu());
		}
		session.begin();
		step(0, [&] {
			(void)session.dispatch();
			require(session.open(),
				"the load-exclusive opened no reservation");
			/* Well past the bound, and still open. */
			std::size_t after = 0;
			while (learn &&
			       after <= 2 * arm64::reservation_bound_instructions) {
				after += session.dispatch().executed;
				require(session.open(),
					"the exempt site was cut");
			}
		});
		step(2, [&] {
			(void)run_to_svc(session);
			require(session.status() == 1,
				"a store-exclusive succeeded after a store to its word");
			require(data_word(region) == 0,
				"the holder's store reached memory");
		});
		session.end();
	}};
	std::thread writer{[&] {
		Session session{isa, region, writer_entry};
		session.begin();
		step(1, [&] {
			(void)run_to_svc(session);
			require(data_word(region) == 0);
		});
		session.end();
	}};
	holder.join();
	writer.join();
	require(active_reservations() == 0);
	std::printf("%s a write in a %s pair is noticed\n", name(isa),
		    learn ? "exempt" : "short");
}

/* The price of the rule, pinned: an abandoned reservation that a tick ends
 * before the guest's next exclusive leaves its site exempt, and a later
 * abandonment there stays open as it did before the bound. */
void an_abandoned_site_after_a_tick_stays_open(unsigned long generation)
{
	Region region{generation, code_base};
	write(region, Isa::a64, abandoned(Isa::a64, 200));
	Session session{Isa::a64, region};
	require(session.run(unbounded, after_the_cut).reason ==
		uml::cpu::ExitReason::interrupt);
	require(arm64::reservation_site_is_long(session.cpu().jit_reservation,
						session.site(0)));
	session.cpu().pc = session.site(0);
	uml::runtime::clear_entry_monitor(session.cpu());
	session.begin();
	(void)run_to_svc(session);
	require(session.open() && !session.cpu().jit_reservation.cleared,
		"the exempt site was cut");
	session.end();
	std::printf("an abandoned site after a tick stays open\n");
}

bool always(void *) noexcept
{
	return true;
}

/* An interrupt pending as a run begins ends it before any block runs, which
 * changes nothing of what the run before left: a clearing the guest's SVC
 * left behind is not answered by it, and does not become evidence for the
 * run after it. */
void an_interrupt_before_any_block_changes_nothing(unsigned long generation)
{
	Region region{generation, code_base};
	write(region, Isa::a64, abandoned(Isa::a64, 200));
	const auto stray =
		static_cast<std::uint32_t>(abandoned(Isa::a64, 200).size() * 4U);
	region.put32(stray, a64::stxr);
	region.put32(stray + 4U, a64::svc);
	region.changed(stray, 8);
	Session session{Isa::a64, region};
	require(session.run(unbounded).reason ==
		uml::cpu::ExitReason::system_call);
	require(session.cpu().jit_reservation.cleared,
		"the first run did not leave a clearing behind");
	session.cpu().pc = region.base() + stray;
	const auto idle = session.run(unbounded, always);
	require(idle.reason == uml::cpu::ExitReason::interrupt &&
		idle.retired_instructions == 0);
	require(!arm64::reservation_site_is_long(session.cpu().jit_reservation,
						 session.site(0)),
		"a run that ran nothing answered a clearing it did not make");
	require(session.run(unbounded).reason ==
		uml::cpu::ExitReason::system_call);
	require(session.status() == 1);
	require(!arm64::reservation_site_is_long(session.cpu().jit_reservation,
						 session.site(0)),
		"a clearing of an earlier run marked a site");
	std::printf("an interrupt before any block changes nothing\n");
}

/* A CLREX ends the evidence of a cut as it ends the monitor: a
 * store-exclusive that follows (to another word) is not the pair the cut
 * ended, and marks nothing. */
void a_clrex_ends_the_evidence(Isa isa, unsigned long generation)
{
	Region region{generation, code_base};
	write(region, isa, clrex_then_store(isa, 150));
	Session session{isa, region};
	session.use_second_word();
	session.begin();
	bool cut = false;
	for (unsigned count = 0;; ++count) {
		require(count < 4096, "the guest did not reach its SVC");
		const auto result = session.dispatch();
		cut = cut || session.cpu().jit_reservation.cleared;
		if (result.event == EngineEvent::system_call)
			break;
	}
	require(cut, "the bound never cut the reservation");
	require(session.status() == 1, "the store after a CLREX succeeded");
	require(!arm64::reservation_site_is_long(session.cpu().jit_reservation,
						 session.site(0)),
		"a CLREX left the evidence of the cut to a later store");
	session.end();
	std::printf("%s CLREX ends the evidence of a cut\n", name(isa));
}

/* The same for the store-exclusive of a fused run, which runs natively and
 * ends the monitor in generated code. */
void a_fused_run_ends_the_evidence(Isa isa, unsigned long generation)
{
	Region region{generation, code_base};
	write(region, isa, fused_then_store(isa, 150));
	region.put32(data_offset, 0);
	Session session{isa, region};
	session.use_second_word();
	session.begin();
	bool cut = false;
	for (unsigned count = 0;; ++count) {
		require(count < 4096, "the guest did not reach its SVC");
		const auto result = session.dispatch();
		cut = cut || session.cpu().jit_reservation.cleared;
		if (result.event == EngineEvent::system_call)
			break;
	}
	require(cut, "the bound never cut the reservation");
	/* The increment ran natively: it opened no software reservation. */
	require(session.cpu().jit_reservation.site == session.site(0),
		"the pair was not run natively");
	/* Its own store-exclusive may fail (nothing here is to say it must
	 * not); what matters is that the pair ran, and ended the monitor. */
	require(session.cpu().registers[6] == 1,
		"the fused pair did not run");
	require(session.status() == 1, "the store after a fused run succeeded");
	require(!arm64::reservation_site_is_long(session.cpu().jit_reservation,
						 session.site(0)),
		"a fused run left the evidence of the cut to a later store");
	session.end();
	std::printf("%s fused run ends the evidence of a cut\n", name(isa));
}

/* A guest that leaves the entry after every failed store-exclusive and
 * retries the same long pair across entries keeps what it learned: the
 * second attempt completes. A learned site that did not outlive the entry
 * would fail every attempt. */
void a_retry_across_entries_completes(Isa isa, unsigned long generation)
{
	constexpr unsigned body = 200;
	Region region{generation, code_base};
	write(region, isa, retry_loop(isa, body));
	region.put32(data_offset, 0);
	Session session{isa, region};
	/* The instruction after the store-exclusive, where a dispatch ends. */
	const auto after_store = session.site(
		isa == Isa::t32 ? (body + 5U) * 2U : (body + 3U) * 4U);
	session.begin();
	unsigned entries = 1;
	for (unsigned count = 0;; ++count) {
		require(count < 4096,
			"a long pair retried across entries never completed");
		if (session.dispatch().event == EngineEvent::system_call)
			break;
		/* A failed store ends the entry, and the guest comes back with
		 * no monitor. */
		if (session.cpu().pc == after_store && session.status() != 0) {
			session.end();
			uml::runtime::clear_entry_monitor(session.cpu());
			session.begin();
			++entries;
		}
	}
	require(session.status() == 0 && data_word(region) == stored_value);
	require(session.attempts() == 2 && entries == 2,
		"a learned site did not outlive the guest's entries");
	session.end();
	std::printf("%s retry across entries completes\n", name(isa));
}

/* A signal handler that runs a pair of its own inside the window: its
 * success, or its own cut, says nothing about the interrupted site. */
void a_signal_handler_with_a_pair(Isa isa, unsigned long generation)
{
	constexpr std::uint32_t handler = 0xa00U;
	Region region{generation, code_base};
	write(region, isa, retry_loop(isa, 200));
	write(region, isa, sequence(isa, 8), handler);
	region.put32(data_offset, 0);
	Session session{isa, region};
	session.executor().set_single_step(true);
	session.begin();
	const auto outer = session.site(isa == Isa::t32 ? 2U : 4U);
	unsigned count = 0;
	while (!(session.cpu().jit_reservation.cleared && !session.open())) {
		require(++count < 4096, "the bound never cleared");
		(void)session.dispatch();
	}
	require(session.attempts() == 1);
	const auto interrupted = session.cpu().pc;
	session.end();
	/* The signal's entry: the handler's own pair completes, in blocks, not
	 * one instruction a dispatch, which no pair of any length survives. */
	uml::runtime::clear_entry_monitor(session.cpu());
	session.cpu().pc = session.site(handler);
	session.executor().set_single_step(false);
	session.begin();
	(void)run_to_svc(session, 100000);
	require(session.status() == 0, "the handler's pair failed");
	require(data_word(region) == stored_value);
	require(!arm64::reservation_site_is_long(session.cpu().jit_reservation,
						 outer),
		"the handler's pair marked the interrupted site");
	session.end();
	/* Its return resumes the interrupted instruction. */
	uml::runtime::clear_entry_monitor(session.cpu());
	session.cpu().pc = interrupted;
	session.executor().set_single_step(true);
	session.begin();
	(void)run_to_svc(session, 100000);
	require(session.status() == 0);
	require(session.attempts() == 3,
		"a signal handler's pair changed what the loop learned");
	session.end();
	std::printf("%s signal handler with a pair of its own\n", name(isa));
}

/* Three vCPUs: one abandons a reservation on a word and the bound cuts it
 * while a second vCPU holds a live reservation on the same word, and the
 * third stores the value that is already there with a plain store. The
 * second vCPU's store-exclusive must fail: a store to the word is what ends
 * its reservation, whatever the value, and the first vCPU's cut must not
 * have stopped the stores from being tracked. */
void a_cut_leaves_another_vcpus_reservation_tracked(unsigned long generation)
{
	constexpr std::uint32_t holder_entry = 0x400U;
	constexpr std::uint32_t writer_entry = 0x600U;
	Region region{generation, code_base};
	write(region, Isa::a64, abandoned(Isa::a64, 200));
	write(region, Isa::a64, sequence(Isa::a64, 8), holder_entry);
	write(region, Isa::a64, {a64::str_w6, a64::svc}, writer_entry);
	region.put32(data_offset, 0);
	std::atomic<unsigned> turn{0};
	/* A step runs on the thread that owns that vCPU, in order. */
	const auto step = [&](unsigned number, auto &&body) {
		const auto until = std::chrono::steady_clock::now() +
				   std::chrono::seconds{20};
		while (turn.load(std::memory_order_acquire) != number) {
			require(std::chrono::steady_clock::now() < until,
				"a vCPU waited for its turn too long");
			std::this_thread::yield();
		}
		body();
		turn.store(number + 1U, std::memory_order_release);
	};
	/* The holder: opens its reservation first, stores last. */
	std::thread holder{[&] {
		Session session{Isa::a64, region, holder_entry};
		session.begin();
		step(0, [&] {
			(void)session.dispatch();
			require(session.open() && active_reservations() == 1);
		});
		step(4, [&] {
			(void)run_to_svc(session);
			require(session.status() == 1,
				"a store-exclusive succeeded after a store to its word");
			require(data_word(region) == 0,
				"the holder's store reached memory");
		});
		session.end();
	}};
	/* The abandoner: its reservation is cut while the holder's stands. */
	std::thread abandoner{[&] {
		Session session{Isa::a64, region};
		session.begin();
		step(1, [&] {
			(void)session.dispatch();
			require(active_reservations() == 2);
		});
		step(2, [&] {
			unsigned count = 0;
			while (session.open()) {
				require(++count < 4096, "the bound never cut");
				(void)session.dispatch();
			}
			require(session.cpu().jit_reservation.cleared);
			require(active_reservations() == 1,
				"the cut ended more than its own registration");
		});
		session.end();
	}};
	/* The writer: stores the value that is there already. */
	std::thread writer{[&] {
		Session session{Isa::a64, region, writer_entry};
		session.begin();
		step(3, [&] {
			(void)run_to_svc(session);
			require(data_word(region) == 0);
		});
		session.end();
	}};
	holder.join();
	abandoner.join();
	writer.join();
	require(active_reservations() == 0);
	std::printf("a cut leaves another vCPU's reservation tracked\n");
}

} // namespace

/* With any argument the rule's own test is skipped, so that a change to the
 * rule shows in the executor's tests as well. */
int main(int argc, char **)
{
	const uml::testing::RuntimeTestRoute runtime_route;
	constexpr std::size_t mib = std::size_t{1024} * 1024U;
	require(arm64::set_jit_cache_budget(4U * 256U * mib, 4));
	unsigned long generation = 0x30a4'2000UL;
	if (argc < 2)
		the_rule_at_its_edges();
	single_steps_count_dispatches(generation++);
	exactly_the_bound_stays(generation++);
	the_recursive_lock_takes_its_lock(generation++);
	for (const auto isa : {Isa::a64, Isa::a32, Isa::t32}) {
		an_abandoned_reservation_is_cleared(isa, generation++);
		a_short_sequence_completes(isa, generation++);
		a_cleared_store_exclusive_fails(isa, generation++);
		a_long_sequence_completes(isa, 100, generation++);
		abandonment_is_cut_every_time(isa, generation++);
		a_signal_inside_the_window(isa, generation++);
		a_tick_after_the_cut_exempts_the_site(isa, Tick::interrupt,
						      generation++);
		a_tick_after_the_cut_exempts_the_site(isa, Tick::budget,
						      generation++);
		a_tick_before_the_cut_is_no_evidence(isa, Tick::interrupt,
						     generation++);
		a_tick_before_the_cut_is_no_evidence(isa, Tick::budget,
						     generation++);
		for (unsigned bits = 0; bits < 64; ++bits) {
			const Schedule schedule{
				.other_task = (bits & 1U) != 0U,
				.signal = (bits & 2U) != 0U,
				.carrier = (bits & 4U) != 0U,
				.early = (bits & 8U) != 0U,
				.budget = (bits & 16U) != 0U,
				.reversed = (bits & 32U) != 0U};
			const auto kinds = (schedule.other_task ? 1U : 0U) +
					   (schedule.signal ? 1U : 0U) +
					   (schedule.carrier ? 1U : 0U);
			/* An early first slice ends before the cut, so there
			 * is no budget to measure; one thing between the
			 * slices has no order. */
			if ((schedule.early && schedule.budget) ||
			    (schedule.reversed && kinds < 2U))
				continue;
			a_long_pair_completes_under_every_schedule(
				isa, schedule, generation++);
		}
		a_write_in_an_exempt_pair_is_noticed(isa, generation++, false);
		a_write_in_an_exempt_pair_is_noticed(isa, generation++);
		a_clrex_ends_the_evidence(isa, generation++);
		a_retry_across_entries_completes(isa, generation++);
		a_signal_handler_with_a_pair(isa, generation++);
	}
	for (const auto isa : {Isa::a64, Isa::a32})
		a_fused_run_ends_the_evidence(isa, generation++);
	an_abandoned_site_after_a_tick_stays_open(generation++);
	an_interrupt_before_any_block_changes_nothing(generation++);
	a_long_sequence_completes(Isa::a64, 1500, generation++);
	for (const auto isa : {Isa::a64, Isa::a32}) {
		a_call_between_load_and_store(isa, 3, 1, generation++);
		a_call_between_load_and_store(isa, 150, 2, generation++);
	}
	an_exit_does_not_carry_an_age(generation++);
	an_entry_clear_marks_nothing(generation++);
	a_clearing_does_not_outlive_its_run(generation++);
	contending_vcpus_exclude_each_other(generation++);
	a_cut_leaves_another_vcpus_reservation_tracked(generation++);
	return 0;
}
