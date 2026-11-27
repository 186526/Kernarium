#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Qualify that an NMEA listener gets nothing of an epoch the host took its position back from half way.

The guest's GNSS HAL (android/lineage-24/overlay/gnss) reads the host receiver's epochs in the driver's 256-byte
buffers. When the host withdraws a position after the guest took the front of an epoch, the device closes that epoch
with a no-fix sentence, and the HAL's parser holds the sentences it took, an approximate fix's altitude, speed and
course among them, as an epoch with no fix. The listener policy (location_policy.hpp, listener_sentences) must give a
listener nothing of such an epoch; before commit 0aa68257 it passed it as written.

The guest boots with the macOS test launcher uml-darwin-android17-gnss-test, whose ``--location=interrupted:`` source
(darwin/device/gnss/test_source.hpp) reports an approximate fix with an altitude, a speed and a course, as iOS gives one,
and withdraws it once, on the second buffer's query of one epoch. The platform's own listeners are read through the probe
application (tests/integration/android/location, --probe-apk), which judges what a listener of the precise permission
gets of an approximate fix: no altitude and no speed in a sentence. The probe holds a location, status and NMEA listener
for ``--seconds`` seconds, across the cut. It must pass its ``approximate`` expectation, have seen no altitude and no speed
in any sentence, and have been given the epochs after the cut: more fixes and sentences than the epochs before it could
have made. An image whose policy passes the withdrawn epoch as written fails with the leak: that is the control, the
accepted r29 image.

The row passes only with the source's own record of the cut in that run (a pure judgement, cut_evidence): the query that
withdrew was the third of its epoch, the groups of queries before it were each an epoch of three, the cut group holds the
withdrawn query and the device's immediate new epoch, and a complete epoch follows. A run in which the cut did not land
that way fails, whatever the probe says; it is never a pass and never retried. The probe's totals cannot show that the
guest received the torn epoch (a lost epoch and a withheld one both give the listener nothing), so the record is the
evidence, and the leak of an image without the fix is the proof that the same cut reaches the guest.

Every wait has a deadline, the guest is stopped through its own process on any exit, and it is reached through the
shared adb server, always named with ``-s``. The runner is opt-in: it needs the test launcher, an installed release and
the probe's APK.
usage: run_android_gnss_listener.py --emulator uml-darwin-android17-gnss-test --release DIR --probe-apk AndariumLocationProbe.apk
"""

from __future__ import annotations
# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import importlib.util
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field

HERE = pathlib.Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
sys.path.insert(0, str(REPOSITORY / "tests" / "integration" / "support"))
import slot_ports  # noqa: E402

SPEC = importlib.util.spec_from_file_location("boot_android", REPOSITORY / "tools" / "boot_android.py")
assert SPEC is not None and SPEC.loader is not None
boot_android = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(boot_android)

DEFAULT_ADB_PORT = 5591
COMMAND_SECONDS = 120
RESULT_SLACK_SECONDS = 60
PACKAGE = "org.example.andarium.locationprobe"
ACTIVITY = f"{PACKAGE}/.LocationActivity"
PERMISSIONS = ("android.permission.ACCESS_COARSE_LOCATION", "android.permission.ACCESS_FINE_LOCATION")
# The position the host reports and the probe expects it near, and what the source adds to it.
LATITUDE, LONGITUDE, ALTITUDE, SPEED, COURSE = 35.6895, 139.6917, 40, 2, 90
DEFAULT_CUT_GROUP = 4
#: The probe spans the cut (the fifth epoch, about four seconds in) and the epochs after it.
DEFAULT_SECONDS = 14
#: A normal approximate epoch gives a listener its six sentences.
EPOCH_SENTENCES = 6
#: Two queries of one epoch are closer than this, and two epochs a second apart (test_source.hpp groupGapNs).
GROUP_GAP_MS = 500
#: A power session starts a little after the probe's listeners do, never before them.
SESSION_SLACK_MS = 2000
#: The receiver's power-off follows the probe's last listener's removal by a moment.
CLOSE_WAIT_SECONDS = 20

QUERY = re.compile(r"^GNSS test source: query (\d+) group (\d+) index (\d+) at (\d+) ms gap (-?\d+) ms: (fix|withdrawn)$")
POWER = re.compile(r"^GNSS test source: power (on|off) at (\d+) ms$")


class Failure(RuntimeError):
    pass


class NoCut(Failure):
    """The source's record does not show the cut landed as the row needs: nothing is judged from the probe."""


# ---- The source's record.

@dataclass(frozen=True)
class Query:
    number: int
    group: int
    index: int
    utc_ms: int
    gap_ms: int
    withdrawn: bool


@dataclass
class Session:
    """What the source recorded between a power-on and the next power-off."""
    on_ms: int
    queries: list[Query] = field(default_factory=list)
    off_ms: int | None = None


def parse_record(text: str) -> list[Session]:
    """The sessions of the launcher's log, in order. Lines that are not the source's are not read."""
    sessions: list[Session] = []
    for line in text.splitlines():
        line = line.strip()
        power = POWER.match(line)
        if power:
            if power[1] == "on":
                sessions.append(Session(int(power[2])))
            elif sessions and sessions[-1].off_ms is None:
                sessions[-1].off_ms = int(power[2])
            continue
        query = QUERY.match(line)
        if query and sessions and sessions[-1].off_ms is None:
            number, group, index, utc, gap = (int(query[position]) for position in range(1, 6))
            sessions[-1].queries.append(Query(number, group, index, utc, gap, query[6] == "withdrawn"))
    return sessions


def groups_of(session: Session) -> dict[int, list[Query]]:
    """The session's queries by group, each group's in order. A record whose numbers, groups and indexes do not follow
    from one another, or whose gaps do not say where a group begins, was not written by the source: NoCut."""
    groups: dict[int, list[Query]] = {}
    previous: Query | None = None
    for query in session.queries:
        if previous is None:
            expected = (0, 0, 0)
        elif query.gap_ms >= GROUP_GAP_MS:
            expected = (previous.number + 1, previous.group + 1, 0)
        else:
            expected = (previous.number + 1, previous.group, previous.index + 1)
        if (query.number, query.group, query.index) != expected or (previous is None) != (query.gap_ms < 0):
            raise NoCut(f"the record is not the source's: query {query.number} is group {query.group} index "
                        f"{query.index} after {previous}")
        groups.setdefault(query.group, []).append(query)
        previous = query
    return groups


@dataclass(frozen=True)
class Evidence:
    on_ms: int
    duration_ms: int
    earlier: int
    withdrawn: Query
    before: int
    cut_queries: int
    after: int

    def describe(self) -> str:
        return (f"the receiver's last power session ({self.duration_ms} ms; {self.earlier} earlier ones of the probe's "
                f"restarts are not the result's) had the source withdraw the fix at query {self.withdrawn.number} (group "
                f"{self.withdrawn.group}, index {self.withdrawn.index}, {self.withdrawn.utc_ms - self.on_ms} ms after "
                f"the power-on); the {self.before} groups before it hold three queries each, its own {self.cut_queries} "
                f"(fix, fix, withdrawn, then the device's new epoch made and its last buffer), and the next group "
                f"{self.after}")


def cut_evidence(sessions: list[Session], window_ms: tuple[int, int], cut_group: int, seconds: int) -> Evidence:
    """The record of the cut in the session the probe's result is of, or NoCut with what is missing. `window_ms` is
    the host's time between the probe's launch and its result, `cut_group` the group the source was asked to cut and
    `seconds` how long the probe listens.

    The probe begins again whenever its activity is created again, and each begin ends the receiver's session and starts
    another one, so the window can hold several sessions; only the last one's listeners made the result (the probe
    resets its counts at each begin), and it must have lasted no longer than the probe listens, or it began before the
    probe's last begin and part of what the record shows was not heard. The device asks the source once to make an epoch
    and once for each of its buffers, so the third query of an epoch of three, in a run of epochs of three, is the second
    buffer's: the cut that leaves the guest the front of an approximate epoch and the no-fix sentence that closes it. The
    device then makes the next epoch (a fourth query, which it answers) and serves its first buffer unasked, so the
    queries of the cut group are fix, fix, withdrawn, fix and fix: the new epoch's make and the guest's next buffer."""
    inside = [session for session in sessions if window_ms[0] <= session.on_ms <= window_ms[1]]
    if not inside:
        raise NoCut("the receiver was not powered on in the probe's window")
    session = inside[-1]
    if session.off_ms is None:
        raise NoCut("the receiver's last power session had not ended when the record was read")
    duration = session.off_ms - session.on_ms
    if duration > seconds * 1000 + SESSION_SLACK_MS:
        raise NoCut(f"the receiver's last power session lasted {duration} ms, longer than the probe's {seconds} s: it "
                    "began before the probe's last listeners and part of it was not heard")
    if not any(query.withdrawn for query in session.queries):
        raise NoCut("the record has no withdrawn query in the receiver's last power session: the host never took the "
                    f"position back in what the probe heard ({len(inside) - 1} earlier sessions in the window)")
    withdrawn = [query for query in session.queries if query.withdrawn]
    if len(withdrawn) != 1:
        raise NoCut(f"the session withdrew the position {len(withdrawn)} times")
    cut = withdrawn[0]
    if cut.index != 2:
        raise NoCut(f"the withdrawn query is index {cut.index} of group {cut.group}, not the third (the second buffer's)")
    if cut.group != cut_group:
        raise NoCut(f"the withdrawn query is in group {cut.group}, not the group {cut_group} the source was given")
    groups = groups_of(session)
    if cut.group < 2:
        raise NoCut(f"the cut is in group {cut.group}: no run of epochs of three queries came before it")
    for number in range(1, cut.group):
        queries = groups.get(number, [])
        if len(queries) != 3 or any(query.withdrawn for query in queries):
            raise NoCut(f"group {number} before the cut holds {len(queries)} queries, not an epoch's three "
                        "(make, buffer 1, buffer 2): the structure the cut depends on is not shown")
    if any(query.withdrawn for query in groups.get(0, [])):
        raise NoCut("the position was withdrawn in the first epoch")
    answers = [("withdrawn" if query.withdrawn else "fix") for query in groups[cut.group]]
    if answers != ["fix", "fix", "withdrawn", "fix", "fix"]:
        raise NoCut(f"the cut group answered {answers}, not fix, fix, withdrawn, then the device's new epoch "
                    "(made, and its second buffer asked)")
    following = groups.get(cut.group + 1, [])
    if len(following) != 3 or any(query.withdrawn for query in following):
        raise NoCut(f"the group after the cut holds {len(following)} queries, not the three of a complete epoch")
    return Evidence(session.on_ms, duration, len(inside) - 1, cut, cut.group - 1, len(groups[cut.group]),
                    len(following))


# ---- What the probe says.

def parse_result(text: str, run_id: str) -> dict:
    """The probe's result of a run, or a Failure for text that is not one."""
    try:
        result = json.loads(text)
    except ValueError as error:
        raise Failure(f"run {run_id}: the probe wrote no result: {text[:200]!r}") from error
    if not isinstance(result, dict) or result.get("run_id") != run_id:
        raise Failure(f"run {run_id}: the result is not this run's: {text[:200]!r}")
    return result


def listener_problems(result: dict, cut_group: int) -> list[str]:
    """What is wrong in the probe's result, the leak first. The expectation is `approximate`: an application that holds
    the precise permission gets a wide circle, and in the sentences no altitude and no speed. The epochs before the cut
    are `cut_group` (the first is group 0) and the cut one gives a listener nothing, so a listener that was given more
    fixes and more sentences than they could make was given an epoch after the cut."""
    problems = []
    if result.get("nmea_altitude") or result.get("nmea_speed"):
        problems.append(f"LEAK: an NMEA listener was given what the host's approximate fix carried "
                        f"(nmea_altitude={result.get('nmea_altitude')}, nmea_speed={result.get('nmea_speed')}, "
                        f"sentences={result.get('nmea_sentences')}, sample={result.get('nmea_sample')})")
    if result.get("expect") != "approximate":
        problems.append(f"the probe judged the expectation {result.get('expect')!r}, not approximate")
    if not result.get("passed"):
        problems.append("the probe did not pass its approximate expectation: "
                        + json.dumps({key: result.get(key) for key in (
                            "fixes", "min_accuracy", "max_distance_m", "altitude", "speed", "bearing", "only_gps",
                            "gnss_denied", "nmea_denied", "gga_qualities", "nmea_sentences")}))
    fixes, sentences = result.get("fixes"), result.get("nmea_sentences")
    if not isinstance(fixes, int) or fixes <= cut_group:
        problems.append(f"no location arrived after the cut: {fixes} fixes, and {cut_group} epochs came before it")
    if not isinstance(sentences, int) or sentences <= EPOCH_SENTENCES * cut_group:
        problems.append(f"no sentences arrived after the cut: {sentences}, and {cut_group} epochs of "
                        f"{EPOCH_SENTENCES} came before it")
    return problems


def judge(evidence: Evidence | None, no_cut: str | None, result: dict, cut_group: int) -> tuple[bool, list[str]]:
    """(passed, the lines that say why not). Missing evidence of the cut fails the row whatever the probe says."""
    problems = listener_problems(result, cut_group)
    if evidence is None:
        problems.insert(0, f"NO CUT: {no_cut}")
    return not problems, problems


# ---- The guest.

class Guest:
    def __init__(self, adb: str, serial: str, process: subprocess.Popen, log: pathlib.Path) -> None:
        self.adb = adb
        self.serial = serial
        self.process = process
        self.log = log

    def adb_run(self, *arguments: str, timeout: float = COMMAND_SECONDS) -> subprocess.CompletedProcess:
        return subprocess.run([self.adb, "-s", self.serial, *arguments], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, timeout=timeout, check=False)

    def shell(self, command: str, timeout: float = COMMAND_SECONDS) -> str:
        result = self.adb_run("shell", command, timeout=timeout)
        if result.returncode != 0:
            raise Failure(f"'{command}' exited {result.returncode}: {result.stdout.strip()[-500:]}")
        return result.stdout

    def alive(self) -> None:
        if self.process.poll() is not None:
            raise Failure(f"the guest exited with status {self.process.returncode}:\n"
                          + self.log.read_text(errors="replace")[-3000:])


def location_argument(cut_group: int) -> str:
    return f"--location=interrupted:{LATITUDE},{LONGITUDE},{ALTITUDE},{SPEED},{COURSE},{cut_group}"


def start_guest(options: argparse.Namespace, adb: str, private: pathlib.Path) -> Guest:
    """Boots the release on a fresh data disk with the test launcher and the interrupted source. The launcher is this
    function's until it returns the guest: a failure or an interrupt before it stops the launcher."""
    instance = options.instance or private / "instance"
    boot_options = boot_android.parse_arguments([
        *(["--release", str(options.release)] if options.release else []),
        "--emulator", str(options.emulator),
        "--instance", str(instance),
        "--adb-port", str(options.adb_port),
        "--cpus", str(options.cpus),
        "--memory", options.memory,
        "--display", "offscreen",
        "--audio-output", "null",
        "--engine", "gadgets",
    ])
    emulator = boot_android.resolve_executable(boot_options.emulator)
    release = boot_android.release_path(boot_options.release)
    identity = boot_android.android_instance.read_release(release)
    decision = boot_android.plan_start(boot_options, identity, instance)
    boot_android.android_instance.apply(instance, identity, decision)
    command = [
        *boot_android.emulator_command(
            boot_options, release, instance / boot_android.android_instance.DATA_DISK, emulator,
            boot_android.data_capacity(boot_options, identity)),
        location_argument(options.cut_group),
    ]
    log = private / "launcher.log"
    with log.open("wb") as stream:
        process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=stream, stderr=stream,
                                   start_new_session=True, env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"})
    serial = f"127.0.0.1:{options.adb_port}"
    try:
        guest = Guest(adb, serial, process, log)
        boot_android.wait_for_adb(adb, serial, process, options.boot_timeout)
        if not boot_android.wait_for_boot_completed(adb, serial, process, options.boot_timeout):
            raise Failure("Android did not reach sys.boot_completed")
        boot_android.android_instance.booted(instance, identity)
        if not options.instance:
            boot_android.provision_guest(adb, serial)
    except BaseException:
        boot_android.disconnect_adb(adb, serial)
        boot_android.stop_guest(process)
        raise
    return guest


def prepare_probe(guest: Guest, apk: pathlib.Path) -> None:
    """Installs the probe, grants it the precise permission and makes the screen ready."""
    result = guest.adb_run("install", "-r", str(apk))
    if result.returncode != 0 or "Success" not in result.stdout:
        raise Failure(f"installing the probe failed: {result.stdout.strip()[-300:]}")
    for permission in PERMISSIONS:
        guest.shell(f"pm grant {PACKAGE} {permission}")
    guest.adb_run("shell", "cmd location set-location-enabled true")
    guest.adb_run("shell", "svc power stayon true")
    guest.adb_run("shell", "input keyevent KEYCODE_WAKEUP")
    guest.adb_run("shell", "wm dismiss-keyguard")


def run_probe(guest: Guest, run_id: str, seconds: int) -> tuple[dict, tuple[int, int]]:
    """One run of the probe, and the host's milliseconds before it started and after its result was read."""
    started = int(time.time() * 1000)
    guest.shell(f"am start -n {ACTIVITY} --es expect approximate --es run_id {run_id} --ed lat {LATITUDE} "
                f"--ed lon {LONGITUDE} --ei seconds {seconds}")
    deadline = time.monotonic() + seconds + RESULT_SLACK_SECONDS
    text = ""
    while time.monotonic() < deadline:
        guest.alive()
        time.sleep(1.0)
        result = guest.adb_run("exec-out", f"run-as {PACKAGE} cat files/result.json")
        text = result.stdout
        if result.returncode == 0 and f'"run_id":"{run_id}"' in text.replace(" ", ""):
            return parse_result(text, run_id), (started, int(time.time() * 1000))
    raise Failure(f"run {run_id}: the probe wrote no result in {seconds + RESULT_SLACK_SECONDS} s: {text[:200]!r}")


def probe_lifecycle(guest: Guest) -> list[str]:
    """The probe activity's lifecycle events of the guest's event log, for whoever reads a failure: the probe begins
    again each time its activity is created again, and the judgement does not depend on it. Never judged."""
    try:
        result = guest.adb_run("logcat", "-b", "events", "-d", "-v", "epoch", timeout=30)
    except subprocess.TimeoutExpired:
        return []
    lines = [line.strip() for line in result.stdout.splitlines()
             if PACKAGE in line and re.search(r"wm_(create|new_intent|relaunch|destroy|restart)", line)]
    return [line[:200] for line in lines[:16]]


def read_record(guest: Guest, started_ms: int) -> list[Session]:
    """The launcher's record once the receiver's last power session since `started_ms` has ended (the probe's removal
    of its listeners reaches the host a moment after its result is written), or what it holds after CLOSE_WAIT_SECONDS."""
    deadline = time.monotonic() + CLOSE_WAIT_SECONDS
    while True:
        sessions = parse_record(guest.log.read_text(errors="replace"))
        mine = [session for session in sessions if session.on_ms >= started_ms]
        if (mine and mine[-1].off_ms is not None) or time.monotonic() >= deadline:
            return sessions
        guest.alive()
        time.sleep(0.5)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--emulator", type=pathlib.Path, required=True,
                        help="the macos-android17 test launcher uml-darwin-android17-gnss-test")
    parser.add_argument("--release", type=pathlib.Path, help="installed Android release (default: accepted)")
    parser.add_argument("--instance", type=pathlib.Path,
                        help="an existing instance to boot; the default is a fresh one that is removed at the end")
    parser.add_argument("--probe-apk", type=pathlib.Path,
                        help="AndariumLocationProbe.apk (tests/integration/android/location); required")
    parser.add_argument("--adb", default="adb", help="adb client to use")
    parser.add_argument("--adb-port", type=int, default=slot_ports.slot_port(slot_ports.ADB_OFFSET, DEFAULT_ADB_PORT),
                        help="loopback port the launcher forwards adbd to (default: the guest slot's first port "
                        f"when GUEST_SLOT_PORT_BASE is set, else {DEFAULT_ADB_PORT})")
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--memory", default="4G")
    parser.add_argument("--boot-timeout", type=int, default=900, help="seconds to wait for adbd and for boot_completed")
    parser.add_argument("--seconds", type=int, default=DEFAULT_SECONDS, help="how long the probe listens, across the cut")
    parser.add_argument("--cut-group", type=int, default=DEFAULT_CUT_GROUP,
                        help="the epoch whose second buffer is withdrawn, counted from the power-on (the first is 0)")
    parser.add_argument("--log-dir", type=pathlib.Path, help="keep the launcher log below this directory")
    return parser


def main(argv: list[str] | None = None) -> int:
    options = build_parser().parse_args(argv)
    if not options.probe_apk or not options.probe_apk.is_file():
        print("run_android_gnss_listener.py: --probe-apk is required and must be the built application", file=sys.stderr)
        return 2
    if options.cut_group < 2 or options.seconds < options.cut_group + 4 or options.cpus <= 0 or options.boot_timeout <= 0:
        print("run_android_gnss_listener.py: the cut group is at least 2 and the probe outlasts it by four seconds",
              file=sys.stderr)
        return 2
    adb = shutil.which(options.adb) or options.adb
    if options.log_dir:
        options.log_dir.mkdir(parents=True, exist_ok=True)
        private = pathlib.Path(tempfile.mkdtemp(prefix="android-gnss-listener-", dir=options.log_dir))
    else:
        private = pathlib.Path(tempfile.mkdtemp(prefix="android-gnss-listener-"))
    guest: Guest | None = None
    try:
        guest = start_guest(options, adb, private)
        prepare_probe(guest, options.probe_apk)
        result, window = run_probe(guest, "gnss", options.seconds)
        sessions = read_record(guest, window[0])
        evidence: Evidence | None = None
        no_cut: str | None = None
        try:
            evidence = cut_evidence(sessions, window, options.cut_group, options.seconds)
        except NoCut as reason:
            no_cut = str(reason)
        print(f"probe: {json.dumps(result, sort_keys=True)}")
        for event in probe_lifecycle(guest):
            print(f"probe lifecycle: {event}")
        passed, problems = judge(evidence, no_cut, result, options.cut_group)
        if evidence is not None:
            print(f"cut: {evidence.describe()}")
        for problem in problems:
            print(f"FAIL: {problem}")
        if passed:
            print("PASS: the host took its approximate position back in the second buffer of an epoch, and "
                  "the listener was given nothing of that epoch while the epochs after it arrived")
        return 0 if passed else 1
    except (Failure, boot_android.LauncherError, subprocess.TimeoutExpired, OSError) as problem:
        print(f"FAIL: {problem}", file=sys.stderr)
        if guest is not None and guest.log.is_file():
            print("launcher log tail:\n" + "\n".join(guest.log.read_text(errors="replace").splitlines()[-30:]),
                  file=sys.stderr)
        return 1
    finally:
        if guest is not None:
            boot_android.disconnect_adb(guest.adb, guest.serial)
            boot_android.stop_guest(guest.process)
        if not options.log_dir:
            shutil.rmtree(private, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
