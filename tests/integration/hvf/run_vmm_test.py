#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Run one check-hvf test on a host whose hypervisor answers hv_vm_create.

Each check-hvf test is a #[test] function in a Rust integration-test target of
the vmm crate, at darwin/vmm/vmm/tests/<target>.rs. The table below is the
check name to (target, function) mapping the plan's items name, and a name
outside it fails rather than skips: a registration that names no test is a
defect, not a host limitation.

The test binary is run with --exact and its filter is the function name, so a
run that reports fewer than one passing test is a failure too. Only the two
hypervisor codes that mean "this host cannot create a VM" map to CTest's skip
status: hv_vm_create answering HV_UNSUPPORTED (0xfae9400f) or HV_DENIED
(0xfae94007). That mapping needs a "test result:" line from the harness, so a
build error that merely quotes the symbol name is a failure. Every other
non-zero status is a failure, because a bad argument or HV_ERROR on a host
that has a hypervisor is a defect and a skip would hide it. On a host that is
not macOS the runner skips without invoking cargo, so the Apple-only tests
report skipped rather than failed where the SDK cannot build them at all.
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import os
import pathlib
import platform
import re
import subprocess
import sys

SKIP = 77

# check name -> (integration-test target, test function). The missions that own
# the code under test write these functions; this runner only dispatches.
CHECKS = {
    "vmm-machine-create": ("machine", "vmm_machine_create"),
    "vmm-vcpu-qos": ("machine", "vmm_vcpu_qos"),
    "vmm-footprint": ("machine", "vmm_footprint"),
    "vmm-idle-wfi": ("exit_psci", "vmm_idle_wfi"),
    "vmm-wfi-threshold": ("vtimer", "vmm_wfi_threshold"),
    "vmm-gic-injection": ("gic", "vmm_gic_injection"),
    "vmm-fdt-matches-gic": ("gic", "vmm_fdt_matches_gic"),
    "vmm-boot-protocol": ("loader_fdt", "vmm_boot_protocol"),
    "vmm-vhost-user-connect": ("vhost_user", "vmm_vhost_user_connect"),
    "vmm-vhost-user-kick": ("vhost_user", "vmm_vhost_user_kick"),
    "vmm-vhost-user-call": ("vhost_user", "vmm_vhost_user_call"),
    "vmm-mem-table-translate": ("vhost_user", "vmm_mem_table_translate"),
    "vmm-block-async": ("block_net", "vmm_block_async"),
}

# The two hv_return_t answers that mean this host has no hypervisor to offer.
UNAVAILABLE_HOST = ("HV_UNSUPPORTED", "HV_DENIED", "0xfae9400f", "0xfae94007")
# A harness verdict. Its absence means cargo never got as far as running the
# test binary: a build error, a missing test target, or a crashed process.
HARNESS = re.compile(r"^test result: ", re.MULTILINE)
PASSED = re.compile(r"^test result: ok\. (?P<passed>\d+) passed", re.MULTILINE)
CHANNEL = re.compile(r'^\s*channel\s*=\s*"?(?P<channel>[^"\s]+)"?\s*$', re.MULTILINE)


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--name", required=True, help="the check-hvf test name")
    parser.add_argument(
        "--timeout",
        type=int,
        default=1500,
        help="hard bound on the cargo run, in seconds",
    )
    return parser.parse_args()


def repository_root() -> pathlib.Path:
    return pathlib.Path(__file__).resolve().parents[3]


def toolchain(workspace: pathlib.Path) -> str | None:
    # rust-toolchain.toml pins the channel; a rustup-managed cargo selects a
    # pin only from the current directory tree, so name it explicitly.
    pin_file = workspace / "rust-toolchain.toml"
    if not pin_file.is_file():
        return None
    match = CHANNEL.search(pin_file.read_text(encoding="utf-8"))
    return match.group("channel") if match else None


def cargo_command(cargo: str, pinned: str | None) -> list[str]:
    if pinned and subprocess.run(
        [cargo, f"+{pinned}", "--version"],
        capture_output=True,
        stdin=subprocess.DEVNULL,
        timeout=60,
    ).returncode == 0:
        return [cargo, f"+{pinned}"]
    return [cargo]


def main() -> int:
    arguments = parse_arguments()
    if arguments.name not in CHECKS:
        print(
            f"{arguments.name}: no check-hvf test is registered under this name",
            file=sys.stderr,
        )
        return 1
    target, function = CHECKS[arguments.name]

    if platform.system() != "Darwin":
        print(
            f"{arguments.name}: SKIP: check-hvf tests need macOS and a host "
            f"whose hypervisor answers hv_vm_create, this host is "
            f"{platform.system()}",
            flush=True,
        )
        return SKIP

    workspace = repository_root() / "darwin" / "vmm"
    manifest = workspace / "Cargo.toml"
    if not manifest.is_file():
        print(f"{arguments.name}: {manifest} is absent", file=sys.stderr)
        return 1

    cargo = os.environ.get("CARGO", "cargo")
    command = [
        *cargo_command(cargo, toolchain(workspace)),
        "test",
        "--locked",
        "--test",
        target,
        "--",
        function,
        "--exact",
    ]
    environment = dict(os.environ)
    environment["CARGO_TERM_COLOR"] = "never"
    print(f"{arguments.name}: {' '.join(command)}", flush=True)
    try:
        completed = subprocess.run(
            command,
            cwd=workspace,
            env=environment,
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
            timeout=arguments.timeout,
        )
    except subprocess.TimeoutExpired:
        print(
            f"{arguments.name}: FAIL: no verdict within {arguments.timeout}s",
            file=sys.stderr,
        )
        return 1
    except OSError as error:
        print(f"{arguments.name}: FAIL: {cargo}: {error}", file=sys.stderr)
        return 1

    output = completed.stdout + completed.stderr
    print(output, end="" if output.endswith("\n") else "\n", flush=True)

    # Only a run the harness actually reported can be a host limitation. A
    # build error can quote HV_UNSUPPORTED from the bindings, so the marker has
    # to come first or a compile failure would masquerade as a skip.
    if HARNESS.search(output):
        unavailable = [code for code in UNAVAILABLE_HOST if code in output]
        if unavailable:
            print(
                f"{arguments.name}: SKIP: hv_vm_create answered {unavailable[0]}",
                flush=True,
            )
            return SKIP
    if completed.returncode != 0:
        print(
            f"{arguments.name}: FAIL: cargo exited {completed.returncode}",
            file=sys.stderr,
        )
        return 1

    passed = [int(match.group("passed")) for match in PASSED.finditer(output)]
    if not passed or min(passed) < 1:
        # --exact over a function name reports one test; zero means the target
        # holds no such function, which is a registration defect.
        print(
            f"{arguments.name}: FAIL: {target}::{function} did not run",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
