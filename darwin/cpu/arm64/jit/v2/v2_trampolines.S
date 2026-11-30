// SPDX-License-Identifier: GPL-2.0-or-later
#include "cpu/arm64/layout/assembly_offsets.h"
#include "cpu/arm64/jit/v2/v2_layout.h"

/*
 * The entry and the exits of the v2 A64 backend.
 *
 * Guest x0-x17, x19-x22 and x30 live in the host registers of the same
 * number, guest SP in x23, and the guest's NZCV in the host's. Guest x18 and
 * x23-x29 live in the frame (v2_layout.h): x18 is Darwin's, x29 stays the
 * host frame pointer, and x23 is the guest's SP. Host x24 holds the signed
 * budget that is left, x25 the TLB, and x26-x28 are the unit's scratch.
 *
 * uml_arm64_jit_v2_enter(CpuState *x0, Tlb *x1, const void *entry x2,
 *                        int64 budget x3, int64 b0 x4) -> x0
 * runs the unit at `entry` and returns the event in the low half and the
 * guest instructions retired, b0 less the budget at the exit, in the high.
 *
 * A unit leaves by a branch to one of the exit entries of its slab's thunk
 * copy with the guest PC to resume at in x26 and its refund added to the
 * budget. The thunk is one run of position-independent code with no literal
 * and no call, because the arena copies it to the start of every slab.
 */

	.text
	.p2align	4
	.private_extern _uml_arm64_jit_v2_enter
	.globl	_uml_arm64_jit_v2_enter
_uml_arm64_jit_v2_enter:
	sub	sp, sp, #UML_V2_FRAME_BYTES
	stp	x29, x30, [sp]
	mov	x29, sp
	stp	x19, x20, [sp, #UML_V2_SLOT_HOST + 0]
	stp	x21, x22, [sp, #UML_V2_SLOT_HOST + 16]
	stp	x23, x24, [sp, #UML_V2_SLOT_HOST + 32]
	stp	x25, x26, [sp, #UML_V2_SLOT_HOST + 48]
	stp	x27, x28, [sp, #UML_V2_SLOT_HOST + 64]
	stp	x0, x4, [sp, #UML_V2_SLOT_CPU]
	mov	x25, x1
	mov	x24, x3
	mov	x26, x2
	/* The guest registers that live in the frame. */
	ldr	x1, [x0, #(18 * 8)]
	str	x1, [sp, #UML_V2_SLOT_GUEST + 0]
	ldp	x1, x2, [x0, #(23 * 8)]
	stp	x1, x2, [sp, #UML_V2_SLOT_GUEST + 8]
	ldp	x1, x2, [x0, #(25 * 8)]
	stp	x1, x2, [sp, #UML_V2_SLOT_GUEST + 24]
	ldp	x1, x2, [x0, #(27 * 8)]
	stp	x1, x2, [sp, #UML_V2_SLOT_GUEST + 40]
	ldr	x1, [x0, #(29 * 8)]
	str	x1, [sp, #UML_V2_SLOT_GUEST + 56]
	ldr	w1, [x0, #UML_GADGET_CPU_NZCV]
	msr	nzcv, x1
	ldr	x23, [x0, #UML_GADGET_CPU_SP]
	ldr	x30, [x0, #(30 * 8)]
	ldp	x19, x20, [x0, #(19 * 8)]
	ldp	x21, x22, [x0, #(21 * 8)]
	ldp	x1, x2, [x0, #(1 * 8)]
	ldp	x3, x4, [x0, #(3 * 8)]
	ldp	x5, x6, [x0, #(5 * 8)]
	ldp	x7, x8, [x0, #(7 * 8)]
	ldp	x9, x10, [x0, #(9 * 8)]
	ldp	x11, x12, [x0, #(11 * 8)]
	ldp	x13, x14, [x0, #(13 * 8)]
	ldp	x15, x16, [x0, #(15 * 8)]
	ldr	x17, [x0, #(17 * 8)]
	ldr	x0, [x0]
	br	x26

/*
 * The thunk. Only the first symbol is global, so that the linker keeps the
 * run in one piece; the layout table after it gives the offsets of its
 * entries, which the assembler resolves.
 */
	.p2align	4
	.private_extern _uml_arm64_jit_v2_thunk
	.globl	_uml_arm64_jit_v2_thunk
_uml_arm64_jit_v2_thunk:
Lv2_exit_system_call:
	mov	w27, #UML_GADGET_EVENT_SYSCALL
	b	Lv2_exit
Lv2_exit_memory_fault:
	mov	w27, #UML_GADGET_EVENT_MEMORY_FAULT
	b	Lv2_exit
Lv2_exit_illegal:
	mov	w27, #UML_GADGET_EVENT_ILLEGAL
	b	Lv2_exit
Lv2_exit_breakpoint:
	mov	w27, #UML_GADGET_EVENT_BREAKPOINT
	b	Lv2_exit
Lv2_exit_continued:
	mov	w27, #0
Lv2_exit:
	ldr	x28, [sp, #UML_V2_SLOT_CPU]
	str	x26, [x28, #UML_GADGET_CPU_PC]
	mrs	x26, nzcv
	str	w26, [x28, #UML_GADGET_CPU_NZCV]
	stp	x0, x1, [x28, #(0 * 8)]
	stp	x2, x3, [x28, #(2 * 8)]
	stp	x4, x5, [x28, #(4 * 8)]
	stp	x6, x7, [x28, #(6 * 8)]
	stp	x8, x9, [x28, #(8 * 8)]
	stp	x10, x11, [x28, #(10 * 8)]
	stp	x12, x13, [x28, #(12 * 8)]
	stp	x14, x15, [x28, #(14 * 8)]
	stp	x16, x17, [x28, #(16 * 8)]
	stp	x19, x20, [x28, #(19 * 8)]
	stp	x21, x22, [x28, #(21 * 8)]
	str	x30, [x28, #(30 * 8)]
	str	x23, [x28, #UML_GADGET_CPU_SP]
	/* Guest x18, x23-x29 from the frame. */
	ldp	x0, x1, [sp, #UML_V2_SLOT_GUEST + 0]
	str	x0, [x28, #(18 * 8)]
	str	x1, [x28, #(23 * 8)]
	ldp	x2, x3, [sp, #UML_V2_SLOT_GUEST + 16]
	stp	x2, x3, [x28, #(24 * 8)]
	ldp	x4, x5, [sp, #UML_V2_SLOT_GUEST + 32]
	stp	x4, x5, [x28, #(26 * 8)]
	ldp	x6, x7, [sp, #UML_V2_SLOT_GUEST + 48]
	stp	x6, x7, [x28, #(28 * 8)]
	/* retired = b0 - budget, with the event under it. */
	ldr	x0, [sp, #UML_V2_SLOT_B0]
	sub	x0, x0, x24
	lsl	x0, x0, #32
	orr	x0, x0, x27
	ldp	x19, x20, [sp, #UML_V2_SLOT_HOST + 0]
	ldp	x21, x22, [sp, #UML_V2_SLOT_HOST + 16]
	ldp	x23, x24, [sp, #UML_V2_SLOT_HOST + 32]
	ldp	x25, x26, [sp, #UML_V2_SLOT_HOST + 48]
	ldp	x27, x28, [sp, #UML_V2_SLOT_HOST + 64]
	ldp	x29, x30, [sp]
	add	sp, sp, #UML_V2_FRAME_BYTES
	ret
Lv2_thunk_end:

	.p2align	2
	.private_extern _uml_arm64_jit_v2_thunk_layout
	.globl	_uml_arm64_jit_v2_thunk_layout
_uml_arm64_jit_v2_thunk_layout:
	.long	Lv2_thunk_end - _uml_arm64_jit_v2_thunk
	.long	Lv2_exit_continued - _uml_arm64_jit_v2_thunk
	.long	Lv2_exit_system_call - _uml_arm64_jit_v2_thunk
	.long	Lv2_exit_memory_fault - _uml_arm64_jit_v2_thunk
	.long	Lv2_exit_illegal - _uml_arm64_jit_v2_thunk
	.long	Lv2_exit_breakpoint - _uml_arm64_jit_v2_thunk
