// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * The v2 backend's floating-point and Advanced SIMD words: the same guest
 * programs run by an executor with the v2 backend and by one with the legacy
 * backend, which must leave the same registers, vectors, FPCR, FPSR, event
 * and retired count, cold and again from the cache. Each row also states
 * that v2 lowered and ran the words, so that a program the legacy backend ran
 * for both would not pass.
 */
#include "arm64_jit_v2_rows.hpp"

#include "cpu/arm64/detail/floating_complex.hpp"
#include "cpu/arm64/jit/jit_test_api.hpp"
#include "platform/apple/host_features.hpp"
#include "cpu/arm64/jit/v2/v2_compiler.hpp"
#include "cpu/arm64/jit/v2/v2_fp.hpp"

#include <cstring>

using namespace uml::emulator::tests;

namespace {

using namespace v2_rows;
namespace v2 = uml::cpu::arm64::jit::v2;
namespace jit_test = uml::cpu::arm64::jit::testing;

/* A guest program's vector file, from a fixed generator, with the values
 * that the corner cases need in the first registers. */
void fill_vectors(arm64::CpuState &cpu)
{
	std::uint64_t seed = 0x9e37'79b9'7f4a'7c15ULL;
	for (auto &lane : cpu.vectors) {
		for (auto &byte : lane.bytes) {
			seed ^= seed << 13;
			seed ^= seed >> 7;
			seed ^= seed << 17;
			byte = static_cast<std::byte>(seed >> 24);
		}
	}
	const auto put = [&](unsigned index, unsigned half, std::uint64_t value) {
		std::memcpy(cpu.vectors[index].bytes.data() + 8U * half, &value,
			    sizeof(value));
	};
	/* The smallest double denormal, 1.0, a signalling NaN, infinity. */
	put(1, 0, 1);
	put(2, 0, 0x3ff0'0000'0000'0000ULL);
	put(5, 0, 0x7ff0'0000'0000'0001ULL);
	put(7, 0, 0x7ff0'0000'0000'0000ULL);
	/* 3.75 for the conversions to integer. */
	put(3, 0, 0x400e'0000'0000'0000ULL);
}

[[nodiscard]] arm64::CpuState fp_state(std::uint32_t fpcr, std::uint32_t fpsr = 0)
{
	auto cpu = initial_state();
	fill_vectors(cpu);
	cpu.fpcr = fpcr;
	cpu.fpsr = fpsr;
	return cpu;
}

/* The program of every class v2 lowers: scalar and vector floating point,
 * conversions, compares, the integer SIMD arithmetic, shifts, permutes and
 * moves, and the cryptographic words, with registers of the whole file. */
const std::vector<std::uint32_t> &every_class()
{
	static const std::vector<std::uint32_t> words = [] {
		std::vector<std::uint32_t> list{
			0x1e62'2820,  // fadd d0, d1, d2
			0x1e25'3883,  // fsub s3, s4, s5
			0x1e68'08e6,  // fmul d6, d7, d8
			0x1e6b'1949,  // fdiv d9, d10, d11
			0x1f4e'3dac,  // fmadd d12, d13, d14, d15
			0x1f32'ce30,  // fnmsub s16, s17, s18, s19
			0x1e61'c2b4,  // fsqrt d20, d21
			0x1e60'c2f6,  // fabs d22, d23
			0x1e21'4338,  // fneg s24, s25
			0x1e7c'4b7a,  // fmax d26, d27, d28
			0x1e3f'7bdd,  // fminnm s29, s30, s31
			0x1e64'4020,  // frintn d0, d1
			0x1e27'4062,  // frintx s2, s3
			0x1e62'40a4,  // fcvt s4, d5
			0x1e22'c0e6,  // fcvt d6, s7
			0x1e23'c128,  // fcvt h8, s9
			0x1e6e'100a,  // fmov d10, #1.0
			0x1e20'418b,  // fmov s11, s12
			0x1e61'2000,  // fcmp d0, d1
			0x1e23'2050,  // fcmpe s2, s3
			0x1e65'0484,  // fccmp d4, d5, #4, eq
			0x1e68'bce6,  // fcsel d6, d7, d8, lt
			0x1e38'0020,  // fcvtzs w0, s1
			0x9e79'0041,  // fcvtzu x1, d2
			0x9e60'0062,  // fcvtns x2, d3
			0x1e22'0064,  // scvtf s4, w3
			0x9e63'0085,  // ucvtf d5, x4
			0x5ee1'b8e6,  // fcvtzs d6, d7
			0x9e66'0105,  // fmov x5, d8
			0x9e67'00c9,  // fmov d9, x6
			0x1e26'0147,  // fmov w7, s10
			0x1e27'010b,  // fmov s11, w8
			0x9e58'e189,  // fcvtzs x9, d12, #8
			0x9e42'c14d,  // scvtf d13, x10, #16
			0x4e22'd420,  // fadd v0.4s, v1.4s, v2.4s
			0x6e65'dc83,  // fmul v3.2d, v4.2d, v5.2d
			0x4e28'cce6,  // fmla v6.4s, v7.4s, v8.4s
			0x4f8b'1949,  // fmla v9.4s, v10.4s, v11.s[2]
			0x6e2e'd5ac,  // faddp v12.4s, v13.4s, v14.4s
			0x7e70'da0f,  // faddp d15, v16.2d
			0x6e30'fa51,  // fmaxv s17, v18.4s
			0x4e35'e693,  // fcmeq v19.4s, v20.4s, v21.4s
			0x4ee0'caf6,  // fcmgt v22.2d, v23.2d, #0.0
			0x4ea1'db38,  // frecpe v24.4s, v25.4s
			0x6ea1'db7a,  // frsqrte v26.4s, v27.4s
			0x4ea1'bb7a,  // fcvtzs v26.4s, v27.4s
			0x4e61'dbbc,  // scvtf v28.2d, v29.2d
			0x0e61'6bfe,  // fcvtn v30.2s, v31.2d
			0x0e61'7820,  // fcvtl v0.2d, v1.2s
			0x4e21'8862,  // frintn v2.4s, v3.4s
			0x4ee0'f8a4,  // fabs v4.2d, v5.2d
			0x4e22'8420,  // add v0.16b, v1.16b, v2.16b
			0x6e65'8483,  // sub v3.8h, v4.8h, v5.8h
			0x4ea6'9ca4,  // mul v4.4s, v5.4s, v6.4s
			0x4e29'1d07,  // and v7.16b, v8.16b, v9.16b
			0x4eac'1d6a,  // orr v10.16b, v11.16b, v12.16b
			0x6e2f'1dcd,  // eor v13.16b, v14.16b, v15.16b
			0x4e72'1e30,  // bic v16.16b, v17.16b, v18.16b
			0x6e75'1e93,  // bsl v19.16b, v20.16b, v21.16b
			0x6eb8'8ef6,  // cmeq v22.4s, v23.4s, v24.4s
			0x4e60'8b59,  // cmgt v25.8h, v26.8h, #0
			0x6e3d'379b,  // cmhi v27.16b, v28.16b, v29.16b
			0x4f23'57fe,  // shl v30.4s, v31.4s, #3
			0x6f79'0420,  // ushr v0.2d, v1.2d, #7
			0x4f3b'0462,  // sshr v2.4s, v3.4s, #5
			0x6f29'54a4,  // sli v4.4s, v5.4s, #9
			0x6f1e'14e6,  // usra v6.8h, v7.8h, #2
			0x0f0c'8528,  // shrn v8.8b, v9.8h, #4
			0x4eac'0d6a,  // sqadd v10.4s, v11.4s, v12.4s
			0x7e2f'0dcd,  // uqadd b13, b14, b15
			0x6eb2'b630,  // sqrdmulh v16.4s, v17.4s, v18.4s
			0x4e31'ba93,  // addv b19, v20.16b
			0x6e30'3ad5,  // uaddlv h21, v22.16b
			0x4ea0'bb17,  // abs v23.4s, v24.4s
			0x6ee0'bb59,  // neg v25.2d, v26.2d
			0x4e20'5b9b,  // cnt v27.16b, v28.16b
			0x4ea0'0bdd,  // rev64 v29.4s, v30.4s
			0x0e21'281f,  // xtn v31.8b, v0.8h
			0x2f10'a441,  // uxtl v1.4s, v2.4h
			0x0ea5'0083,  // saddl v3.2d, v4.2s, v5.2s
			0x2ea8'c0e6,  // umull v6.2d, v7.2s, v8.2s
			0x4eab'9549,  // mla v9.4s, v10.4s, v11.4s
			0x4e8e'39ac,  // zip1 v12.4s, v13.4s, v14.4s
			0x4e51'5a0f,  // uzp2 v15.8h, v16.8h, v17.8h
			0x4e14'2a72,  // trn1 v18.16b, v19.16b, v20.16b
			0x6e17'2ad5,  // ext v21.16b, v22.16b, v23.16b, #5
			0x4e1b'2338,  // tbl v24.16b, {v25.16b, v26.16b}, v27.16b
			0x4e04'0c3c,  // dup v28.4s, w1
			0x4e0e'07dd,  // dup v29.8h, v30.h[3]
			0x4e0c'1c5f,  // ins v31.s[1], w2
			0x6e18'0420,  // ins v0.d[1], v1.d[0]
			0x0e07'3c43,  // umov w3, v2.b[3]
			0x4e0a'2c64,  // smov x4, v3.h[2]
			0x4f07'07e4,  // movi v4.4s, #0xff
			0x6f03'07e5,  // mvni v5.4s, #0x7f
			0x6f03'f606,  // fmov v6.2d, #1.0
			0x6e60'5907,  // rbit v7.16b, v8.16b
			0x4ea0'4949,  // cls v9.4s, v10.4s
			0x6ea0'498b,  // clz v11.4s, v12.4s
			0x0f20'a5cd,  // sxtl v13.2d, v14.2s
			0x0ef1'e20f,  // pmull v15.1q, v16.1d, v17.1d
			0x4e28'4a72,  // aese v18.16b, v19.16b
			0x5e16'42b4,  // sha256h q20, q21, v22.4s
			0x5e19'0317,  // sha1c q23, s24, v25.4s
		};
		list.push_back(svc);
		return list;
	}();
	return words;
}

/* The program on each backend twice, the second time from the executor's
 * cache. */
struct Twice final {
	Result legacy_cold;
	Result legacy_warm;
	Result v2_cold;
	Result v2_warm;
};

[[nodiscard]] Twice twice(const std::vector<std::uint32_t> &words,
			  const arm64::CpuState &initial)
{
	Twice both_runs;
	for (const auto backend : {JitBackend::legacy, JitBackend::v2}) {
		Machine machine{next_generation++, words};
		auto executor = make_executor(backend);
		auto cold_cpu = initial;
		auto cold = run(executor, machine, cold_cpu);
		auto warm_cpu = initial;
		auto warm = run(executor, machine, warm_cpu);
		(backend == JitBackend::legacy ? both_runs.legacy_cold
					       : both_runs.v2_cold) = std::move(cold);
		(backend == JitBackend::legacy ? both_runs.legacy_warm
					       : both_runs.v2_warm) = std::move(warm);
	}
	require_same(both_runs.legacy_cold, both_runs.v2_cold);
	require_same(both_runs.legacy_warm, both_runs.v2_warm);
	require_same(both_runs.v2_cold, both_runs.v2_warm);
	return both_runs;
}

/* Whether v2 ran the program's words from its cache: no unit compiled, none
 * refused, and the units that ran cold ran again. */
void require_v2_ran_warm(const Twice &runs, std::size_t instructions)
{
	require_v2_ran(runs.v2_cold, instructions);
	require(runs.v2_warm.v2_counts.units == 0);
	require(runs.v2_warm.v2_counts.refused == 0);
	require(runs.v2_warm.v2_counts.dispatches ==
		runs.v2_cold.v2_counts.dispatches);
	require(runs.v2_cold.v2_counts.dispatches != 0);
}

void every_class_matches_the_legacy_backend_under_each_fp_environment()
{
	const auto &words = every_class();
	constexpr std::uint32_t flush = 1U << 24;
	constexpr std::uint32_t default_nan = 1U << 25;
	const std::uint32_t environments[]{
		0,
		flush,
		1U << 22,                  /* round towards plus infinity */
		3U << 22,                  /* round towards zero */
		flush | default_nan,
		1U << 26,                  /* the alternative half precision */
	};
	for (const auto fpcr : environments) {
		const auto initial = fp_state(fpcr, 0x80U);
		const auto runs = twice(words, initial);
		const auto &result = runs.v2_cold;
		require(result.event == Event::system_call);
		require(result.executed == words.size());
		require_v2_ran_warm(runs, words.size() - 1);
		/* The program computed: the vector file changed, and the
		 * cumulative status kept the bits it had and gained others. */
		require(std::memcmp(result.cpu.vectors.data(), initial.vectors.data(),
				    sizeof(initial.vectors)) != 0);
		require((result.cpu.fpsr & 0x80U) != 0);
		require((result.cpu.fpsr & 0x10U) != 0);
		require(result.cpu.fpcr == fpcr);
	}
}

/* The words that name a general register, in every guest-map class: pinned
 * registers, the frame's x18 and x23-x29, and the zero register (never SP). */
void general_registers_of_the_words_follow_the_guest_map()
{
	const std::vector<std::uint32_t> words{
		0x9e66'0032,  // fmov x18, d1
		0x9e67'02e2,  // fmov d2, x23
		0x0e0c'3c3c,  // umov w28, v1.s[1]
		0x4e04'0fa0,  // dup v0.4s, w29
		0x9e62'0301,  // scvtf d1, x24
		0x9e78'0079,  // fcvtzs x25, d3
		0x9eae'0052,  // fmov x18, v2.d[1]
		0x4e18'1f43,  // ins v3.d[1], x26
		0x9e67'03e0,  // fmov d0, xzr
		0x9e66'001f,  // fmov xzr, d0
		0x9e62'03e0,  // scvtf d0, xzr
		0x4e08'0fe0,  // dup v0.2d, xzr
		0x9e78'001f,  // fcvtzs xzr, d0
		0x0e0c'3c1f,  // umov wzr, v0.s[1]
		svc,
	};
	auto cpu = fp_state(0);
	cpu.registers[18] = 0x1818'1818'1818'1818ULL;
	cpu.registers[23] = 0x2323'2323'2323'2323ULL;
	cpu.registers[24] = 12345;
	cpu.registers[25] = 0x2525'2525'2525'2525ULL;
	cpu.registers[26] = 0x2626'2626'2626'2626ULL;
	cpu.registers[28] = 0x2828'2828'2828'2828ULL;
	cpu.registers[29] = 0x2929'2929'2929'2929ULL;
	cpu.sp = data_base + 0x800;
	std::uint64_t v1_low = 0;
	std::memcpy(&v1_low, cpu.vectors[1].bytes.data(), sizeof(v1_low));
	std::uint64_t v1_word1 = 0;
	std::memcpy(&v1_word1, cpu.vectors[1].bytes.data() + 4, 4);
	const auto runs = twice(words, cpu);
	const auto &result = runs.v2_cold;
	require(result.event == Event::system_call);
	require_v2_ran_warm(runs, words.size() - 1);
	/* The frame's registers were read and written as the words say. */
	std::uint64_t v2_low = 0;
	std::memcpy(&v2_low, result.cpu.vectors[2].bytes.data(), sizeof(v2_low));
	require(v2_low == cpu.registers[23]);
	require(result.cpu.registers[28] == v1_word1);
	/* fmov x18, v2.d[1] came after fmov d2, x23, which cleared it. */
	require(result.cpu.registers[18] == 0);
	std::uint64_t v3_high = 0;
	std::memcpy(&v3_high, result.cpu.vectors[3].bytes.data() + 8, sizeof(v3_high));
	require(v3_high == cpu.registers[26]);
	/* d3 is 3.75, converted towards zero. */
	require(result.cpu.registers[25] == 3);
	/* The zero register is no stack pointer. */
	for (const auto byte : result.cpu.vectors[0].bytes)
		require(byte == std::byte{0});
	require(result.cpu.sp == cpu.sp);
	require(result.cpu.registers[24] == cpu.registers[24]);
	(void)v1_low;
}

/* A guest that enables an exception trap runs one instruction per dispatch,
 * on the legacy backend. */
void enabled_floating_point_traps_leave_the_words_to_the_legacy_backend()
{
	const std::vector<std::uint32_t> words{
		0x1e62'2820,  // fadd d0, d1, d2
		0x1e62'0820,  // fmul d0, d1, d2
		svc,
	};
	/* Invalid operation trapped (bit 8). */
	const auto cpu = fp_state(1U << 8);
	const auto result = both(words, cpu);
	require(result.v2.v2_counts.units == 0);
	require(result.v2.v2_counts.guest_instructions == 0);
}

/* The vectors and the FP environment are the guest's across the helpers a
 * memory access takes: a refill, and the terminal exit of an access that
 * crosses a page. */
void vectors_and_the_fp_environment_survive_a_refill_and_a_terminal()
{
	const std::vector<std::uint32_t> words{
		0x1e62'0820,  // fmul d0, d1, d2        (d1 is a denormal: IDC with FZ)
		0xf94000e5,   // ldr x5, [x7]           (a refill)
		0x4ea1'1c28U, // mov v8.16b, v1.16b
		0x4e22'8429U, // add v9.16b, v1.16b, v2.16b
		0xf9400106,   // ldr x6, [x8]           (across the page end: the terminal)
		0x1e62'0823,  // fmul d3, d1, d2
		0x4ea0'1c0aU, // mov v10.16b, v0.16b
		0x0e20'8400U, // add v0.8b, v0.8b, v0.8b
		svc,
	};
	auto cpu = fp_state(1U << 24);
	cpu.registers[7] = data_base + 0x40;
	cpu.registers[8] = data_base + page - 4;
	const auto runs = twice(words, cpu);
	const auto &result = runs.v2_cold;
	require(result.event == Event::system_call);
	require(result.executed == words.size());
	/* The unit of eight, and after the terminal the unit of the three words
	 * behind the crossing access. */
	require_v2_ran(result, 11);
	require(result.v2_counts.units == 2);
	require(result.v2_counts.refills >= 1);
	require(result.v2_counts.terminals == 1);
	/* FZ flushed the denormal input: IDC. */
	require((result.cpu.fpsr & 0x80U) != 0);
	require(runs.v2_warm.v2_counts.terminals == 1);
}

/* A word the legacy backend runs ends the unit before it, and the legacy
 * block that begins there runs to its end: the registers and the environment
 * pass between the two. */
void a_unit_ends_before_a_floating_point_word_it_does_not_lower()
{
	const std::vector<std::uint32_t> words{
		0x1e62'2820,  // fadd d0, d1, d2
		0x1e7e'0001,  // fjcvtzs w1, d0         (the legacy backend's)
		0x1e62'0820,  // fmul d0, d1, d2
		svc,
	};
	const auto cpu = fp_state(1U << 24);
	const auto runs = twice(words, cpu);
	const auto &result = runs.v2_cold;
	require(result.event == Event::system_call);
	require(result.v2_counts.guest_instructions == 1);
	require(result.v2_counts.units == 1);
	require(result.v2_counts.refused == 0);
}

/* What the legacy backend does with a word: it translates it (and the
 * system call after it) or it does not, the word being reserved, unimplemented
 * or without a native form on the host. */
struct LegacyTranslation final {
	bool translated{};
};

[[nodiscard]] LegacyTranslation legacy_translation(std::uint32_t word)
{
	const std::array<std::uint32_t, 2> guest{word, svc};
	const auto compiled = jit_test::compile_block(0x5b00'0000, guest);
	LegacyTranslation result;
	result.translated = compiled.guest_instructions == 2 && !compiled.guest_illegal;
	return result;
}

/* FJCVTZS, FCADD and FCMLA: the legacy backend translates them with more
 * than their registers renamed, which v2 does not do yet. */
[[nodiscard]] bool left_to_the_legacy_backend_by_design(std::uint32_t word)
{
	return (word & 0xffff'fc00U) == 0x1e7e'0000U ||
	       uml::cpu::arm64::detail::decode_floating_complex(word).recognized;
}

/* The profiles the decision is checked on: the host's own, the baseline of
 * the Apple ABI, and the host's with one capability taken away. */
[[nodiscard]] std::vector<uml::cpu::HostCapabilities> capability_profiles()
{
	using Host = uml::cpu::HostCapabilities;
	using Feature = uml::cpu::ArmFeature;
	const Host probed = uml::platform::apple::probed_host_capabilities();
	std::vector<Host> profiles{probed, uml::cpu::baseline_host_capabilities()};
	const auto without_flag = [&](bool Host::*flag) {
		auto host = probed;
		host.*flag = false;
		profiles.push_back(host);
	};
	without_flag(&Host::floating_point);
	without_flag(&Host::advanced_simd);
	without_flag(&Host::fp16);
	without_flag(&Host::aes);
	without_flag(&Host::pmull);
	without_flag(&Host::sha1);
	without_flag(&Host::sha2);
	without_flag(&Host::sha3);
	without_flag(&Host::sha512);
	for (const auto feature :
	     {Feature::bf16, Feature::i8mm, Feature::dotprod, Feature::rdm,
	      Feature::fhm, Feature::frintts, Feature::fcma, Feature::jscvt}) {
		auto host = probed;
		host.supported.reset(static_cast<std::size_t>(feature));
		profiles.push_back(host);
	}
	return profiles;
}

/* The decision of v2 is the legacy backend's: over words made by changing a
 * few bits of the words of every class, and over words of the class at
 * random, on each profile, v2 lowers a word only when the legacy backend
 * translates it, and the legacy backend translates no word that v2 refuses
 * but for those it leaves to it by design. */
void the_lowering_decision_is_the_legacy_backends_over_the_class()
{
	std::uint64_t seed = 0x2545'f491'4f6c'dd1dULL;
	const auto next = [&seed] {
		seed ^= seed << 13;
		seed ^= seed >> 7;
		seed ^= seed << 17;
		return seed;
	};
	std::size_t lowered = 0;
	std::size_t refused = 0;
	std::size_t by_design = 0;
	const auto check = [&](std::uint32_t word) {
		const auto form = v2::decode_fp(word, uml::cpu::host_capabilities());
		require(v2::lowers(word) == form.has_value());
		const auto legacy = legacy_translation(word);
		if (form) {
			if (!legacy.translated)
				std::fprintf(stderr, "v2 lowers %08x, legacy does not\n", word);
			require(legacy.translated);
			++lowered;
		} else {
			const bool design = left_to_the_legacy_backend_by_design(word);
			if (legacy.translated && !design)
				std::fprintf(stderr, "legacy lowers %08x, v2 does not\n", word);
			require(!legacy.translated || design);
			by_design += legacy.translated;
			++refused;
		}
	};
	const auto &base = every_class();
	for (const auto &profile : capability_profiles()) {
		const uml::cpu::HostCapabilitiesScope scope{profile};
		for (std::size_t round = 0; round < 40; ++round) {
			for (const auto word : base) {
				if (word == svc)
					continue;
				auto changed = word;
				const unsigned flips = 1U + static_cast<unsigned>(next() % 5U);
				for (unsigned flip = 0; flip < flips; ++flip) {
					unsigned bit = 10U + static_cast<unsigned>(next() % 22U);
					if (bit >= 25U && bit <= 27U)
						bit = 28U;
					changed ^= 1U << bit;
				}
				check(changed);
			}
		}
		for (std::size_t count = 0; count < 10'000; ++count)
			check(static_cast<std::uint32_t>(next()) | 0x0e00'0000U);
	}
	/* The words themselves, on the host's own profile. */
	{
		const uml::cpu::HostCapabilitiesScope scope{
			uml::platform::apple::probed_host_capabilities()};
		for (const auto word : base)
			if (word != svc) {
				require(v2::lowers(word));
				require(legacy_translation(word).translated);
			}
	}
	require(lowered != 0 && refused != 0 && by_design != 0);
}

} // namespace

int main(int argc, char **argv)
{
	if (argc > 1)
		only_row = argv[1];
	const uml::testing::RuntimeTestRoute runtime_route;
	require(arm64::set_jit_cache_budget(256U * 1024U * 1024U, 2));
	require(jit_available() == 1);
	std::signal(SIGABRT, &report_row);
	ROW(every_class_matches_the_legacy_backend_under_each_fp_environment);
	ROW(general_registers_of_the_words_follow_the_guest_map);
	ROW(enabled_floating_point_traps_leave_the_words_to_the_legacy_backend);
	ROW(vectors_and_the_fp_environment_survive_a_refill_and_a_terminal);
	ROW(a_unit_ends_before_a_floating_point_word_it_does_not_lower);
	ROW(the_lowering_decision_is_the_legacy_backends_over_the_class);
	if (rows_run == 0) {
		std::fprintf(stderr, "no row matches \"%s\"\n", only_row);
		return 1;
	}
	return 0;
}
