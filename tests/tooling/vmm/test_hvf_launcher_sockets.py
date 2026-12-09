#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The HVF launcher's device sockets: bound before the VMM starts, closed after it ends.

The launcher listens on one Unix socket per `--device`, passes each path to
the VMM, and closes every listener only once the VMM has exited. The VMM here
is a stand-in that connects and waits for SIGTERM, so the assertions are about
the launcher's own ordering and about the socket nodes outliving it.
"""

from __future__ import annotations

import os
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest

__import__("sys").dont_write_bytecode = True

LAUNCHER = ""
FAKE_VMM = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "fake_hvf_vmm.py")
BIND_TIMEOUT_SECONDS = 30.0
BIND_STEP_SECONDS = 0.01
EXIT_TIMEOUT_SECONDS = 30.0
SUN_PATH_LIMIT = 104


def is_socket(path: str) -> bool:
    return stat.S_ISSOCK(os.lstat(path).st_mode)


def skip(reason: str) -> None:
    print(f"SKIP: {reason}", file=sys.stderr)
    sys.exit(77)


def run_launcher(arguments: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run([LAUNCHER, *arguments], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, timeout=30, check=False)


class LauncherSocketTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.mkdtemp(prefix="hvf-laun-")
        self.addCleanup(shutil.rmtree, self.directory, True)

    def shim(self) -> str:
        path = os.path.join(self.directory, "hvf-vmm")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(f"#!/bin/sh\nexec {sys.executable} "
                         f"{FAKE_VMM} \"$@\"\n")
        os.chmod(path, 0o755)
        return path

    def start(self, devices: dict[str, str]) -> subprocess.Popen[str]:
        arguments = [LAUNCHER, "--vmm", self.shim(), "--kernel", "/dev/null"]
        for name, path in devices.items():
            arguments += ["--device", f"{name}={path}"]
        return subprocess.Popen(arguments, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True)

    def wait_for_sockets(self, paths: list[str]) -> None:
        deadline = time.monotonic() + BIND_TIMEOUT_SECONDS
        while not all(os.path.exists(path) for path in paths):
            if time.monotonic() >= deadline:
                self.fail(f"device sockets did not appear: {paths}")
            time.sleep(BIND_STEP_SECONDS)

    def test_the_launcher_binds_each_socket_and_closes_it_after_the_vmm(
            self) -> None:
        battery = os.path.join(self.directory, "battery.sock")
        vsock = os.path.join(self.directory, "vsock.sock")
        for path in (battery, vsock):
            if len(path.encode()) + 1 > SUN_PATH_LIMIT:
                self.skipTest(f"path does not fit sun_path: {path}")

        process = self.start({"battery": battery, "vsock": vsock})
        self.addCleanup(lambda: process.poll() is None and process.kill())
        self.wait_for_sockets([battery, vsock])
        self.assertTrue(is_socket(battery), battery)
        self.assertTrue(is_socket(vsock), vsock)

        process.send_signal(signal.SIGTERM)
        stdout, stderr = process.communicate(timeout=EXIT_TIMEOUT_SECONDS)
        self.assertEqual(process.returncode, 128 + signal.SIGTERM,
                         f"stdout:\n{stdout}\nstderr:\n{stderr}")
        self.assertFalse(os.path.exists(battery),
                         f"socket left behind: {battery}")
        self.assertFalse(os.path.exists(vsock),
                         f"socket left behind: {vsock}")

    def test_a_missing_kernel_is_a_named_refusal(self) -> None:
        result = run_launcher(["--vmm", self.shim()])
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("--kernel is required", result.stderr)

    def test_an_unknown_device_is_a_named_refusal(self) -> None:
        result = run_launcher(["--vmm", self.shim(), "--kernel", "/dev/null",
                               "--device", "camera=/tmp/camera.sock"])
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("unknown device camera", result.stderr)

    def test_a_relative_device_socket_is_refused(self) -> None:
        result = run_launcher(["--vmm", self.shim(), "--kernel", "/dev/null",
                               "--device", "battery=relative.sock"])
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("is not absolute", result.stderr)


if __name__ == "__main__":
    if len(sys.argv) > 1:
        LAUNCHER = sys.argv.pop(1)
    if sys.platform != "darwin":
        skip("the HVF launcher is built on macOS only")
    if not LAUNCHER or not os.access(LAUNCHER, os.X_OK):
        skip(f"no launcher executable at {LAUNCHER!r}")
    unittest.main()
