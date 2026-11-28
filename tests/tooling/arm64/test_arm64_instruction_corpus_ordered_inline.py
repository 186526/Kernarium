#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check the A64 instruction corpus's mid-block ordered-access records.

tools/arm64-tests/ordered-inline-corpus.py writes the cases that run STLR,
STLUR, LDAPUR and the LDAPURS forms among ordinary instructions. This test
re-derives the contract from the current script and hand-written words:

- provenance.json names the script and its case counts;
- the one arm64-ordered-inline record is the script's;
- the program words are the encodings written out here;
- a case that faults retires the instructions before the faulting one, stops
  with the PC at the faulting word and reports the address and access the
  architecture names; and
- every case that runs STLUR or LDAPUR needs FEAT_LRCPC2 natively, and no
  other case needs a feature.

build-unit-corpus.py --check already refuses a pack whose recorded script
hash is stale.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import hashlib
import importlib.util
import pathlib
import sys

REPOSITORY = pathlib.Path(__file__).resolve().parents[3]
GENERATOR = REPOSITORY / "tools" / "arm64-tests" / "ordered-inline-corpus.py"
CODE_BASE = 0x4F00_0000

# Words by their text, for the encoders the script builds them with.
EXPECTED_WORDS = (
    ("stlr x3, [x2]", 0xC89F_FC43),
    ("stlrb w7, [x2]", 0x089F_FC47),
    ("stlrh w3, [x2]", 0x489F_FC43),
    ("stlr w3, [x2]", 0x889F_FC43),
    ("stlr xzr, [x2]", 0xC89F_FC5F),
    ("stlr x3, [sp]", 0xC89F_FFE3),
    ("ldar x4, [sp]", 0xC8DF_FFE4),
    ("stlur x3, [x2, #-8]", 0xD91F_8043),
    ("ldapur x4, [x2, #-8]", 0xD95F_8044),
    ("ldapursw x5, [x2, #-8]", 0x999F_8045),
    ("ldapursh x6, [x2, #-8]", 0x599F_8046),
    ("ldapursb x7, [x2, #-8]", 0x199F_8047),
    ("ldapursh w8, [x2, #-8]", 0x59DF_8048),
    ("ldapursb w9, [x2, #-8]", 0x19DF_8049),
    ("ldapur w10, [x2, #-8]", 0x995F_804A),
    ("ldapurh w11, [x2, #-8]", 0x595F_804B),
    ("ldapurb w12, [x2, #-8]", 0x195F_804C),
    ("add x5, x5, #1", 0x9100_04A5),
    ("sub x4, x4, #1", 0xD100_0484),
    ("cbnz x4, #-16", 0xB5FF_FF84),
    ("add x6, x6, x5", 0x8B05_00C6),
)


def load_generator():
    spec = importlib.util.spec_from_file_location("ordered_inline_corpus",
                                                  GENERATOR)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def check_encodings(gen) -> None:
    built = {
        "stlr x3, [x2]": gen.stlr(3, 3, 2),
        "stlrb w7, [x2]": gen.stlr(0, 7, 2),
        "stlrh w3, [x2]": gen.stlr(1, 3, 2),
        "stlr w3, [x2]": gen.stlr(2, 3, 2),
        "stlr xzr, [x2]": gen.stlr(3, 31, 2),
        "stlr x3, [sp]": gen.stlr(3, 3, 31),
        "ldar x4, [sp]": gen.ldar(3, 4, 31),
        "stlur x3, [x2, #-8]": gen.stlur(3, 3, 2, -8),
        "ldapur x4, [x2, #-8]": gen.ldapur(3, 4, 2, -8),
        "ldapursw x5, [x2, #-8]": gen.ldapurs_x(2, 5, 2, -8),
        "ldapursh x6, [x2, #-8]": gen.ldapurs_x(1, 6, 2, -8),
        "ldapursb x7, [x2, #-8]": gen.ldapurs_x(0, 7, 2, -8),
        "ldapursh w8, [x2, #-8]": gen.ldapurs_w(1, 8, 2, -8),
        "ldapursb w9, [x2, #-8]": gen.ldapurs_w(0, 9, 2, -8),
        "ldapur w10, [x2, #-8]": gen.ldapur(2, 10, 2, -8),
        "ldapurh w11, [x2, #-8]": gen.ldapur(1, 11, 2, -8),
        "ldapurb w12, [x2, #-8]": gen.ldapur(0, 12, 2, -8),
        "add x5, x5, #1": gen.add_imm(5, 5, 1),
        "sub x4, x4, #1": gen.sub_imm(4, 4, 1),
        "cbnz x4, #-16": gen.cbnz(4, -4),
        "add x6, x6, x5": gen.add_reg(6, 6, 5),
    }
    for text, word in EXPECTED_WORDS:
        if built[text] != word:
            raise SystemExit(f"{text}: {built[text]:08x} is not {word:08x}")


def without_invalid_bits(item: dict) -> dict:
    return dict(item, cases=[{key: value for key, value in case.items()
                              if key != "invalid_encoding"}
                             for case in item["cases"]])


def is_ldapur_or_stlur(word: int) -> bool:
    return word & 0x3F20_0C00 == 0x1900_0000


def check_record(gen, record: dict, meta: dict) -> int:
    if without_invalid_bits(record) != without_invalid_bits(gen.build()):
        raise SystemExit(f"{record['record']}: not the script's record")
    if meta.get("script") != gen.SITE or \
            any(meta.get(key) != value for key, value in gen.counts().items()) \
            or meta.get("sha256") != hashlib.sha256(
                GENERATOR.read_bytes()).hexdigest():
        raise SystemExit("provenance.json describes another script")
    if record["options"] != [] or record["profiles"] != ["4k"]:
        raise SystemExit(f"{record['record']}: not an optionless 4 KiB record")
    programs = [[int(word, 16) for _offset, word in program["words"]]
                for program in record["programs"]]
    names = set()
    faults = 0
    for case in record["cases"]:
        name = case["name"]
        names.add(name)
        words = programs[case["program"]]
        initial = case["initial"]
        expected = case["expected"]
        if case["invalid_encoding"] or "tbi_enabled" in initial:
            raise SystemExit(f"{name}: not a plain top-byte-ignore-off case")
        # Only the unscaled forms need FEAT_LRCPC2, and every one does.
        needs = ["lrcpc2"] if any(is_ldapur_or_stlur(word)
                                  for word in words) else []
        if case["native"] != needs:
            raise SystemExit(f"{name}: native {case['native']}, "
                             f"expected {needs}")
        if words[-1] != 0xD400_0001:
            raise SystemExit(f"{name}: the program does not end in SVC")
        if case["event"] == "system-call":
            if int(expected["pc"], 16) != CODE_BASE + 4 * len(words) or \
                    "fault" in case:
                raise SystemExit(f"{name}: not a completed program")
            continue
        faults += 1
        # A fault: the words before the faulting one retired, the PC is the
        # faulting word, which is the second of these programs, and the
        # access is the memory access that word makes.
        if case["event"] != "memory-fault" or case["retired"] != 1 or \
                int(expected["pc"], 16) != CODE_BASE + 4:
            raise SystemExit(f"{name}: not a fault after one retired word")
        word = words[1]
        store = word & 0x3FFF_FC00 == 0x089F_FC00 or \
            word & 0x3FC0_0C00 == 0x1900_0000
        load = word & 0x3FC0_0C00 == 0x1940_0000
        if not (store or load):
            raise SystemExit(f"{name}: the faulting word is not an ordered "
                             "access")
        if case["fault"]["access"] != ("write" if store else "read"):
            raise SystemExit(f"{name}: the wrong access")
    if len(names) != len(record["cases"]):
        raise SystemExit("two cases share a name")
    if faults != gen.counts()["fault_cases"] or faults == 0:
        raise SystemExit("the fault cases are not the script's")
    return len(record["cases"])


def main() -> int:
    gen = load_generator()
    builder = gen.corpus
    corpus, _tokens = builder.decode_pack(pathlib.Path(sys.argv[1]).read_bytes())
    check_encodings(gen)
    ours = list(builder.dump_records(corpus, [gen.PRODUCER]))
    if len(ours) != 1:
        raise SystemExit(f"{len(ours)} arm64-ordered-inline records, "
                         "expected one")
    cases = check_record(gen, ours[0], corpus.meta.get("ordered_inline", {}))
    print(f"mid-block ordered-access records: {cases} cases")
    return 0


if __name__ == "__main__":
    sys.exit(main())
