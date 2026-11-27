#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The GNSS listener runner without a guest.

run_android_gnss_listener.py boots a release with the test launcher whose ``interrupted:`` source takes an approximate
position back in the second buffer of one epoch, reads what the platform's listeners were given through the location
probe, and judges the row. This test runs everything of it that does not need the guest: the source's record parsed from
the lines the launcher writes (the same literals the source's unit test asserts), the judgement of that record on
records it must accept and on records that differ one way at a time (a cut that did not land is never a pass), the
judgement of the probe's result (the leak of an image without the fix, a listener given nothing after the cut), the
whole run against a scripted guest, and the names the runner shares with the probe application and the source.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest import mock

TESTS = Path(__file__).resolve().parents[2]
REPOSITORY = TESTS.parent
INTEGRATION = TESTS / "integration/android"
SCRIPT = INTEGRATION / "run_android_gnss_listener.py"
SPEC = importlib.util.spec_from_file_location("run_android_gnss_listener", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
runner = importlib.util.module_from_spec(SPEC)
# Dataclasses resolve their annotations through sys.modules.
sys.modules[SPEC.name] = runner
SPEC.loader.exec_module(runner)

PROBE = INTEGRATION / "location"
ACTIVITY = PROBE / "app/src/org/example/andarium/locationprobe/LocationActivity.java"
MANIFEST = PROBE / "app/AndroidManifest.xml"
SOURCE = REPOSITORY / "darwin/device/gnss/test_source.cpp"

ON_MS = 1_794_318_330_000


def lines_for(groups: list[str], on_ms: int = ON_MS, power_off: bool = True) -> list[str]:
    """The record the launcher writes for a session whose epochs answered as `groups` say: one string of f (fix) and w
    (withdrawn) per group, a second apart, the queries of a group three milliseconds apart."""
    lines = [f"GNSS test source: power on at {on_ms} ms"]
    number = 0
    for group, answers in enumerate(groups):
        for index, answer in enumerate(answers):
            at = on_ms + 1000 * (group + 1) + 3 * index
            gap = -1 if number == 0 else (1000 - 3 * (len(groups[group - 1]) - 1) if index == 0 else 3)
            lines.append(f"GNSS test source: query {number} group {group} index {index} at {at} ms gap {gap} ms: "
                         + ("withdrawn" if answer == "w" else "fix"))
            number += 1
    if power_off:
        lines.append(f"GNSS test source: power off at {on_ms + 1000 * (len(groups) + 1)} ms")
    return lines


#: What the real device does (tests/unit/gnss/gnss_interrupted_epoch_tests.cpp): the first epoch's queries are three or
#: four, every other epoch is a make and two buffers, and the cut epoch is those three with the second buffer withdrawn,
#: the new epoch made and the guest's next buffer.
GOOD = ["fff", "fff", "fff", "fff", "ffwff", "fff", "fff", "fff"]
CUT_WINDOW = (ON_MS - 500, ON_MS + 20_000)


def session_of(groups: list[str]) -> list:
    return runner.parse_record("\n".join(lines_for(groups)))


def cut_group_of(groups: list[str]) -> int:
    """The group the record cuts, or the default for a record that has no cut."""
    return next((number for number, answers in enumerate(groups) if "w" in answers), runner.DEFAULT_CUT_GROUP)


SECONDS = 14


def evidence_of(groups: list[str], window: tuple[int, int] = CUT_WINDOW, group: int | None = None,
                seconds: int = SECONDS):
    return runner.cut_evidence(session_of(groups), window, cut_group_of(groups) if group is None else group, seconds)


GOOD_RESULT = {
    "expect": "approximate", "run_id": "gnss", "passed": True, "fixes": 12, "nmea_sentences": 72,
    "nmea_altitude": False, "nmea_speed": False, "gga_qualities": ["6"], "min_accuracy": 5000.0,
    "nmea_sample": ["$GPGGA,...,6,..."],
}
#: An image whose policy hands an epoch with no fix to a listener as written: the cut epoch's GGA and RMC reach it.
LEAK_RESULT = {**GOOD_RESULT, "passed": False, "nmea_altitude": True, "nmea_speed": True, "nmea_sentences": 77}


class RecordTests(unittest.TestCase):
    def test_the_lines_the_source_writes_parse(self) -> None:
        # The literals of tests/unit/gnss/test_source_tests.cpp, line for line.
        text = "\n".join([
            "GNSS test source: power on at 1794318330000 ms",
            "GNSS test source: query 0 group 0 index 0 at 1794318331000 ms gap -1 ms: fix",
            "GNSS test source: query 7 group 2 index 1 at 1794318331000 ms gap 4 ms: fix",
            "GNSS test source: query 9 group 4 index 2 at 1794318335006 ms gap 3 ms: withdrawn",
            "GNSS test source: power off at 1794318340000 ms",
        ])
        sessions = runner.parse_record(text)
        self.assertEqual(len(sessions), 1)
        self.assertEqual(sessions[0].on_ms, 1794318330000)
        self.assertEqual(sessions[0].off_ms, 1794318340000)
        self.assertEqual([(q.number, q.group, q.index, q.gap_ms, q.withdrawn) for q in sessions[0].queries],
                         [(0, 0, 0, -1, False), (7, 2, 1, 4, False), (9, 4, 2, 3, True)])

    def test_the_source_writes_the_lines_the_runner_reads(self) -> None:
        text = SOURCE.read_text()
        for fragment in ('"GNSS test source: query "', '" group "', '" index "', '" ms gap "', '" ms: "',
                         '"withdrawn"', '"fix"', '"GNSS test source: power "', '" at "', '"interrupted:"'):
            self.assertIn(fragment, text)

    def test_other_lines_are_not_read(self) -> None:
        text = "\n".join([
            "GNSS test source: query 3 group 1 index 0 at 5 ms gap 1000 ms: fix",  # before any power-on
            "[    1.234567] some kernel line",
            "GNSS test source: power on at 100 ms",
            "uml: launcher noise",
            "GNSS test source: query 0 group 0 index 0 at 200 ms gap -1 ms: fix",
            "GNSS test source: power off at 300 ms",
            "GNSS test source: query 1 group 0 index 1 at 301 ms gap 1 ms: fix",  # after the power-off
            "GNSS test source: power on at 400 ms",
            "  GNSS test source: query 0 group 0 index 0 at 500 ms gap -1 ms: withdrawn  ",
        ])
        sessions = runner.parse_record(text)
        self.assertEqual([len(session.queries) for session in sessions], [1, 1])
        self.assertTrue(sessions[1].queries[0].withdrawn)
        self.assertIsNone(sessions[1].off_ms)


class CutEvidenceTests(unittest.TestCase):
    def reject(self, groups: list[str], message: str, window: tuple[int, int] = CUT_WINDOW,
               group: int | None = None, seconds: int = SECONDS) -> None:
        with self.assertRaises(runner.NoCut) as caught:
            evidence_of(groups, window, group, seconds)
        self.assertIn(message, str(caught.exception))

    def test_the_cut_the_device_makes_is_accepted(self) -> None:
        evidence = evidence_of(GOOD)
        self.assertEqual((evidence.withdrawn.group, evidence.withdrawn.index, evidence.before, evidence.cut_queries,
                          evidence.after), (4, 2, 3, 5, 3))
        self.assertIn("withdraw the fix at query 14", evidence.describe())

    def test_the_first_epoch_may_hold_a_fourth_query(self) -> None:
        self.assertEqual(evidence_of(["ffff"] + GOOD[1:]).withdrawn.group, 4)

    def test_no_withdrawn_query_is_no_cut(self) -> None:
        self.reject(["fff"] * 8, "no withdrawn query in the receiver's last power session")
        with self.assertRaises(runner.NoCut):
            runner.cut_evidence([], CUT_WINDOW, 4, SECONDS)

    def test_a_cut_outside_the_probes_window_is_no_cut(self) -> None:
        self.reject(GOOD, "not powered on in the probe's window", (ON_MS + 60_000, ON_MS + 70_000))
        self.reject(GOOD, "not powered on in the probe's window", (ON_MS - 60_000, ON_MS - 1))

    def test_a_cut_in_another_group_than_the_source_was_given_is_no_cut(self) -> None:
        self.reject(GOOD, "not the group 3 the source was given", group=3)
        self.assertEqual(evidence_of(GOOD, group=4).withdrawn.group, 4)

    def test_a_cut_that_is_not_the_second_buffer_is_no_cut(self) -> None:
        self.reject(["fff", "fff", "fff", "fff", "fwfff", "fff"], "not the third")
        self.reject(["fff", "fff", "fff", "fff", "fffwff", "fff"], "not the third")

    def test_a_cut_group_of_another_shape_is_no_cut(self) -> None:
        for answers in ("ffwfff", "ffw", "ffwf", "ffwffff"):
            self.reject(["fff", "fff", "fff", "fff", answers, "fff", "fff"], "the cut group answered")

    def test_an_epoch_split_or_grown_before_the_cut_is_no_cut(self) -> None:
        # A stall between two buffers makes two groups of one epoch; a wake adds a query.
        self.reject(["fff", "fff", "ff", "f", "fff", "ffwff", "fff", "fff"], "before the cut holds 2 queries")
        self.reject(["fff", "fff", "ffff", "fff", "ffwff", "fff", "fff"], "before the cut holds 4 queries")

    def test_a_cut_in_the_first_epoch_is_no_cut(self) -> None:
        self.reject(["ffwff", "fff", "fff", "fff"], "the cut is in group 0")
        self.reject(["fff", "ffwff", "fff", "fff"], "the cut is in group 1")

    def test_no_complete_epoch_after_the_cut_is_no_cut(self) -> None:
        self.reject(["fff", "fff", "fff", "fff", "ffwff"], "the group after the cut holds 0 queries")
        self.reject(["fff", "fff", "fff", "fff", "ffwff", "ff"], "the group after the cut holds 2 queries")

    def test_two_withdrawals_in_a_session_are_no_cut(self) -> None:
        self.reject(["fff", "fff", "fff", "fff", "ffwff", "ffw"], "withdrew the position 2 times")

    def test_a_record_the_source_did_not_write_is_no_cut(self) -> None:
        lines = lines_for(GOOD)
        # A jump in the numbering.
        broken = [line.replace("query 5 ", "query 6 ") for line in lines]
        with self.assertRaises(runner.NoCut):
            runner.cut_evidence(runner.parse_record("\n".join(broken)), CUT_WINDOW, 4, SECONDS)
        # A gap of a whole epoch within a group.
        broken = [re.sub(r"(group 2 index 1 at \d+ ms gap )3( ms)", r"\g<1>900\2", line) for line in lines]
        with self.assertRaises(runner.NoCut):
            runner.cut_evidence(runner.parse_record("\n".join(broken)), CUT_WINDOW, 4, SECONDS)

    def test_the_probes_restarts_leave_the_last_session_to_be_judged(self) -> None:
        # What the first guest run showed: the probe's activity began three times, and each begin ended the receiver's
        # session and started another. The result is of the last; the first two had a cut or none and do not count.
        first = lines_for(["ffff", "fff", "fff", "fff", "ffwff", "fff", "fff", "fff"], ON_MS - 14_000)
        second = lines_for(["ffff"], ON_MS - 5_000)
        evidence = runner.cut_evidence(runner.parse_record("\n".join(first + second + lines_for(GOOD))),
                                       (ON_MS - 20_000, ON_MS + 20_000), 4, SECONDS)
        self.assertEqual((evidence.withdrawn.group, evidence.earlier), (4, 2))
        self.assertIn("2 earlier ones", evidence.describe())

    def test_a_cut_that_only_an_earlier_session_had_is_no_cut(self) -> None:
        # The probe heard the last session only: a cut in an earlier one proves nothing about what it was given.
        text = "\n".join(lines_for(GOOD, ON_MS - 14_000) + lines_for(["fff"] * 8))
        with self.assertRaises(runner.NoCut) as caught:
            runner.cut_evidence(runner.parse_record(text), (ON_MS - 20_000, ON_MS + 20_000), 4, SECONDS)
        self.assertIn("1 earlier sessions in the window", str(caught.exception))

    def test_a_session_that_began_before_the_probes_listeners_is_no_cut(self) -> None:
        # Longer than the probe listens (plus the moment the receiver takes to power on): the cut may have been
        # before the probe's last begin.
        self.reject(GOOD + ["fff"] * 8, "began before the probe's last listeners")
        self.assertEqual(evidence_of(GOOD, seconds=7).withdrawn.group, 4)
        self.reject(GOOD, "began before the probe's last listeners", seconds=6)

    def test_a_session_that_has_not_ended_is_no_cut(self) -> None:
        sessions = runner.parse_record("\n".join(lines_for(GOOD, power_off=False)))
        with self.assertRaises(runner.NoCut) as caught:
            runner.cut_evidence(sessions, CUT_WINDOW, 4, SECONDS)
        self.assertIn("had not ended", str(caught.exception))


class ResultTests(unittest.TestCase):
    CUT = 4

    def problems(self, result: dict) -> list[str]:
        return runner.listener_problems(result, self.CUT)

    def test_a_listener_given_the_epochs_after_the_cut_and_nothing_of_it_is_accepted(self) -> None:
        self.assertEqual(self.problems(GOOD_RESULT), [])

    def test_the_leak_of_an_image_without_the_fix_is_named_first(self) -> None:
        problems = self.problems(LEAK_RESULT)
        self.assertTrue(problems[0].startswith("LEAK"))
        self.assertIn("nmea_altitude=True", problems[0])
        self.assertIn("nmea_speed=True", problems[0])
        for flag in ("nmea_altitude", "nmea_speed"):
            self.assertTrue(self.problems({**GOOD_RESULT, flag: True})[0].startswith("LEAK"))

    def test_a_probe_that_did_not_pass_is_a_problem(self) -> None:
        self.assertTrue(any("did not pass" in problem for problem in self.problems({**GOOD_RESULT, "passed": False})))
        self.assertTrue(any("expectation" in problem for problem in self.problems({**GOOD_RESULT, "expect": "fine"})))

    def test_a_listener_given_nothing_after_the_cut_is_a_problem(self) -> None:
        self.assertTrue(any("no location arrived" in p for p in self.problems({**GOOD_RESULT, "fixes": self.CUT})))
        self.assertTrue(any("no location arrived" in p for p in self.problems({**GOOD_RESULT, "fixes": None})))
        self.assertTrue(any("no sentences arrived" in p
                            for p in self.problems({**GOOD_RESULT, "nmea_sentences": 6 * self.CUT})))
        self.assertTrue(any("no sentences arrived" in p
                            for p in self.problems({**GOOD_RESULT, "nmea_sentences": "many"})))
        self.assertEqual(self.problems({**GOOD_RESULT, "fixes": self.CUT + 1, "nmea_sentences": 6 * self.CUT + 1}), [])

    def test_a_result_that_is_not_this_runs_is_refused(self) -> None:
        self.assertEqual(runner.parse_result(json.dumps(GOOD_RESULT), "gnss")["fixes"], 12)
        for text in ("", "not json", "[]", json.dumps({**GOOD_RESULT, "run_id": "other"})):
            with self.assertRaises(runner.Failure):
                runner.parse_result(text, "gnss")

    def test_a_missing_cut_fails_whatever_the_probe_says(self) -> None:
        passed, problems = runner.judge(None, "the host never took the position back", GOOD_RESULT, self.CUT)
        self.assertFalse(passed)
        self.assertEqual(problems, ["NO CUT: the host never took the position back"])
        passed, problems = runner.judge(None, "gone", LEAK_RESULT, self.CUT)
        self.assertFalse(passed)
        self.assertEqual(problems[0], "NO CUT: gone")
        self.assertTrue(problems[1].startswith("LEAK"))
        self.assertEqual(runner.judge(evidence_of(GOOD), None, GOOD_RESULT, self.CUT), (True, []))
        passed, problems = runner.judge(evidence_of(GOOD), None, LEAK_RESULT, self.CUT)
        self.assertFalse(passed)
        self.assertTrue(problems[0].startswith("LEAK"))


class FakeProcess:
    def poll(self):
        return None


class RunTests(unittest.TestCase):
    """The whole run against a scripted guest: the record is the launcher log, the probe's answer is canned."""

    def setUp(self) -> None:
        # The wait for the receiver's power-off is not the test's to take.
        patcher = mock.patch.object(runner, "CLOSE_WAIT_SECONDS", 0.2)
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_main(self, groups: list[str] | None, result: dict, window=CUT_WINDOW, extra=(), power_off=True):
        with tempfile.TemporaryDirectory() as directory:
            apk = Path(directory) / "probe.apk"
            apk.write_bytes(b"apk")

            def start(options, adb, private):
                log = private / "launcher.log"
                log.write_text("launcher banner\n"
                               + ("\n".join(lines_for(groups, power_off=power_off)) + "\n" if groups else ""))
                return runner.Guest(adb, "127.0.0.1:1", FakeProcess(), log)

            out, err = io.StringIO(), io.StringIO()
            with mock.patch.object(runner, "start_guest", side_effect=start) as started, \
                    mock.patch.object(runner, "prepare_probe") as prepared, \
                    mock.patch.object(runner, "run_probe", return_value=(result, window)) as probed, \
                    mock.patch.object(runner, "probe_lifecycle", return_value=["1795783063.1 wm_create_activity"]), \
                    mock.patch.object(runner.boot_android, "disconnect_adb") as disconnected, \
                    mock.patch.object(runner.boot_android, "stop_guest") as stopped, \
                    contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                status = runner.main(["--emulator", "launcher", "--probe-apk", str(apk), *extra])
            # Whatever the answer, the guest is booted, probed and stopped once: nothing retries.
            self.assertEqual((started.call_count, prepared.call_count, probed.call_count), (1, 1, 1))
            self.assertEqual((disconnected.call_count, stopped.call_count), (1, 1))
            return status, out.getvalue(), err.getvalue()

    def test_a_cut_that_landed_and_a_clean_listener_passes(self) -> None:
        status, out, _ = self.run_main(GOOD, GOOD_RESULT)
        self.assertEqual(status, 0)
        self.assertIn("cut: the receiver's last power session", out)
        self.assertIn("PASS:", out)
        self.assertNotIn("FAIL", out)

    def test_the_leak_of_an_image_without_the_fix_fails_with_the_probes_own_lines(self) -> None:
        status, out, _ = self.run_main(GOOD, LEAK_RESULT)
        self.assertEqual(status, 1)
        self.assertIn('"nmea_altitude": true', out)
        self.assertIn('"nmea_speed": true', out)
        self.assertIn("FAIL: LEAK", out)
        self.assertNotIn("PASS", out)
        # The cut did land, so the leak is the only failure.
        self.assertEqual(out.count("FAIL:"), 2)  # the leak and the probe's own "did not pass"
        self.assertIn("cut: the receiver's last power session", out)

    def test_a_clean_listener_without_a_record_of_the_cut_is_never_a_pass(self) -> None:
        for groups in (None, ["fff"] * 8, ["fff", "fff", "fff", "fff", "ffwfff", "fff"]):
            status, out, _ = self.run_main(groups, GOOD_RESULT)
            self.assertEqual(status, 1, groups)
            self.assertIn("FAIL: NO CUT", out)
            self.assertNotIn("PASS", out)

    def test_a_session_still_open_when_the_record_is_read_is_never_a_pass(self) -> None:
        status, out, _ = self.run_main(GOOD, GOOD_RESULT, power_off=False)
        self.assertEqual(status, 1)
        self.assertIn("FAIL: NO CUT: the receiver's last power session had not ended", out)

    def test_the_probes_lifecycle_events_are_listed_for_the_reader_only(self) -> None:
        events = "\n".join([
            f"1795783062.100  500  500 I wm_create_activity: [0,1,2,3,{runner.PACKAGE}/.LocationActivity,x]",
            "1795783062.200  500  500 I wm_create_activity: [0,1,2,3,com.example.other/.Main,x]",
            f"1795783071.100  500  500 I wm_relaunch_activity: [0,1,2,3,{runner.PACKAGE}/.LocationActivity,x]",
            f"1795783071.300  500  500 I am_proc_start: [0,1,2,{runner.PACKAGE},x]",
        ])
        guest = runner.Guest("adb", "127.0.0.1:1", FakeProcess(), Path("log"))
        done = mock.Mock(stdout=events, returncode=0)
        with mock.patch.object(guest, "adb_run", return_value=done):
            lines = runner.probe_lifecycle(guest)
        self.assertEqual(len(lines), 2)
        self.assertIn("wm_relaunch_activity", lines[1])
        with mock.patch.object(guest, "adb_run", side_effect=runner.subprocess.TimeoutExpired("adb", 30)):
            self.assertEqual(runner.probe_lifecycle(guest), [])

    def test_the_record_is_read_again_until_the_session_has_ended(self) -> None:
        # The probe's removal of its listeners reaches the host a moment after the result is written.
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "launcher.log"
            log.write_text("\n".join(lines_for(GOOD, power_off=False)) + "\n")
            guest = runner.Guest("adb", "127.0.0.1:1", FakeProcess(), log)
            reads = []
            real = Path.read_text

            def read_text(path, *args, **kwargs):
                text = real(path, *args, **kwargs)
                if path == log:
                    reads.append(len(text))
                    if len(reads) == 2:
                        log.write_text(text + f"GNSS test source: power off at {ON_MS + 10_000} ms\n")
                return text

            with mock.patch.object(Path, "read_text", read_text), mock.patch.object(runner.time, "sleep"):
                sessions = runner.read_record(guest, ON_MS - 1)
            self.assertEqual(len(reads), 3)
            self.assertEqual(sessions[-1].off_ms, ON_MS + 10_000)

    def test_a_cut_outside_the_probes_window_is_never_a_pass(self) -> None:
        status, out, _ = self.run_main(GOOD, GOOD_RESULT, window=(ON_MS + 100_000, ON_MS + 120_000))
        self.assertEqual(status, 1)
        self.assertIn("FAIL: NO CUT", out)

    def test_the_cut_group_is_passed_to_the_source_and_to_the_judgement(self) -> None:
        self.assertEqual(runner.location_argument(4), "--location=interrupted:35.6895,139.6917,40,2,90,4")
        self.assertEqual(runner.location_argument(7), "--location=interrupted:35.6895,139.6917,40,2,90,7")
        late = ["fff"] * 6 + ["ffwff", "fff", "fff", "fff"]
        status, out, _ = self.run_main(late, GOOD_RESULT, extra=["--cut-group", "6", "--seconds", "14"])
        self.assertEqual(status, 0, out)
        # A source that cut elsewhere than it was asked to is no cut.
        status, out, _ = self.run_main(late, GOOD_RESULT)
        self.assertEqual(status, 1)
        self.assertIn("not the group 4 the source was given", out)


class ArgumentTests(unittest.TestCase):
    def main_with(self, *arguments: str) -> tuple[int, str]:
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            return runner.main(list(arguments)), err.getvalue()

    def test_the_probe_is_required(self) -> None:
        status, message = self.main_with("--emulator", "launcher")
        self.assertEqual(status, 2)
        self.assertIn("--probe-apk", message)
        status, _ = self.main_with("--emulator", "launcher", "--probe-apk", "/nonexistent/probe.apk")
        self.assertEqual(status, 2)

    def test_a_run_that_cannot_contain_the_cut_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            apk = Path(directory) / "probe.apk"
            apk.write_bytes(b"apk")
            for extra in (["--cut-group", "1"], ["--cut-group", "10", "--seconds", "12"], ["--cpus", "0"]):
                status, _ = self.main_with("--emulator", "launcher", "--probe-apk", str(apk), *extra)
                self.assertEqual(status, 2, extra)


class ContractTests(unittest.TestCase):
    """The names the runner shares with the probe application and the source."""

    def test_the_probe_is_the_one_the_runner_starts(self) -> None:
        manifest = MANIFEST.read_text()
        self.assertIn(f'package="{runner.PACKAGE}"', manifest)
        activity = ACTIVITY.read_text()
        self.assertIn("class LocationActivity", activity)
        self.assertEqual(runner.ACTIVITY, f"{runner.PACKAGE}/.LocationActivity")
        for permission in runner.PERMISSIONS:
            self.assertIn(permission, manifest)

    def test_the_extras_and_the_result_fields_exist_in_the_probe(self) -> None:
        activity = ACTIVITY.read_text()
        for extra in ("expect", "lat", "lon", "seconds", "run_id"):
            self.assertIn(f'"{extra}"', activity)
        for field in ("run_id", "expect", "passed", "fixes", "nmea_sentences", "nmea_altitude", "nmea_speed",
                      "nmea_sample", "min_accuracy", "gga_qualities"):
            self.assertIn(f'.put("{field}"', activity)

    def test_the_fix_the_source_is_given_is_the_one_the_probe_expects(self) -> None:
        argument = runner.location_argument(runner.DEFAULT_CUT_GROUP)
        fields = argument.removeprefix("--location=interrupted:").split(",")
        self.assertEqual([float(field) for field in fields[:5]],
                         [runner.LATITUDE, runner.LONGITUDE, runner.ALTITUDE, runner.SPEED, runner.COURSE])
        self.assertEqual(int(fields[5]), runner.DEFAULT_CUT_GROUP)
        self.assertGreater(runner.ALTITUDE, 0)
        self.assertGreater(runner.SPEED, 0)

    def test_the_gap_that_separates_epochs_is_the_sources(self) -> None:
        header = (REPOSITORY / "darwin/device/gnss/test_source.hpp").read_text()
        self.assertIn(f"groupGapNs = {runner.GROUP_GAP_MS}'000'000", header)
        self.assertIn(f"defaultCutGroup = {runner.DEFAULT_CUT_GROUP}", header)


if __name__ == "__main__":
    unittest.main()
