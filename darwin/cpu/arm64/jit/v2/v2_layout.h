/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * The host frame of the v2 A64 backend (v2_trampolines.S builds it, the exit
 * thunks read it, and v2_abi.hpp checks it against the C++ declarations).
 * The frame is entered with a Darwin frame record at its base, so that a host
 * unwinder walks through translated code by x29.
 *
 *   +0    x29, x30 (the frame record)
 *   +16   CpuState *
 *   +24   B0, the budget the dispatch was entered with
 *   +32   the guest registers that no host register holds, in the order
 *         x18, x23, x24, x25, x26, x27, x28, x29
 *   +96   the host's x19-x28
 */
#define UML_V2_FRAME_BYTES 176
#define UML_V2_SLOT_CPU 16
#define UML_V2_SLOT_B0 24
#define UML_V2_SLOT_GUEST 32
#define UML_V2_SLOT_HOST 96
#define UML_V2_GUEST_SLOTS 8
