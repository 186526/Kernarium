// SPDX-License-Identifier: GPL-2.0-or-later
// Runs the Darwin port's real user-mode return loop (os-Darwin/skas/process.c,
// userspace()) as one task on one carrier thread and checks which address-space
// generation the host would find active where it depends on it: when the guest
// is entered and when a fault is retried.
//
// The host keeps the active generation per carrier thread. Every kernel call
// the loop makes that can sleep or migrate the task (the address-space sync,
// the IPI and timer polls, Linux resolving a fault, a system call) is here a
// stand-in that lets another process's task run on the thread, which leaves
// that process's generation active, as its own entry into the loop does.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

extern "C" {
#include <os.h>
#include "bridge.h"
#include "internal.h"

void userspace(struct uml_pt_regs *registers);
}

namespace {

constexpr unsigned long kTask = 7;
constexpr unsigned long kOther = 9;
constexpr unsigned long kFault = 0x400000;

// What the host holds as this thread's active generation.
unsigned long active = kOther;

struct Counters {
	int entries = 0;
	int entered_foreign = 0;
	int retries = 0;
	int retried_foreign = 0;
	int activations = 0;
	int other_tasks_ran = 0;
	int migrations = 0;
	int unscripted = 0;
};
Counters counters;

// One entry of the guest and what the kernel finds when it returns.
struct Step {
	int event;
	bool write;
	bool access_granted;
};
std::vector<Step> script;
std::size_t next_step = 0;
Step current{};
bool migrate_next_poll = false;
int cpu = 0;
mm_id task_mm{kTask};
struct Finished {};

void another_task_ran()
{
	active = kOther;
	counters.other_tasks_ran++;
}

alignas(16) unsigned char register_storage[16384];

} // namespace

extern "C" {

unsigned long host_fp_size = 512;
unsigned long uml_physmem = 0x100000000UL;
unsigned long uml_darwin_native_end = 0x200000000UL;

int uml_curr_cpu(void) { return cpu; }
void panic(const char *fmt, ...)
{
	std::fprintf(stderr, "panic: %s\n", fmt);
	std::abort();
}
void os_warn(const char *fmt, ...) { std::fprintf(stderr, "warn: %s\n", fmt); }
void fatal_sigsegv(void)
{
	std::fprintf(stderr, "fatal_sigsegv\n");
	std::abort();
}
int um_get_signals(void) { return 1; }
int um_set_signals(int enable) { return enable; }
int um_set_signals_trace(int enable) { return enable; }
void um_trace_signals_on(void) {}
void um_trace_signals_off(void) {}
// Running the pending interrupt handlers can reschedule the task.
void unblock_signals(void) { another_task_ran(); }
void unblock_signals_trace(void) { another_task_ran(); }
void block_signals_trace(void) {}
int change_sig(int, int) { return 0; }
void interrupt_end(void) { another_task_ran(); }
int singlestepping(void) { return 0; }
void handle_syscall(struct uml_pt_regs *) { another_task_ran(); }
unsigned long segv(struct faultinfo, unsigned long, int, struct uml_pt_regs *, void *)
{
	another_task_ran();
	return 0;
}
void relay_signal(int, struct siginfo *, struct uml_pt_regs *, void *) { another_task_ran(); }
void darwin_timer_enable_cooperative(void) {}
void darwin_timer_poll(struct uml_pt_regs *) { another_task_ran(); }
struct mm_id *current_mm_id(void) { return &task_mm; }
void current_mm_sync(void) { another_task_ran(); }
void current_mm_force_sync(unsigned long) { another_task_ran(); }
int current_mm_access_granted(unsigned long, int) { return current.access_granted; }
int current_mm_prefault_host_slot(unsigned long, int)
{
	another_task_ran();
	return 0;
}
unsigned long current_tls(void) { return 0; }
void current_set_tls(unsigned long) {}

// The IPI poll can hand the task to another carrier thread, which has another
// process's generation active too.
unsigned int darwin_ipi_guest_snapshot(const unsigned int **sequence)
{
	static const unsigned int sequence_word = 0;
	*sequence = &sequence_word;
	return 0;
}
void darwin_ipi_poll(void)
{
	another_task_ran();
	if (migrate_next_poll) {
		migrate_next_poll = false;
		cpu ^= 1;
		counters.migrations++;
	}
}
void darwin_ipi_guest_begin(void) {}
void darwin_ipi_guest_end(void) {}
int darwin_uml_static_guest_interrupt_sequence(const unsigned int *, unsigned int) { return 0; }
int darwin_uml_stop_requested(void) { return 0; }
void darwin_wake_cpu_threads_for_shutdown(void) {}
int darwin_start_primary_cpu_carrier(void *, jmp_buf *) { return 0; }
void darwin_exit_cpu_carrier(void) { std::abort(); }

// The two host calls that read the active generation without being told one.
int darwin_uml_vm_activate(unsigned long generation)
{
	active = generation;
	counters.activations++;
	return 0;
}
int darwin_uml_vm_retry_fault(unsigned long, int, int)
{
	counters.retries++;
	if (active != kTask)
		counters.retried_foreign++;
	return 1;
}

int darwin_uml_enter_guest(void *registers, void *, unsigned long, unsigned long generation, unsigned long *)
{
	counters.entries++;
	if (active != generation)
		counters.entered_foreign++;
	if (next_step == script.size())
		throw Finished{};
	current = script[next_step++];
	if (current.event == DARWIN_UML_EVENT_FAULT) {
		auto *fault = reinterpret_cast<darwin_uml_faultinfo *>(
			static_cast<unsigned char *>(registers) + DARWIN_UML_ABI_GUEST_REGISTERS_FAULT_OFFSET);
		fault->address = kFault;
		fault->error_code = current.write ? DARWIN_UML_FAULT_WRITE : 0;
		fault->trap_number = DARWIN_UML_FAULT_PAGE;
	}
	// The guest ran on whatever this thread had active; the next call the kernel
	// makes is its own.
	return current.event;
}

} // extern "C"

namespace {

struct Scenario {
	const char *name;
	std::vector<Step> steps;
	int retries;
};

bool run(const Scenario &scenario)
{
	counters = {};
	script = scenario.steps;
	next_step = 0;
	active = kOther;
	cpu = 0;
	migrate_next_poll = true;
	std::memset(register_storage, 0, sizeof register_storage);
	try {
		userspace(reinterpret_cast<struct uml_pt_regs *>(register_storage));
	} catch (const Finished &) {
		// The script ran out: the loop was about to enter the guest again.
	}
	std::printf("%s: %d entries (%d with another process's generation active), %d retries (%d with "
		    "another's), %d activations, %d other tasks ran, %d migrations\n",
		    scenario.name, counters.entries, counters.entered_foreign, counters.retries,
		    counters.retried_foreign, counters.activations, counters.other_tasks_ran, counters.migrations);
	bool ok = true;
	// A scenario that never made the thread's generation foreign proves nothing.
	if (counters.other_tasks_ran == 0 || counters.migrations == 0) {
		std::printf("  FAIL: the scenario never ran another task or migrated\n");
		ok = false;
	}
	// One entry per step, and the one the script ends the loop at.
	if (counters.entries != static_cast<int>(scenario.steps.size()) + 1) {
		std::printf("  FAIL: %d guest entries, expected %zu\n", counters.entries, scenario.steps.size() + 1);
		ok = false;
	}
	if (counters.retries != scenario.retries) {
		std::printf("  FAIL: %d fault retries, expected %d\n", counters.retries, scenario.retries);
		ok = false;
	}
	if (counters.entered_foreign != 0) {
		std::printf("  FAIL: the guest was entered with another process's generation active\n");
		ok = false;
	}
	if (counters.retried_foreign != 0) {
		std::printf("  FAIL: a fault was retried with another process's generation active\n");
		ok = false;
	}
	return ok;
}

} // namespace

int main()
{
	const Step syscall{DARWIN_UML_EVENT_SYSCALL, false, false};
	const Step interrupt{DARWIN_UML_EVENT_INTERRUPT, false, false};
	// A PTE that grants the access is replayed and the access retried with no
	// Linux fault; one that does not is resolved by Linux, and a store it
	// resolved is retried so it does not fault again to mark its shadow dirty.
	const Step replay_read{DARWIN_UML_EVENT_FAULT, false, true};
	const Step replay_write{DARWIN_UML_EVENT_FAULT, true, true};
	const Step linux_read{DARWIN_UML_EVENT_FAULT, false, false};
	const Step linux_write{DARWIN_UML_EVENT_FAULT, true, false};

	bool ok = true;
	ok &= run({"entry after a system call", {syscall, interrupt, syscall}, 0});
	ok &= run({"fault replayed from the page table", {replay_read, replay_write}, 2});
	ok &= run({"fault resolved by Linux", {linux_read, linux_write}, 1});
	ok &= run({"every kind in a row",
		   {syscall, replay_write, linux_write, interrupt, linux_read, replay_read, syscall},
		   3});
	if (!ok)
		return 1;
	std::printf("PASS\n");
	return 0;
}
