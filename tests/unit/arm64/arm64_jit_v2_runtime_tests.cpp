// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * The v2 backend's entry and exits: the trampoline that enters a unit, the
 * exit table (resume PC and refund of each kind of exit, and the progress
 * budget they feed), the frame a host unwinder walks through translated
 * code, and the thunks every slab of the arena carries.
 */
#include "jit_test_support.hpp"
#include "cpu/arm64/jit/jit_runtime_contract.hpp"
#include "cpu/arm64/jit/v2/v2_runtime.hpp"
#include "cpu/arm64/jit/v2/v2_unit.hpp"

#include <array>
#include <atomic>
#include <csignal>
#include <cstdint>
#include <cstring>
#include <dlfcn.h>
#include <execinfo.h>
#include <memory>
#include <pthread.h>
#include <set>
#include <thread>
#include <vector>

using namespace uml::emulator::tests;

namespace {

namespace arm64 = uml::cpu::arm64;
namespace v2 = uml::cpu::arm64::jit::v2;
using arm64::CpuState;
using uml::cpu::arm64::jit::detail::ExecutableArena;
using v2::Event;
using v2::ExitKind;
using v2::UnitBuilder;

constexpr std::uint64_t unit_pc = 0x4f00'0000;
constexpr std::uint32_t add_x0_one = 0x9100'0400U;   // add x0, x0, #1
constexpr std::uint32_t nop = 0xd503'201fU;

struct Outcome final {
	Event event{};
	std::size_t retired{};
};

/* The one caller of the trampoline, with a name the unwinder checks. */
extern "C" [[gnu::noinline]] std::uint64_t uml_v2_test_enter(
	CpuState *cpu, uml::memory::Tlb *tlb, const void *entry,
	std::int64_t budget, std::int64_t b0)
{
	const auto result = uml_arm64_jit_v2_enter(cpu, tlb, entry, budget, b0);
	asm volatile("" ::: "memory");
	return result;
}

[[nodiscard]] Outcome unpack(std::uint64_t result)
{
	const auto [event, retired] = arm64::unpack_jit_result(result);
	return {event, retired};
}

class Fixture final {
public:
	explicit Fixture(std::size_t arena_bytes = 1024 * 1024,
			 std::size_t slab_bytes = 0)
		: arena{arena_bytes}, tlb{std::make_unique<uml::memory::Tlb>()}
	{
		require(arena.valid());
		if (slab_bytes == 0)
			v2::use_slabs(arena);
		else
			arena.enable_slabs(v2::thunk_words(), slab_bytes);
	}

	/* Installs the unit and returns its code. */
	[[nodiscard]] const void *install(UnitBuilder &unit)
	{
		unit.finish();
		require(unit.ok());
		const auto installed = v2::install(arena, unit.words(), unit.fixups());
		require(installed.status == v2::InstallStatus::installed);
		return installed.code;
	}

	[[nodiscard]] Outcome run(const void *code, CpuState &cpu,
				  std::int64_t budget = v2::dispatch_budget)
	{
		return unpack(
			uml_v2_test_enter(&cpu, tlb.get(), code, budget, budget));
	}

	ExecutableArena arena;
	std::unique_ptr<uml::memory::Tlb> tlb;
};

[[nodiscard]] CpuState distinct_state()
{
	CpuState cpu{};
	for (unsigned index = 0; index < 31; ++index)
		cpu.registers[index] = 0x0101'0101'0000'0000ULL * (index + 1U) + index;
	cpu.sp = 0x7fff'1234'5670ULL;
	cpu.pc = 0x1111;
	return cpu;
}

/* The design's exit table, as the rows of its section 2 state it. */
void the_exit_table_gives_each_exit_its_resume_and_refund()
{
	constexpr std::uint32_t length = 9;
	for (std::uint32_t index = 0; index < length; ++index) {
		const std::uint64_t pc = unit_pc + 4U * index;
		const std::uint64_t target = 0x5000'0000;
		/* external conditional (taken), end, SVC, BRK, illegal, semantic,
		 * ISB: the instruction counts; its resume is as the row says. */
		require(v2::exit_refund(ExitKind::conditional, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::conditional, unit_pc, index,
					   target) == target);
		require(v2::exit_row(ExitKind::conditional).event == Event::continued);
		require(v2::exit_refund(ExitKind::end, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::end, unit_pc, index, target) ==
			target);
		require(v2::exit_row(ExitKind::system_call).event ==
			Event::system_call);
		require(v2::exit_refund(ExitKind::system_call, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::system_call, unit_pc, index, 0) ==
			pc + 4);
		require(v2::exit_row(ExitKind::breakpoint).event == Event::breakpoint);
		require(v2::exit_refund(ExitKind::breakpoint, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::breakpoint, unit_pc, index, 0) ==
			pc);
		require(v2::exit_row(ExitKind::illegal).event ==
			Event::illegal_instruction);
		require(v2::exit_refund(ExitKind::illegal, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::illegal, unit_pc, index, 0) == pc);
		require(v2::exit_row(ExitKind::semantic).event == Event::continued);
		require(v2::exit_row(ExitKind::code_changed).event ==
			Event::continued);
		require(v2::exit_row(ExitKind::deferred_exclusive).event ==
			Event::continued);
		require(v2::exit_refund(ExitKind::semantic, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::semantic, unit_pc, index, 0) ==
			pc + 4);
		require(v2::exit_refund(ExitKind::code_changed, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::code_changed, unit_pc, index, 0) ==
			pc + 4);
		/* A data or alignment fault, and a deferred exclusive: the word does
		 * not retire, so its refund is one more. */
		require(v2::exit_row(ExitKind::fault).event == Event::memory_fault);
		require(v2::exit_refund(ExitKind::fault, length, index) ==
			length - index);
		require(v2::exit_resume_pc(ExitKind::fault, unit_pc, index, 0) == pc);
		require(v2::exit_refund(ExitKind::deferred_exclusive, length, index) ==
			length - index);
		require(v2::exit_resume_pc(ExitKind::deferred_exclusive, unit_pc,
					   index, 0) == pc);
	}
	/* The charge that fails: the unit's start, nothing run, all refunded. */
	require(v2::exit_refund(ExitKind::budget, length, 0) == length);
	require(v2::exit_resume_pc(ExitKind::budget, unit_pc, 0, 0) == unit_pc);
}

/* Every register, the stack pointer and the flags go in and come out of the
 * frame, and the guest's x18, x23-x29 are not the host's. */
void the_guest_state_goes_through_the_frame_unchanged()
{
	Fixture fixture;
	UnitBuilder unit{unit_pc, 1};
	unit.emit(nop);
	unit.exit(ExitKind::end, 0, 0x4f00'1000);
	const auto *code = fixture.install(unit);
	auto cpu = distinct_state();
	cpu.nzcv = 0xa000'0000U;
	const auto before = cpu;
	const auto outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued && outcome.retired == 1);
	require(cpu.pc == 0x4f00'1000);
	require(cpu.registers == before.registers);
	require(cpu.sp == before.sp);
	require(cpu.nzcv == before.nzcv);
}

/* The unit's own words see the guest's registers where the register map puts
 * them, write them back, and leave the flags their words set. */
void a_unit_reads_and_writes_the_registers_of_the_map()
{
	Fixture fixture;
	/* x1 = x2 + 5; guest x25 += 1 (the frame); SP += 16; cmp x1, x1. */
	UnitBuilder unit{unit_pc, 4};
	unit.emit(0x9100'1441U); // add x1, x2, #5
	unit.load_guest(v2::scratch0, 25);
	unit.emit(0x9100'0400U | (v2::scratch0 << 5U) | v2::scratch0);
	unit.store_guest(v2::scratch0, 25);
	unit.emit(0x9100'42f7U); // add x23, x23, #16: the guest's SP
	unit.emit(0xeb01'003fU); // cmp x1, x1
	unit.exit(ExitKind::end, 3, unit_pc + 16);
	const auto *code = fixture.install(unit);
	auto cpu = distinct_state();
	cpu.nzcv = 0;
	const auto before = cpu;
	const auto outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued && outcome.retired == 4);
	require(cpu.registers[1] == before.registers[2] + 5);
	require(cpu.registers[25] == before.registers[25] + 1);
	require(cpu.sp == before.sp + 16);
	require(cpu.nzcv == 0x6000'0000U); /* Z and C */
	for (unsigned index = 0; index < 31; ++index)
		if (index != 1 && index != 25)
			require(cpu.registers[index] == before.registers[index]);

	/* The flags the guest enters with are the host's while the unit runs. */
	UnitBuilder select{unit_pc, 1};
	select.emit(0x9a82'0020U); // csel x0, x1, x2, eq
	select.exit(ExitKind::end, 0, unit_pc + 4);
	const auto *selecting = fixture.install(select);
	for (const auto z : {0U, 1U}) {
		auto state = distinct_state();
		state.nzcv = z << 30U;
		const auto start = state;
		require(fixture.run(selecting, state).retired == 1);
		require(state.registers[0] ==
			(z != 0 ? start.registers[1] : start.registers[2]));
		require(state.nzcv == start.nzcv);
	}
}

/* Where an exit resumes the guest, as the design's table states it. */
enum class Resumes : std::uint8_t { target, the_word, the_next_word };

/* Each kind of exit of the table, at the middle and the ends of a unit of
 * five: its event, its resume PC and the instructions it retires, as the
 * design states them here (the table's own rows are not asked). */
void each_exit_reports_what_its_row_says()
{
	struct Row final {
		ExitKind kind;
		Event event;
		Resumes resumes;
		bool retires_its_word;
	};
	const std::array rows{
		Row{ExitKind::conditional, Event::continued, Resumes::target, true},
		Row{ExitKind::end, Event::continued, Resumes::target, true},
		Row{ExitKind::system_call, Event::system_call,
		    Resumes::the_next_word, true},
		Row{ExitKind::breakpoint, Event::breakpoint, Resumes::the_word, true},
		Row{ExitKind::illegal, Event::illegal_instruction,
		    Resumes::the_word, true},
		Row{ExitKind::fault, Event::memory_fault, Resumes::the_word, false},
		/* A semantic operation that completed, and an ISB that found the
		 * code changed: the next word, the dispatcher decides. */
		Row{ExitKind::semantic, Event::continued, Resumes::the_next_word,
		    true},
		Row{ExitKind::code_changed, Event::continued,
		    Resumes::the_next_word, true},
		/* An exclusive left to the dispatcher: the word itself, not run. */
		Row{ExitKind::deferred_exclusive, Event::continued,
		    Resumes::the_word, false},
	};
	Fixture fixture;
	constexpr std::uint32_t length = 5;
	constexpr std::uint64_t target = 0x4f10'0000;
	for (const auto &row : rows) {
		for (std::uint32_t index = 0; index < length; ++index) {
			UnitBuilder unit{unit_pc, length};
			for (std::uint32_t before = 0; before < index; ++before)
				unit.emit(add_x0_one);
			unit.exit(row.kind, index, target);
			const auto *code = fixture.install(unit);
			CpuState cpu{};
			const auto outcome = fixture.run(code, cpu);
			const std::uint64_t word = unit_pc + 4U * index;
			require(outcome.event == row.event);
			require(cpu.pc ==
				(row.resumes == Resumes::target ? target
				 : row.resumes == Resumes::the_word ? word
								    : word + 4));
			require(outcome.retired ==
				index + (row.retires_its_word ? 1U : 0U));
			require(cpu.registers[0] == index);
		}
	}
}

/* A unit whose charge fails (the budget it was entered with is less than its
 * length) leaves at its start having run nothing and retired nothing. */
void a_failed_charge_leaves_at_the_start_with_nothing_run()
{
	Fixture fixture;
	UnitBuilder unit{unit_pc, 5};
	for (unsigned index = 0; index < 4; ++index)
		unit.emit(add_x0_one);
	unit.exit(ExitKind::end, 4, 0x4f20'0000);
	const auto *code = fixture.install(unit);
	for (const std::int64_t budget : {0, 1, 4}) {
		CpuState cpu{};
		const auto outcome = fixture.run(code, cpu, budget);
		require(outcome.event == Event::continued && outcome.retired == 0);
		require(cpu.pc == unit_pc && cpu.registers[0] == 0);
	}
	CpuState cpu{};
	const auto outcome = fixture.run(code, cpu, 5);
	require(outcome.retired == 5 && cpu.registers[0] == 4 &&
		cpu.pc == 0x4f20'0000);
}

/* A unit of 64 instructions entered with the dispatch's budget runs whole:
 * its charge cannot fail, so every dispatch makes progress. */
void a_full_unit_at_dispatch_start_runs_whole()
{
	static_assert(v2::dispatch_budget >= 64);
	Fixture fixture;
	UnitBuilder unit{unit_pc, 64};
	for (unsigned index = 0; index < 63; ++index)
		unit.emit(add_x0_one);
	unit.exit(ExitKind::end, 63, unit_pc + 64 * 4);
	const auto *code = fixture.install(unit);
	CpuState cpu{};
	const auto outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued && outcome.retired == 64);
	require(cpu.registers[0] == 63 && cpu.pc == unit_pc + 256);
}

/* The AOT step: a unit entered past its two-word charge, with a budget that
 * no charge empties, retires exactly the instructions it runs. */
void a_step_enters_past_the_charge_and_retires_its_instructions()
{
	Fixture fixture;
	for (const std::uint32_t length : {1U, 2U, 5U, 64U}) {
		UnitBuilder unit{unit_pc, length};
		for (std::uint32_t index = 0; index + 1 < length; ++index)
			unit.emit(add_x0_one);
		unit.emit(length == 1 ? nop : add_x0_one);
		unit.exit(ExitKind::end, length - 1, 0x4f30'0000);
		const auto *code = fixture.install(unit);
		CpuState cpu{};
		const auto outcome =
			unpack(v2::enter(cpu, *fixture.tlb, code, length, true));
		require(outcome.event == Event::continued);
		require(outcome.retired == length);
		require(cpu.registers[0] == (length == 1 ? 0U : length));
		require(cpu.pc == 0x4f30'0000);
		/* The same unit entered as a dispatch retires the same. */
		cpu = {};
		const auto dispatched =
			unpack(v2::enter(cpu, *fixture.tlb, code, length, false));
		require(dispatched.retired == length && cpu.pc == 0x4f30'0000);
	}
	/* A step runs a unit that a dispatch's small budget would refuse: the
	 * charge it skipped counts as paid, and nothing it leaves by is chained. */
	UnitBuilder unit{unit_pc, 3};
	unit.emit(add_x0_one);
	unit.emit(add_x0_one);
	unit.emit(add_x0_one);
	unit.exit(ExitKind::end, 2, 0x4f30'0000);
	const auto *code = fixture.install(unit);
	CpuState cpu{};
	require(fixture.run(code, cpu, 2).retired == 0);
	cpu = {};
	require(unpack(v2::enter(cpu, *fixture.tlb, code, 3, true)).retired == 3 &&
		cpu.registers[0] == 3);
	/* A step ending in a conditional exit counts the instructions it ran
	 * and not the ones after the branch: add; cbz x0 is taken at index 1
	 * of a unit of five whose charge was skipped. */
	UnitBuilder branchy{unit_pc, 5};
	branchy.emit(add_x0_one);
	branchy.exit(ExitKind::conditional, 1, 0x4f40'0000);
	const auto *branched = fixture.install(branchy);
	cpu = {};
	const auto partial =
		unpack(v2::enter(cpu, *fixture.tlb, branched, 5, true));
	require(partial.retired == 2 && cpu.pc == 0x4f40'0000);
}

/* One call from translated code into the host, the way a later step's slow
 * paths will make it: the frame record at x29 chains the host's frames. */
struct Walk final {
	std::array<void *, 8> frames{};
	int count{};
};

Walk captured_walk;

extern "C" [[gnu::noinline]] void uml_v2_test_probe()
{
	captured_walk.count = ::backtrace(captured_walk.frames.data(),
					  static_cast<int>(captured_walk.frames.size()));
}

[[nodiscard]] bool inside(const void *address, const void *begin,
			  std::size_t bytes)
{
	const auto value = reinterpret_cast<std::uintptr_t>(address);
	const auto start = reinterpret_cast<std::uintptr_t>(begin);
	return value >= start && value < start + bytes;
}

void a_host_unwinder_walks_through_a_unit_by_its_frame_record()
{
	Fixture fixture;
	UnitBuilder unit{unit_pc, 3};
	unit.emit(nop);
	unit.load_constant(v2::scratch0,
			   reinterpret_cast<std::uintptr_t>(&uml_v2_test_probe));
	unit.emit(0xd63f'0000U | (v2::scratch0 << 5U)); // blr x26
	unit.exit(ExitKind::end, 2, 0x4f40'0000);
	const auto *code = fixture.install(unit);
	CpuState cpu{};
	captured_walk = {};
	require(fixture.run(code, cpu).event == Event::continued);
	/* [0] is the probe's own return, [1] the unit's call, [2] the caller of
	 * the trampoline, then its callers up to main. */
	require(captured_walk.count >= 5);
	require(inside(captured_walk.frames[1], code, 4096));
	Dl_info caller{};
	require(::dladdr(captured_walk.frames[2], &caller) != 0 &&
		caller.dli_saddr == reinterpret_cast<void *>(&uml_v2_test_enter));
	Dl_info main_info{};
	require(::dladdr(captured_walk.frames[captured_walk.count - 1],
			 &main_info) != 0);
}

/* A host signal that arrives while a unit runs sees the same frame: the
 * interrupted x29 chains to the caller of the trampoline. */
struct SignalWalk final {
	std::atomic<bool> seen{false};
	std::uintptr_t pc{};
	std::uintptr_t return_address{};
	std::uintptr_t second_return_address{};
};

SignalWalk signal_walk;
std::atomic<int> spin_flag{0};
/* The unit's code, [begin, end): a signal samples the frame only at a PC in
 * it. One that arrives before the unit started, or after it left, finds the
 * test's own frames and is left for the sender to send again. */
std::atomic<std::uintptr_t> unit_begin{0};
std::atomic<std::uintptr_t> unit_end{0};

void on_signal(int, siginfo_t *, void *context)
{
	auto *state = &static_cast<ucontext_t *>(context)->uc_mcontext->__ss;
	const std::uintptr_t pc = __darwin_arm_thread_state64_get_pc(*state);
	if (pc < unit_begin.load() || pc >= unit_end.load())
		return;
	signal_walk.pc = pc;
	const auto *frame =
		reinterpret_cast<const std::uintptr_t *>(
			__darwin_arm_thread_state64_get_fp(*state));
	signal_walk.return_address = frame[1];
	const auto *outer = reinterpret_cast<const std::uintptr_t *>(frame[0]);
	signal_walk.second_return_address = outer[1];
	signal_walk.seen.store(true);
	spin_flag.store(1);
}

void a_signal_inside_a_unit_sees_the_frame_record()
{
	Fixture fixture;
	/* load the flag's address, then spin until a handler sets it. */
	UnitBuilder unit{unit_pc, 3};
	unit.load_constant(v2::scratch0,
			   reinterpret_cast<std::uintptr_t>(&spin_flag));
	unit.emit(0xb940'0340U | v2::scratch1);  // ldr w27, [x26]
	unit.emit(0x34ff'ffe0U | v2::scratch1);  // cbz w27, back to the ldr
	unit.emit(nop);
	unit.exit(ExitKind::end, 2, 0x4f50'0000);
	const auto *code = fixture.install(unit);
	unit_begin.store(reinterpret_cast<std::uintptr_t>(code));
	unit_end.store(reinterpret_cast<std::uintptr_t>(code) +
		       unit.words().size() * sizeof(std::uint32_t));

	struct sigaction action{};
	action.sa_sigaction = on_signal;
	action.sa_flags = SA_SIGINFO;
	sigemptyset(&action.sa_mask);
	struct sigaction previous{};
	require(::sigaction(SIGUSR1, &action, &previous) == 0);
	spin_flag.store(0);
	signal_walk.seen.store(false);
	signal_walk.pc = signal_walk.return_address = signal_walk.second_return_address = 0;
	const auto target = ::pthread_self();
	/* A delivery outside the unit is ignored: this one arrives, to this
	 * thread, before the unit runs. */
	require(::pthread_kill(target, SIGUSR1) == 0);
	require(!signal_walk.seen.load());
	std::thread sender{[target] {
		for (unsigned attempt = 0; attempt < 500 && !signal_walk.seen.load();
		     ++attempt) {
			::usleep(10'000);
			if (!signal_walk.seen.load())
				::pthread_kill(target, SIGUSR1);
		}
		spin_flag.store(1); /* never leaves the unit spinning */
	}};
	CpuState cpu{};
	const auto outcome = fixture.run(code, cpu);
	sender.join();
	require(::sigaction(SIGUSR1, &previous, nullptr) == 0);
	unit_begin.store(0);
	unit_end.store(0);
	require(signal_walk.seen.load());
	require(outcome.event == Event::continued);
	require(inside(reinterpret_cast<const void *>(signal_walk.pc), code, 4096));
	Dl_info caller{};
	require(::dladdr(reinterpret_cast<void *>(signal_walk.return_address),
			 &caller) != 0 &&
		caller.dli_saddr == reinterpret_cast<void *>(&uml_v2_test_enter));
	/* The record behind it is the test's own frame. */
	require(signal_walk.second_return_address != 0);
}

/* A unit of any slab leaves through its own slab's thunk copy: every branch
 * it makes out of itself lands in that copy, and runs. */
void a_unit_in_a_later_slab_exits_through_its_own_thunk()
{
	constexpr std::size_t slab = 16 * 1024;
	Fixture fixture{4 * slab, slab};
	const auto thunk_bytes = v2::thunk_words().size_bytes();
	std::set<const void *> thunks;
	for (unsigned made = 0; made < 2000; ++made) {
		UnitBuilder unit{unit_pc, 64};
		for (unsigned index = 0; index < 63; ++index)
			unit.emit(add_x0_one);
		unit.exit(ExitKind::system_call, 63);
		unit.finish();
		require(unit.ok());
		const auto place = fixture.arena.placement(unit.words().size_bytes());
		if (!place)
			break;
		const auto installed =
			v2::install(fixture.arena, unit.words(), unit.fixups());
		require(installed.status == v2::InstallStatus::installed &&
			installed.code == place.code);
		thunks.insert(place.thunk);
		unsigned external = 0;
		for (const auto &fixup : unit.fixups().fixups()) {
			if (!fixup.external || fixup.kind != v2::FixupKind::branch26)
				continue;
			++external;
			const auto word = unit.words()[fixup.word];
			const auto displacement =
				(static_cast<std::int64_t>(word & 0x03ff'ffffU) << 38 >> 38) *
				4;
			const auto landing =
				reinterpret_cast<std::uintptr_t>(installed.code) +
				4U * fixup.word + displacement;
			const auto start = reinterpret_cast<std::uintptr_t>(place.thunk);
			require(landing >= start && landing < start + thunk_bytes);
		}
		require(external != 0);
		CpuState cpu{};
		const auto outcome = fixture.run(installed.code, cpu);
		require(outcome.event == Event::system_call && outcome.retired == 64);
		require(cpu.pc == unit_pc + 64 * 4 && cpu.registers[0] == 63);
	}
	require(thunks.size() >= 3);
}

/* A unit whose own displacement does not reach is refused, and the arena is
 * as it was; so is any unit where the arena has no thunk copies. */
void a_unit_that_does_not_reach_is_refused_and_stores_nothing()
{
	Fixture fixture;
	const auto before = fixture.arena.placement(16);
	std::vector<std::uint32_t> words(9000, nop);
	v2::FixupTable fixups;
	words[0] = 0x3600'0000U; /* tbz x0, #0, far */
	require(fixups.add({.word = 0, .kind = v2::FixupKind::test14,
			    .external = false, .target = 8999}));
	const auto installed = v2::install(fixture.arena, words, fixups);
	require(installed.status == v2::InstallStatus::out_of_reach &&
		installed.code == nullptr);
	require(words[0] == 0x3600'0000U);
	require(fixture.arena.placement(16).code == before.code);

	ExecutableArena bare{64 * 1024};
	require(bare.valid());
	UnitBuilder unit{unit_pc, 1};
	unit.emit(nop);
	unit.exit(ExitKind::end, 0, 0);
	unit.finish();
	const auto refused =
		v2::install(bare, unit.words(), unit.fixups());
	require(refused.status == v2::InstallStatus::out_of_reach);
}

} // namespace

int main()
{
	require(jit_available() == 1);
	the_exit_table_gives_each_exit_its_resume_and_refund();
	the_guest_state_goes_through_the_frame_unchanged();
	a_unit_reads_and_writes_the_registers_of_the_map();
	each_exit_reports_what_its_row_says();
	a_failed_charge_leaves_at_the_start_with_nothing_run();
	a_full_unit_at_dispatch_start_runs_whole();
	a_step_enters_past_the_charge_and_retires_its_instructions();
	a_host_unwinder_walks_through_a_unit_by_its_frame_record();
	a_signal_inside_a_unit_sees_the_frame_record();
	a_unit_in_a_later_slab_exits_through_its_own_thunk();
	a_unit_that_does_not_reach_is_refused_and_stores_nothing();
	return 0;
}
