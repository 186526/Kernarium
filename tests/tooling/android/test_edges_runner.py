#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The display edges runner's pure parts, without a guest.

run_android_edges.py plays the host against a booted release: it reads the golden file, writes requests, waits for
answers and judges what `dumpsys display` shows. The tests here run those parts: the golden file's reading, the
runner's own model of what a body requires (checked against the cutout strings of the golden file through a path
reader of this test's, so that the model and the strings, which the helper's JVM test checks against the Java
builder, agree three ways), its comparison (containment, never short, up to two pixels beyond) at every rotation,
its readers of the dumps in the layout of the framework's toString methods, the request and answer protocol over a
scripted guest, and the parser probe's DEX (read back with an independent reader, as the property probe's is).
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import hashlib
import importlib.util
import math
from pathlib import Path
import re
import struct
import sys
import types
import unittest
import zlib

TESTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(TESTS / "integration/android"))
SPEC = importlib.util.spec_from_file_location("run_android_edges", TESTS / "integration/android/run_android_edges.py")
assert SPEC is not None and SPEC.loader is not None
runner = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = runner
SPEC.loader.exec_module(runner)
import edges_probe_dex  # noqa: E402


def path_bounds(spec: str, width: int, height: int) -> dict[str, tuple[int, int, int, int]]:
    """The bounds of the pieces of a cutout string, by a reader of the string's few commands (M, H, V, A, Z): the top
    piece's origin is the display's centre, or its left or right edge after `@left` or `@right`; the piece after
    `@bottom` has the bottom edge's centre as its origin. A capsule's arcs reach a radius beyond its straight edges, to
    the right when the arc runs down (clockwise) and to the left when it runs up."""
    result = {}
    top_text, _, bottom_text = spec.partition("@bottom")
    for name, text, origin_y in (("top", top_text, 0), ("bottom", bottom_text, height)):
        if not text.strip():
            continue
        origin_x = width / 2
        marker = re.search(r"@(left|right)", text)
        if marker:
            origin_x = 0 if marker.group(1) == "left" else width
            text = text.replace(marker.group(0), "")
        tokens = re.findall(r"[MHVAZ]|-?\d+(?:\.\d+)?(?:,-?\d+(?:\.\d+)?)?", text)
        xs, ys = [], []
        x = y = 0.0
        command = ""
        index = 0
        while index < len(tokens):
            token = tokens[index]
            index += 1
            if token in "MHVAZ":
                command = token
                continue
            if command == "M":
                x, y = (float(item) for item in token.split(","))
            elif command == "H":
                x = float(token)
            elif command == "V":
                y = float(token)
            elif command == "A":
                radius = float(token.split(",")[0])
                index += 3  # rotation, large arc and sweep flags
                end_x, end_y = (float(item) for item in tokens[index].split(","))
                index += 1
                xs.append(end_x + radius if end_y > y else end_x - radius)
                x, y = end_x, end_y
            xs.append(x)
            ys.append(y)
        result[name] = (math.floor(origin_x + min(xs)), math.floor(origin_y + min(ys)),
                        math.ceil(origin_x + max(xs)), math.ceil(origin_y + max(ys)))
    return result


class GoldenTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fixture = runner.Fixture.load()

    def test_the_golden_file_is_read_whole(self) -> None:
        self.assertEqual(len(self.fixture.displays), 8)
        self.assertGreaterEqual(len(self.fixture.shapes), 90)
        self.assertGreaterEqual(len(self.fixture.ranges), 70)
        self.assertGreaterEqual(len(self.fixture.syntax), 50)
        phone = self.fixture.displays["phone"]
        self.assertEqual((phone.width, phone.height, phone.dpi), (804, 1748, 320))

    def test_the_runners_model_equals_the_bounds_of_every_fixture_string(self) -> None:
        checked = 0
        for shape in self.fixture.shapes:
            if not shape.cutout:
                continue
            display = self.fixture.displays[shape.display]
            expected = runner.expected_for(shape.body, display)
            bounds = path_bounds(shape.cutout, display.width, display.height)
            for edge, name in ((1, "top"), (3, "bottom")):
                if expected.bounds[edge] is None:
                    self.assertNotIn(name, bounds, shape.name)
                else:
                    self.assertEqual(bounds[name], expected.bounds[edge], f"{shape.name} {name}")
                    checked += 1
        self.assertGreaterEqual(checked, 100)

    def test_the_models_dimensions_are_the_fixtures(self) -> None:
        for shape in self.fixture.shapes:
            display = self.fixture.displays[shape.display]
            expected = runner.expected_for(shape.body, display)
            if shape.radii is None:
                self.assertEqual(shape.cutout, "", shape.name)
            else:
                self.assertEqual((expected.radii[0], expected.radii[2], expected.padding), shape.radii, shape.name)

    def test_request_and_answer_lines(self) -> None:
        self.assertEqual(runner.request_line("3f9a01c2", 1, "a", "off"), "v=1 n=3f9a01c2 g=1 m=a off")
        parsed = runner.parse_answer("v=1 n=3f9a01c2 g=1 d=0a829a34 s=applied")
        self.assertEqual(parsed, {"id": "3f9a01c2", "generation": "1", "digest": "0a829a34", "state": "applied"})
        self.assertIsNone(runner.parse_answer("v=1 n=3f9a01c2"))
        self.assertIsNone(runner.parse_answer(""))


class ComparisonTests(unittest.TestCase):
    DISPLAY = runner.Display("phone", 804, 1748, 320)
    BODY = "top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37"

    def observed(self, expected: "runner.Expected", rotation: int = 0) -> "runner.Observed":
        turned = runner.turned(expected, self.DISPLAY, rotation)
        return runner.Observed([None if b is None else tuple(b) for b in turned.bounds], list(turned.insets),
                               list(turned.radii), rotation, "")

    def test_the_exact_shape_matches_at_every_rotation(self) -> None:
        expected = runner.expected_for(self.BODY, self.DISPLAY)
        for rotation in range(4):
            self.assertIsNone(runner.mismatch(runner.turned(expected, self.DISPLAY, rotation),
                                              self.observed(expected, rotation)), rotation)

    def test_rotation_moves_the_pieces_to_the_edges_they_are_on_after_the_turn(self) -> None:
        expected = runner.expected_for(self.BODY, self.DISPLAY)
        turned = runner.turned(expected, self.DISPLAY, 1)
        # The top piece, turned a quarter, is on the left edge of the landscape display; the bottom band on the right.
        self.assertIsNotNone(turned.bounds[0])
        self.assertIsNotNone(turned.bounds[2])
        self.assertIsNone(turned.bounds[1])
        self.assertIsNone(turned.bounds[3])
        self.assertEqual(turned.bounds[0], runner.rotate_rect(expected.bounds[1], 804, 1748, 1))

    def test_containment_not_size(self) -> None:
        expected = runner.expected_for(self.BODY, self.DISPLAY)
        top = expected.bounds[1]
        assert top is not None

        def with_top(rect: tuple[int, int, int, int]) -> "runner.Observed":
            observed = self.observed(expected)
            observed.bounds[1] = rect
            return observed

        for rect, passes in (((top[0] - 2, top[1], top[2] + 2, top[3]), True), ((top[0] - 3, top[1], top[2], top[3]), False),
                             ((top[0] + 1, top[1], top[2], top[3]), False), ((top[0], top[1], top[2] - 1, top[3]), False),
                             ((top[0] + 3, top[1], top[2] + 3, top[3]), False)):
            problem = runner.mismatch(expected, with_top(rect))
            self.assertEqual(problem is None, passes, f"{rect}: {problem}")

    def test_an_inset_and_a_radius_pass_at_the_value_or_two_more_never_less(self) -> None:
        expected = runner.expected_for(self.BODY, self.DISPLAY)
        for delta, passes in ((0, True), (2, True), (3, False), (-1, False)):
            observed = self.observed(expected)
            observed.insets[1] += delta
            self.assertEqual(runner.mismatch(expected, observed) is None, passes, f"inset {delta}")
            observed = self.observed(expected)
            observed.radii[2] += delta
            self.assertEqual(runner.mismatch(expected, observed) is None, passes, f"radius {delta}")

    def test_a_piece_where_none_is_required_fails(self) -> None:
        expected = runner.expected_for("top=- bottom=- rt=64 rb=64 pad=19", self.DISPLAY)
        observed = self.observed(expected)
        self.assertIsNone(runner.mismatch(expected, observed))
        observed.bounds[1] = (0, 0, 10, 10)
        self.assertIn("where none is required", runner.mismatch(expected, observed) or "")


DISPLAY_LINE = (
    'mOverrideDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, uniqueId "local:0", app 804 x 1748, '
    'real 804 x 1748, largest app 804 x 1748, smallest app 804 x 1748, rotation 0, density 320 (320.0 x 320.0) dpi, '
    'cutout DisplayCutout{insets=Rect(0, 101 - 0, 68) waterfall=Insets{left=0, top=0, right=0, bottom=0} '
    'boundingRect={Bounds=[Rect(0, 0 - 0, 0), Rect(307, 28 - 497, 101), Rect(0, 0 - 0, 0), Rect(241, 1680 - 563, 1748)]} '
    'cutoutPathParserInfo={CutoutPathParserInfo{displayWidth=804 displayHeight=1748 physicalDisplayWidth=804 '
    'physicalDisplayHeight=1748 density={2.0} cutoutSpec={M -58.5,28 H 58.5 Z @bottom M -161,-68 H 161 V 0 H -161 Z} '
    'rotation={0} scale={1.0} physicalPixelDisplaySizeRatio={1.0}}} sideOverrides=null}, '
    'roundedCorners RoundedCorners{[RoundedCorner{position=TopLeft, radius=124, center=Point(124, 124)}, '
    'RoundedCorner{position=TopRight, radius=124, center=Point(680, 124)}, '
    'RoundedCorner{position=BottomRight, radius=124, center=Point(680, 1624)}, '
    'RoundedCorner{position=BottomLeft, radius=124, center=Point(124, 1624)}]}, mode 1}'
)


class DumpTests(unittest.TestCase):
    def test_the_display_dump_gives_bounds_insets_corners_rotation_and_spec(self) -> None:
        observed = runner.parse_display_dump("Logical Displays:\n  Display 0:\n    " + DISPLAY_LINE + "\n")
        self.assertEqual(observed.bounds, [None, (307, 28, 497, 101), None, (241, 1680, 563, 1748)])
        self.assertEqual(observed.insets, [0, 101, 0, 68])
        self.assertEqual(observed.radii, [124, 124, 124, 124])
        self.assertEqual(observed.rotation, 0)
        self.assertTrue(observed.spec.startswith("M -58.5,28"))
        expected = runner.expected_for("top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37",
                                       runner.Display("phone", 804, 1748, 320))
        self.assertIsNone(runner.mismatch(expected, observed))

    def test_a_dump_without_a_cutout_fails_loudly(self) -> None:
        with self.assertRaises(runner.Failure):
            runner.parse_display_dump("Logical Displays:\n  nothing here\n")

    def test_insets_frames(self) -> None:
        frames = runner.parse_insets_frames(
            "  InsetsSource type=statusBars frame=[0,0][804,101] visible=true\n"
            "  InsetsSource id=2 type=navigationBars frame=[0,1680][804,1748] visible=true\n")
        self.assertEqual(frames["statusBars"], (0, 0, 804, 101))
        self.assertEqual(frames["navigationBars"], (0, 1680, 804, 1748))

    def test_the_supported_modes_are_read_from_the_first_line_that_lists_them(self) -> None:
        line = ('mBaseDisplayInfo=DisplayInfo{real 804 x 1748, supportedModes [{id=1, width=804, height=1748, fps=60.0, '
                'alternativeRefreshRates=[]}, {id=2, width=804, height=1748, fps=120.0, alternativeRefreshRates=[]}], '
                'defaultModeId 1}')
        self.assertEqual(runner.parse_mode_sizes("x\n" + line), {(804, 1748)})
        two = line.replace("{id=2, width=804", "{id=2, width=402")
        self.assertEqual(runner.parse_mode_sizes(two), {(804, 1748), (402, 1748)})
        with self.assertRaises(runner.Failure):
            runner.parse_mode_sizes("nothing")

    def test_the_overlay_list_and_the_users_and_the_probe_output(self) -> None:
        listing = ("android\n[x] android.kernarium.edges:edges_a\n[ ] android.kernarium.edges:edges_b\n"
                   "[x] com.android.internal.display.cutout.emulation.tall\n")
        slots = runner.helper_slots(runner.parse_overlay_list(listing))
        self.assertEqual(slots, {"edges_a": True, "edges_b": False})
        users = runner.parse_users("Users:\n\tUserInfo{0:Owner:c13} running\n\tUserInfo{10:probe:400} \n")
        self.assertEqual(users, [(0, True), (10, False)])
        rows = runner.parse_probe_output("L=null T=Rect(1, 2 - 3, 4) R=null B=null S=Rect(0, 4 - 0, 0)\n")
        self.assertEqual(rows, [{"L": None, "T": "Rect(1, 2 - 3, 4)", "R": None, "B": None, "S": "Rect(0, 4 - 0, 0)"}])
        with self.assertRaises(runner.Failure):
            runner.parse_probe_output("garbage\n")


class ScriptedGuest:
    """A guest whose property follows a script: `settings put` writes the request, and the answers appear after it."""

    def __init__(self, answers: list[str], overlay_lists: list[str] | None = None) -> None:
        self.answers = list(answers)
        self.written: list[str] = []
        self.current = ""
        # What `cmd overlay list` prints at each call, the last one again after that.
        self.overlay_lists = list(overlay_lists or [""])

    def alive(self) -> None:
        pass

    def shell(self, command: str, timeout: float = 0) -> str:
        if command.startswith("settings put global"):
            self.written.append(command)
            return ""
        if command.startswith("cmd overlay list"):
            return self.overlay_lists.pop(0) if len(self.overlay_lists) > 1 else self.overlay_lists[0]
        if command.startswith("getprop"):
            if self.written and self.answers:
                self.current = self.answers.pop(0)
            return self.current + "\n"
        return ""


OVERLAYS_OFF = "[ ] android.kernarium.edges:edges_a\n"
OVERLAYS_A = "[x] android.kernarium.edges:edges_a\n"
OVERLAYS_B = "[x] android.kernarium.edges:edges_b\n"


class ProtocolTests(unittest.TestCase):
    def test_a_request_is_written_and_its_answers_are_followed_by_id_and_generation(self) -> None:
        display = runner.Display("phone", 804, 1748, 320)
        edges = runner.Edges(ScriptedGuest([]), display)
        request_id = edges.next_id()
        generation = edges.generation + 1
        guest = ScriptedGuest(["v=1 n=ffffffff g=9 d=- s=applied",
                               f"v=1 n={request_id} g={generation} d=0a829a34 s=pending",
                               f"v=1 n={request_id} g={generation} d=0a829a34 s=applied"],
                              overlay_lists=[OVERLAYS_OFF, OVERLAYS_A])
        edges = runner.Edges(guest, display)
        edges.counter = int(request_id[3:], 16) - 1
        answered = edges.apply("top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37")
        self.assertEqual(answered.state, "applied")
        self.assertEqual(answered.digest, "0a829a34")
        self.assertIsNotNone(answered.pending_seconds)
        self.assertEqual(len(guest.written), 1)
        self.assertIn("m=a top=0,28,189,73", guest.written[0])
        self.assertEqual(len(edges.commit_times), 1)

    def test_only_a_change_of_the_enabled_slot_is_a_commit(self) -> None:
        display = runner.Display("phone", 804, 1748, 320)
        body = "top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37"
        # A duplicate: the slot in force is the same before and after, however the request is answered.
        guest = ScriptedGuest(["v=1 n=ffffffff g=9 d=0a829a34 s=applied"], overlay_lists=[OVERLAYS_A])
        edges = runner.Edges(guest, display)
        edges.counter = 0
        request_id = edges.next_id()
        edges.counter = 0
        guest.answers = [f"v=1 n={request_id} g=1 d=0a829a34 s=applied"]
        self.assertEqual(edges.apply(body).state, "applied")
        self.assertEqual(edges.commit_times, [], "a duplicate is no commit")
        # A change of slot is one, and so is off.
        guest = ScriptedGuest([], overlay_lists=[OVERLAYS_A, OVERLAYS_B, OVERLAYS_B, OVERLAYS_OFF])
        edges = runner.Edges(guest, display)
        request_id = edges.next_id()
        edges.counter = 0
        guest.answers = [f"v=1 n={request_id} g=1 d=0a829a34 s=applied"]
        edges.apply(body)
        self.assertEqual(len(edges.commit_times), 1)
        request_id = edges.next_id()
        edges.counter = 1
        guest.answers = [f"v=1 n={request_id} g=2 d=off s=off"]
        edges.apply("off")
        self.assertEqual(len(edges.commit_times), 2, "off with a slot in force is a change")

    def test_a_check_a_refusal_and_a_duplicate_are_not_counted_when_the_caller_says_so(self) -> None:
        display = runner.Display("phone", 804, 1748, 320)
        guest = ScriptedGuest([], overlay_lists=[OVERLAYS_A, OVERLAYS_B])
        edges = runner.Edges(guest, display)
        request_id = edges.next_id()
        edges.counter = 0
        guest.answers = [f"v=1 n={request_id} g=1 d=0a829a34 s=applied"]
        edges.send("a", "top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37", count=False)
        self.assertEqual(edges.commit_times, [])
        self.assertIsNotNone(edges.last)

    def test_the_unchanged_id_is_written_again_with_another_generation(self) -> None:
        guest = ScriptedGuest([])
        edges = runner.Edges(guest, runner.Display("phone", 804, 1748, 320))
        edges.last = ("0a0b0c0d", 99999, "off")
        slept = []
        original = runner.time.sleep
        runner.time.sleep = slept.append
        try:
            edges.notify_unchanged(3)
        finally:
            runner.time.sleep = original
        lines = [command.split("'")[1] if "'" in command else command for command in guest.written]
        self.assertEqual(len(lines), 3)
        generations = [int(re.search(r" g=(\d+) ", line).group(1)) for line in lines]
        self.assertEqual(len(set(generations)), 3, "each write changes the value")
        self.assertTrue(all(1 <= generation <= 99999 for generation in generations))
        self.assertTrue(all(" n=0a0b0c0d " in line for line in lines), "the id never changes")

    def test_the_ids_are_eight_hex_digits_and_distinct(self) -> None:
        edges = runner.Edges(ScriptedGuest([]), runner.Display("phone", 804, 1748, 320))
        ids = [edges.next_id() for _ in range(300)]
        self.assertEqual(len(set(ids)), 300)
        self.assertTrue(all(re.fullmatch(r"[0-9a-f]{8}", item) for item in ids))

    def test_the_digest_of_a_body_and_the_literal_off(self) -> None:
        # The answer names the digest of a body and the literal `off` for off, whose own digest is b4dc66dd.
        self.assertEqual(runner.digest_of("top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37"), "0a829a34")
        self.assertEqual(runner.digest_of("off"), "b4dc66dd")
        shapes = {shape.body: shape for shape in runner.Fixture.load().shapes}
        self.assertEqual(shapes["off"].digest, "b4dc66dd")
        for body, shape in shapes.items():
            self.assertEqual(runner.digest_of(shape.canonical), shape.digest, body)

    def test_the_churn_run_is_judged_on_real_changes_and_the_limit_a_trial_leaves(self) -> None:
        applied = ["applied"] * runner.CHURN_CHANGES
        self.assertEqual(runner.CHURN_CHANGES, 11)
        self.assertIsNone(runner.judge_churn(applied + ["refused:busy"], runner.CHURN_CHANGES))
        # A cap of twelve (a trial that does not count its rollback) is a defect, not a pass.
        self.assertIsNotNone(runner.judge_churn(applied + ["applied", "refused:busy"], runner.CHURN_CHANGES + 1))
        self.assertIsNotNone(runner.judge_churn(applied + ["applied"], runner.CHURN_CHANGES))
        # Duplicates that answered applied are not changes.
        self.assertIsNotNone(runner.judge_churn(applied + ["refused:busy"], runner.CHURN_CHANGES - 1))
        self.assertIsNotNone(runner.judge_churn(["applied"] * 5 + ["refused:busy"], 5))

    def test_the_malformed_strings_need_one_row_each(self) -> None:
        specs = runner.MALFORMED_SPECS
        nothing = {"L": None, "T": None, "R": None, "B": None, "S": "Rect(0, 0 - 0, 0)"}
        self.assertIsNone(runner.malformed_problems(specs, [dict(nothing) for _ in specs]))
        self.assertIn("answered 0 lines", runner.malformed_problems(specs, []) or "")
        self.assertIn("answered 5 lines", runner.malformed_problems(specs, [dict(nothing) for _ in specs[:-1]]) or "")
        parsed = dict(nothing, T="Rect(0, 0 - 10, 10)")
        self.assertIn("did not read as no cutout", runner.malformed_problems(specs, [parsed] + [dict(nothing)] * (len(specs) - 1)) or "")

    def test_the_request_at_boot_is_a_shape_of_the_display_it_boots(self) -> None:
        fixture = runner.Fixture.load()
        for name, display in fixture.displays.items():
            if not any(shape.display == name and shape.body != "off" for shape in fixture.shapes):
                continue
            chosen = runner.boot_request_shape(fixture, display, None)
            self.assertEqual(chosen.display, name)
            self.assertNotEqual(chosen.body, "off")
            self.assertIn(chosen, fixture.shapes)
            # One that is not the shape in force, when the display has another.
            others = [shape for shape in fixture.shapes if shape.display == name and shape.body not in ("off", chosen.body)]
            if others:
                self.assertNotEqual(runner.boot_request_shape(fixture, display, chosen.body).body, chosen.body)
        # The island of the phone is not a shape of a display that takes corners only: the iPad's request carries none.
        ipad = runner.boot_request_shape(fixture, fixture.displays["ipad"], None)
        self.assertTrue(ipad.body.startswith("top=- bottom=- "), ipad.body)
        landscape = runner.boot_request_shape(fixture, fixture.displays["landscape"], None)
        self.assertTrue(landscape.body.startswith("top=- bottom=- "), landscape.body)
        with self.assertRaises(runner.Failure):
            runner.boot_request_shape(fixture, runner.Display("none", 1, 1, 1), None)

    def test_the_persistence_check_takes_its_own_budget(self) -> None:
        class Stop(Exception):
            pass

        calls: list[str] = []

        def apply(body: str):
            calls.append("apply")
            raise Stop()

        edges = types.SimpleNamespace(commit_times=[float(number) for number in range(runner.CHURN_CHANGES)], apply=apply)
        shape = runner.Shape("island", "phone", "top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37", "", "00000000", "", None)
        run = types.SimpleNamespace(edges=edges, shape_in_force=shape, note=lambda text: None)
        original = runner.restart
        runner.restart = lambda r, settle=True: (calls.append("restart"), r.edges.commit_times.clear())
        try:
            with self.assertRaises(Stop):
                runner.check_persistence(run)
        finally:
            runner.restart = original
        self.assertEqual(calls, ["restart", "apply"], "the churn left the boot's budget spent: a fresh boot comes first")
        # With budget left nothing restarts.
        calls.clear()
        edges.commit_times[:] = [1.0]
        runner.restart = lambda r, settle=True: calls.append("restart")
        try:
            with self.assertRaises(Stop):
                runner.check_persistence(run)
        finally:
            runner.restart = original
        self.assertEqual(calls, ["apply"])

    def test_the_catalogue_names_each_check_once_and_has_the_partial_parse_cases(self) -> None:
        names = [name for name, _ in runner.CHECKS]
        self.assertEqual(len(names), len(set(names)))
        for needed in ("boot answer", "one mode", "parser", "shapes", "negative", "duplicates and checks", "kill in a trial",
                       "churn", "persistence", "first request", "users", "helper", "process", "job"):
            self.assertIn(needed, names)
        # A string whose first part parses and whose second does not must read as no cutout at all.
        self.assertTrue(any("@bottom" in spec and spec.startswith("M -10,0 H 10 V 30 H -10 Z") for spec in runner.MALFORMED_SPECS))


def uleb128(data: bytes, offset: int) -> tuple[int, int]:
    value = shift = 0
    while True:
        byte = data[offset]
        offset += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            return value, offset


class ParserProbeDexTests(unittest.TestCase):
    """An independent reader of the probe's DEX: the layout rules and a walk of the instructions."""

    WIDTHS = {0x0E: 1, 0x12: 1, 0x1A: 2, 0x22: 2, 0x0A: 1, 0x0C: 1, 0x21: 1, 0x29: 2, 0x35: 2, 0x46: 2, 0x6E: 3,
              0x70: 3, 0x71: 3, 0x82: 1, 0xD8: 2}

    def setUp(self) -> None:
        self.data = edges_probe_dex.build_dex()

    def sections(self) -> dict[str, tuple[int, int]]:
        names = ("string_ids", "type_ids", "proto_ids", "field_ids", "method_ids", "class_defs", "data")
        return {name: struct.unpack_from("<II", self.data, 0x38 + 8 * number) for number, name in enumerate(names)}

    def test_the_header_and_digests(self) -> None:
        data = self.data
        self.assertEqual(data[:8], b"dex\n035\0")
        (checksum,) = struct.unpack_from("<I", data, 8)
        self.assertEqual(checksum, zlib.adler32(data[12:]) & 0xFFFFFFFF)
        self.assertEqual(data[12:32], hashlib.sha1(data[32:]).digest())
        self.assertEqual(struct.unpack_from("<II", data, 32), (len(data), 0x70))
        sections = self.sections()
        self.assertEqual(sections["field_ids"][0], 0)
        self.assertEqual(sections["data"][0] + sections["data"][1], len(data))

    def test_the_tables_are_sorted_and_the_class_is_a_public_class_with_one_static_main(self) -> None:
        data = self.data
        sections = self.sections()
        count, offset = sections["string_ids"]
        strings = []
        for index in range(count):
            (position,) = struct.unpack_from("<I", data, offset + 4 * index)
            _, position = uleb128(data, position)
            strings.append(data[position:data.index(b"\0", position)])
        self.assertEqual(strings, sorted(set(strings)))
        count, offset = sections["type_ids"]
        types = [struct.unpack_from("<I", data, offset + 4 * i)[0] for i in range(count)]
        self.assertEqual(types, sorted(set(types)))
        count, offset = sections["method_ids"]
        methods = [struct.unpack_from("<HHI", data, offset + 8 * i) for i in range(count)]
        self.assertEqual(methods, sorted(methods, key=lambda m: (m[0], m[2], m[1])))
        descriptors = [strings[t].decode() for t in types]
        self.assertIn("Landroid/view/CutoutSpecification$Parser;", descriptors)
        class_def = struct.unpack_from("<IIIIIIII", data, sections["class_defs"][1])
        self.assertEqual(descriptors[class_def[0]], "Landroid/kernarium/edgesprobe/ParserProbe;")
        self.assertEqual(descriptors[class_def[2]], "Ljava/lang/Object;")
        self.assertEqual(class_def[1], 1)
        offset = class_def[6]
        sizes = []
        for _ in range(4):
            value, offset = uleb128(data, offset)
            sizes.append(value)
        self.assertEqual(sizes, [0, 0, 1, 0])
        _, offset = uleb128(data, offset)
        access, offset = uleb128(data, offset)
        code, offset = uleb128(data, offset)
        self.assertEqual(access, 0x9)
        registers, ins, outs, tries, debug, size = struct.unpack_from("<HHHHII", data, code)
        self.assertEqual((registers, ins, outs, tries, debug), (14, 1, 4, 0, 0))
        units = list(struct.unpack_from(f"<{size}H", data, code + 16))
        position, starts, branches = 0, set(), []
        while position < len(units):
            starts.add(position)
            opcode = units[position] & 0xFF
            self.assertIn(opcode, self.WIDTHS, f"opcode {opcode:#x}")
            if opcode in (0x29, 0x35):
                offset_signed = units[position + 1] - 0x10000 if units[position + 1] & 0x8000 else units[position + 1]
                branches.append(position + offset_signed)
            position += self.WIDTHS[opcode]
        self.assertEqual(position, len(units))
        for target in branches:
            self.assertIn(target, starts)
        self.assertEqual(units[-1] & 0xFF, 0x0E)


if __name__ == "__main__":
    unittest.main()
