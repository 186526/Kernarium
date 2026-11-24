#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Qualify the safe start of a rooted Android guest: Home's "Start in safe mode".

The safe start is one launch argument on a run's first boot (`--android-safe-mode`,
`androidboot.kernarium.safe_mode=1`). The release's system_ext init file turns it into
`ro.sys.safemode`, which Magisk follows by turning its modules and Zygisk off for the boot and
Android follows by starting in its own safe mode. The runner shows the chain on the release under
test, an image that carries root files and `boot_options: ["safe_mode"]`:

1. fixture: two rooted boots on a fresh data disk, Shell granted `su` through Magisk's own database
   (`magisk --sqlite`, as the superuser dialog would), and the release's Magisk app installed;
2. a module that breaks the boot: `/data/adb/modules/boot_breaker/` replaces
   `framework.jar` with 35 bytes, through `su`;
3. a rooted boot without the flag never finishes while adbd answers, and `ro.sys.safemode` is empty;
4. a rooted boot with the flag finishes: `ro.boot.kernarium.safe_mode` and `ro.sys.safemode` are 1,
   the window manager logged safe mode, the module is disabled and not deleted, Zygisk is off,
   `su` still works, no SELinux denial names `ro.sys.safemode`, and the installed Magisk app does
   not start;
5. Android's own restart in the same run boots without the argument: the properties are empty, the
   module stays disabled, `su` works, and the launcher said "safe mode" once;
6. the Magisk app removed and installed again from the release's `root/`, as Home's Reinstall does,
   leaves `su` working (the app's own Complete Uninstall dialog is not driven).

Every wait has a deadline. The guest is reached through the shared adb server, always named with
`-s`, and stopped through its own process on any exit. A guest illegal instruction fails the run.

The runner is opt-in: it needs the macos-android17 executable, an installed release that carries
root files and the safe-mode init file, and an adb client.
usage: run_android_root_safe_mode.py --emulator uml-darwin-android17 [--release DIR]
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
from dataclasses import dataclass

HERE = pathlib.Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
sys.path.insert(0, str(REPOSITORY / "tests" / "integration" / "support"))
import slot_ports  # noqa: E402


def load_module(name: str, path: pathlib.Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


boot_android = load_module("boot_android", REPOSITORY / "tools" / "boot_android.py")

DEFAULT_ADB_PORT = 5588
BOOT_SECONDS = 900
# A broken framework never finishes the boot: how long the runner watches before it says so.
BROKEN_BOOT_SECONDS = 240
FINISH_SECONDS = 240
POWER_OFF_SECONDS = 180
POLL_SECONDS = 2.0
MAGISK_PACKAGE = "com.topjohnwu.magisk"
MODULE = "boot_breaker"
MODULE_DIR = f"/data/adb/modules/{MODULE}"
SU = "/debug_ramdisk/su"
MAGISK = "/debug_ramdisk/magisk"
KERNEL_LINE = re.compile(r"Linux version \S+")
SAFE_BANNER = "the first boot starts in safe mode"
ILLEGAL = re.compile(r"SIGILL|illegal instruction", re.I)
SAFE_DENIAL = re.compile(r"avc:\s+denied\s+\{ set \}.*ro\.sys\.safemode")
SAFE_LOG = re.compile(r"SAFE MODE ENABLED|safe mode enabled", re.I)
NOT_STARTED = re.compile(r"Error|does not exist|Unable|not found|Exception", re.I)


class Failure(RuntimeError):
    pass


@dataclass
class Launch:
    adb: str
    serial: str
    process: subprocess.Popen
    log: pathlib.Path

    def text(self) -> str:
        return self.log.read_text(errors="replace")

    def kernel_starts(self) -> int:
        return len(KERNEL_LINE.findall(self.text()))

    def connect(self) -> None:
        subprocess.run([self.adb, "connect", self.serial], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30, check=False)

    def run(self, *arguments: str, timeout: float = 60) -> subprocess.CompletedProcess:
        return subprocess.run(
            [self.adb, "-s", self.serial, *arguments], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, check=False, timeout=timeout)

    def shell(self, command: str, timeout: float = 60) -> str:
        """What the command printed; "" when adb could not ask."""
        try:
            return self.run("shell", command, timeout=timeout).stdout.decode(errors="replace").strip()
        except subprocess.TimeoutExpired:
            return ""

    def su(self, command: str, timeout: float = 60) -> str:
        return self.shell(f"{SU} -c '{command}'", timeout)

    def prop(self, name: str) -> str:
        self.connect()
        return self.shell(f"getprop {name}", 30)

    def completed(self) -> bool:
        return self.prop("sys.boot_completed") == "1"

    def check_no_illegal_instruction(self) -> None:
        match = ILLEGAL.search(self.text())
        if match:
            raise Failure(f"the guest hit an illegal instruction ({match.group(0)}): a blocker")


def launch(options: argparse.Namespace, adb: str, private: pathlib.Path, name: str, *,
           safe: bool) -> Launch:
    """One launcher on the run's single instance, which the first launch makes."""
    boot_options = boot_android.parse_arguments([
        "--release", str(options.release),
        *(["--emulator", str(options.emulator)] if options.emulator else []),
        "--instance", str(private / "instance"),
        "--adb-port", str(options.adb_port),
        "--cpus", str(options.cpus),
        "--memory", options.memory,
        "--display", "offscreen",
        "--audio-output", "null",
        "--engine", "gadgets",
        "--root",
        *(["--safe-mode"] if safe else []),
    ])
    instance = private / "instance"
    emulator = boot_android.resolve_executable(boot_options.emulator)
    release_directory = boot_android.release_path(boot_options.release)
    identity = boot_android.android_instance.read_release(release_directory)
    decision = boot_android.plan_start(boot_options, identity, instance)
    boot_android.android_instance.apply(instance, identity, decision)
    command = boot_android.emulator_command(
        boot_options, release_directory, instance / boot_android.android_instance.DATA_DISK, emulator,
        boot_android.data_capacity(boot_options, identity))
    log = private / f"launcher-{name}.log"
    stream = log.open("wb")
    process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=stream, stderr=stream,
                               start_new_session=True,
                               env={**os.environ, "TMPDIR": str(private), "PYTHONDONTWRITEBYTECODE": "1"})
    stream.close()
    return Launch(adb, f"127.0.0.1:{options.adb_port}", process, log)


def stop(guest: Launch) -> None:
    boot_android.disconnect_adb(guest.adb, guest.serial)
    boot_android.stop_guest(guest.process)


def wait_until(what: str, seconds: float, ready, guest: Launch) -> None:
    """Polls `ready()` until it holds; a launcher that ended meanwhile is a failure."""
    deadline = time.monotonic() + seconds
    while True:
        guest.check_no_illegal_instruction()
        if ready():
            return
        if guest.process.poll() is not None:
            raise Failure(f"the launcher ended with status {guest.process.returncode} while waiting for {what}")
        if time.monotonic() >= deadline:
            raise Failure(f"{what} did not happen within {seconds:.0f} s")
        time.sleep(POLL_SECONDS)


def power_off(guest: Launch) -> None:
    """Ends the run: Android's own power-off, else the launcher by its own process."""
    guest.connect()
    try:
        guest.run("reboot", "-p", timeout=60)
    except subprocess.TimeoutExpired:
        pass
    deadline = time.monotonic() + POWER_OFF_SECONDS
    while guest.process.poll() is None and time.monotonic() < deadline:
        time.sleep(POLL_SECONDS)
    stop(guest)


def boot_to_completion(guest: Launch, seconds: float = BOOT_SECONDS) -> None:
    boot_android.wait_for_adb(guest.adb, guest.serial, guest.process, int(seconds))
    wait_until("sys.boot_completed", seconds, guest.completed, guest)


def root_apk(release: pathlib.Path) -> pathlib.Path:
    apks = sorted((release / "root").glob("*.apk"))
    if len(apks) != 1:
        raise Failure(f"the release's root/ holds {len(apks)} apk files, not one")
    return apks[0]


def check_release(release: pathlib.Path) -> None:
    manifest = json.loads((release / "release-manifest.json").read_text())
    options = manifest.get("android", {}).get("boot_options", [])
    if "safe_mode" not in options:
        raise Failure("the release's manifest does not list the safe_mode boot option")
    root_apk(release)


def fixture(options: argparse.Namespace, adb: str, private: pathlib.Path) -> None:
    print("fixture: two rooted boots, Shell granted su, the Magisk app installed, the breaking module")
    for boot in (1, 2):
        guest = launch(options, adb, private, f"fixture{boot}", safe=False)
        try:
            boot_to_completion(guest)
            if boot == 1:
                # Magisk's own database, as the superuser dialog writes it: Shell may use su.
                guest.shell(f'{MAGISK} --sqlite "REPLACE INTO policies '
                            '(uid,policy,until,logging,notification) VALUES(2000,2,0,1,0)"')
                installed = guest.run("install", "-r", str(root_apk(options.release)), timeout=300)
                if installed.returncode != 0 or b"Success" not in installed.stdout:
                    raise Failure("the Magisk app did not install: " + installed.stdout.decode(errors="replace"))
                print("ok   the Magisk app is installed")
            else:
                identity = guest.su("id")
                if "uid=0" not in identity:
                    raise Failure(f"su did not give root after the grant: {identity!r}")
                print(f"ok   su gives root: {identity}")
                guest.su(f"mkdir -p {MODULE_DIR}/system/framework")
                guest.su(f"printf 'id={MODULE}\\nname=boot breaker\\nversion=1\\nversionCode=1\\n"
                         f"author=test\\ndescription=breaks the boot\\n' > {MODULE_DIR}/module.prop")
                guest.su(f"head -c 35 /dev/zero > {MODULE_DIR}/system/framework/framework.jar")
                listing = guest.su(f"ls {MODULE_DIR} {MODULE_DIR}/system/framework")
                if "module.prop" not in listing or "framework.jar" not in listing:
                    raise Failure(f"the module was not written: {listing!r}")
                print("ok   the boot-breaking module is in place")
        finally:
            power_off(guest)
            guest.check_no_illegal_instruction()


def broken_boot(options: argparse.Namespace, adb: str, private: pathlib.Path) -> None:
    print(f"without the flag: the boot must not finish within {BROKEN_BOOT_SECONDS} s")
    guest = launch(options, adb, private, "broken", safe=False)
    try:
        boot_android.wait_for_adb(guest.adb, guest.serial, guest.process, BOOT_SECONDS)
        deadline = time.monotonic() + BROKEN_BOOT_SECONDS
        while time.monotonic() < deadline:
            guest.check_no_illegal_instruction()
            if guest.process.poll() is not None:
                raise Failure(f"the launcher ended with status {guest.process.returncode} during the broken boot")
            if guest.completed():
                raise Failure("the boot finished with the breaking module: the fixture says nothing of safe mode")
            time.sleep(POLL_SECONDS * 5)
        if guest.prop("ro.sys.safemode") != "":
            raise Failure("ro.sys.safemode is set on a boot that did not ask for safe mode")
        if guest.prop("ro.boot.kernarium.safe_mode") != "":
            raise Failure("the safe-mode argument reached a boot that did not ask for it")
        count = guest.su(f"{MAGISK} --sqlite \"SELECT * FROM strings\"")
        print(f"ok   the boot did not finish while adbd answered; Magisk's strings: {count or '(none)'}")
    finally:
        power_off(guest)


def safe_boot(options: argparse.Namespace, adb: str, private: pathlib.Path) -> Launch:
    print("with the flag: the boot finishes in safe mode, modules disabled")
    guest = launch(options, adb, private, "safe", safe=True)
    try:
        boot_to_completion(guest, FINISH_SECONDS + BOOT_SECONDS)
        if guest.prop("ro.boot.kernarium.safe_mode") != "1":
            raise Failure("ro.boot.kernarium.safe_mode is not 1 on the safe start")
        if guest.prop("ro.sys.safemode") != "1":
            raise Failure("ro.sys.safemode is not 1 on the safe start (F12: init did not set it)")
        log = guest.shell("logcat -b all -d", 120)
        if not SAFE_LOG.search(log):
            raise Failure("the window manager did not log safe mode")
        if SAFE_DENIAL.search(log) or SAFE_DENIAL.search(guest.su("dmesg")):
            raise Failure("SELinux denied setting ro.sys.safemode")
        listing = guest.su(f"ls {MODULE_DIR}")
        if "disable" not in listing.split() or "module.prop" not in listing.split():
            raise Failure(f"the module is not disabled and kept: {listing!r}")
        zygisk = guest.su(f"{MAGISK} --sqlite \"SELECT * FROM settings WHERE key='zygisk'\"")
        if "value=1" in zygisk:
            raise Failure(f"Zygisk is on in safe mode: {zygisk!r}")
        identity = guest.su("id")
        if "uid=0" not in identity:
            raise Failure(f"su does not give root in safe mode: {identity!r}")
        started = guest.shell(f"am start -W -n {MAGISK_PACKAGE}/com.topjohnwu.magisk.ui.MainActivity", 60)
        if not NOT_STARTED.search(started):
            raise Failure(f"the installed Magisk app started in safe mode: {started!r}")
        print(f"ok   safe mode: properties 1, module disabled and kept, Zygisk {zygisk or 'unset'}, "
              f"su {identity}, the app does not start")
        return guest
    except BaseException:
        stop(guest)
        raise


def restart_in_run(guest: Launch) -> None:
    print("restart in the same run: no safe mode, modules still disabled")
    try:
        starts = guest.kernel_starts()
        guest.connect()
        if guest.run("reboot", timeout=30).returncode != 0:
            raise Failure("adb did not take the reboot")
        wait_until("the restarted boot to start", BOOT_SECONDS, lambda: guest.kernel_starts() > starts, guest)
        boot_to_completion(guest)
        if guest.prop("ro.boot.kernarium.safe_mode") != "" or guest.prop("ro.sys.safemode") != "":
            raise Failure("the restarted boot is still a safe start")
        listing = guest.su(f"ls {MODULE_DIR}").split()
        if "disable" not in listing:
            raise Failure("the module is not disabled after the restart")
        if "uid=0" not in guest.su("id"):
            raise Failure("su does not give root after the restart")
        if guest.text().count(SAFE_BANNER) != 1:
            raise Failure(f"the launcher said the safe start {guest.text().count(SAFE_BANNER)} times, not once")
        print("ok   the restarted boot left safe mode; the module stays disabled; su works")
    finally:
        # The module has `disable` and the framework is whole again only when it is removed.
        guest.su(f"rm -rf {MODULE_DIR}")
        power_off(guest)


def reinstall(options: argparse.Namespace, adb: str, private: pathlib.Path) -> None:
    print("the Magisk app removed and installed again leaves su working")
    guest = launch(options, adb, private, "reinstall", safe=False)
    try:
        boot_to_completion(guest)
        guest.run("uninstall", MAGISK_PACKAGE, timeout=120)
        if guest.shell(f"pm path {MAGISK_PACKAGE}"):
            raise Failure("the Magisk app is still installed after the uninstall")
        guest.connect()
        if guest.run("reboot", timeout=30).returncode != 0:
            raise Failure("adb did not take the reboot")
        wait_until("the restarted boot to start", BOOT_SECONDS, lambda: guest.kernel_starts() > 1, guest)
        boot_to_completion(guest)
        installed = guest.run("install", "-r", str(root_apk(options.release)), timeout=300)
        if b"Success" not in installed.stdout:
            raise Failure("the Magisk app did not install again: " + installed.stdout.decode(errors="replace"))
        identity = guest.su("id")
        if "uid=0" not in identity:
            raise Failure(f"su does not give root after the reinstall: {identity!r}")
        print(f"ok   reinstalled; su gives root: {identity}")
    finally:
        power_off(guest)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--emulator", type=pathlib.Path,
                        help="the macos-android17 uml-darwin-android17 (the launcher's default)")
    parser.add_argument("--release", type=pathlib.Path,
                        help="installed Android release with root files and the safe_mode boot option "
                        "(default: accepted)")
    parser.add_argument("--adb", default="adb", help="adb client to use")
    parser.add_argument("--adb-port", type=int, default=slot_ports.slot_port(slot_ports.ADB_OFFSET, DEFAULT_ADB_PORT),
                        help="loopback port the launcher forwards adbd to (default: the guest slot's first port "
                        f"when GUEST_SLOT_PORT_BASE is set, else {DEFAULT_ADB_PORT})")
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--memory", default="4G")
    parser.add_argument("--log-dir", type=pathlib.Path,
                        help="directory to copy the launchers' logs to before the run's scratch is removed")
    return parser


def main() -> int:
    options = build_parser().parse_args()
    if options.cpus <= 0:
        print("--cpus must be positive", file=sys.stderr)
        return 2
    adb = str(boot_android.resolve_executable(options.adb, sdk_fallback=True))
    # Short, so the management console's socket path stays within sun_path.
    private = pathlib.Path(tempfile.mkdtemp(prefix="uml-ars-"))
    failure: str | None = None
    try:
        options.release = boot_android.release_path(options.release)
        check_release(options.release)
        fixture(options, adb, private)
        broken_boot(options, adb, private)
        guest = safe_boot(options, adb, private)
        restart_in_run(guest)
        reinstall(options, adb, private)
    except (Failure, boot_android.LauncherError, subprocess.TimeoutExpired, OSError) as problem:
        failure = str(problem)
    finally:
        if options.log_dir is not None:
            options.log_dir.mkdir(parents=True, exist_ok=True)
            for log in private.glob("launcher-*.log"):
                shutil.copy(log, options.log_dir / log.name)
        shutil.rmtree(private, ignore_errors=True)
    if failure is not None:
        print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
