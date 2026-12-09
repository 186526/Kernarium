#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""A stand-in for `hvf-vmm` that only connects to the device sockets.

It accepts the arguments the launcher passes, so a wrong flag or a missing
value fails here, then connects to every `--device-socket` path and waits for
SIGTERM. A guest boots nowhere: the test is about the sockets the launcher
owns, not about the monitor.
"""

from __future__ import annotations

import argparse
import os
import signal
import socket
import sys
import time

__import__("sys").dont_write_bytecode = True

CONNECT_TIMEOUT_SECONDS = 5.0
CONNECT_STEP_SECONDS = 0.02
POLL_STEP_SECONDS = 0.05


class Stop:
    requested = False


def note_stop(signal_number: int, frame: object) -> None:
    Stop.requested = True


def arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="hvf-vmm", allow_abbrev=False)
    parser.add_argument("--kernel", required=True)
    parser.add_argument("--fdt")
    parser.add_argument("--ram-mib", type=int)
    parser.add_argument("--vcpus", type=int)
    parser.add_argument("--device-socket", action="append", default=[])
    parser.add_argument("--stop-timeout-ms", type=int)
    return parser.parse_args()


def connect(path: str) -> socket.socket:
    deadline = time.monotonic() + CONNECT_TIMEOUT_SECONDS
    while True:
        try:
            connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            connection.connect(path)
            return connection
        except OSError as error:
            connection.close()
            if time.monotonic() >= deadline:
                raise error
            time.sleep(CONNECT_STEP_SECONDS)


def main() -> int:
    options = arguments()
    signal.signal(signal.SIGTERM, note_stop)
    signal.signal(signal.SIGINT, note_stop)

    connections = []
    for path in options.device_socket:
        try:
            connections.append(connect(path))
        except OSError as error:
            print(f"fake-hvf-vmm: cannot connect to {path}: {error}",
                  file=sys.stderr, flush=True)
            return 1
        print(f"connected {os.path.abspath(path)}", flush=True)

    while not Stop.requested:
        time.sleep(POLL_STEP_SECONDS)
    for connection in connections:
        connection.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
