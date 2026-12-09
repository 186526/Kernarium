#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Run one check-hvf test on a host whose hypervisor answers hv_vm_create.

Each check-hvf test is a #[test] function in a Rust integration-test target of
the vmm crate, at darwin/vmm/vmm/tests/<target>.rs. The table below is the
check name to (target, function) mapping the plan's items name, and a name
outside it fails rather than skips: a registration that names no test is a
defect, not a host limitation.

The test binary is run with --exact and its filter is the function name, so a
run that reports fewer than one passing test is a failure too. It also runs
with --nocapture: libtest otherwise holds a test's own output until the harness
reports, and the skip path below depends on reading a line the body printed
before it left. The harness decides the verdict: a "test result: ok" line with
at least one pass is a success, and any other "test result:" line or a
non-zero exit is a failure, whatever codes its diagnostics quote. Only when
the harness gave no verdict at all does the runner look at the output for the
two hypervisor codes that mean "this host cannot create a VM" and map them to
CTest's skip status: hv_vm_create answering HV_UNSUPPORTED (0xfae9400f) or
HV_DENIED (0xfae94007). A build error, a missing target and an aborted run are
failures too, because the harness never reported. A test body that finds
hv_vm_create answering one of those codes must therefore report the code and
leave the process with status 0 before the harness prints its verdict. A body
that panics prints "test result: FAILED" and is treated as the failure it is,
while a body that simply returns is a passing test and therefore cannot report
an unavailable host. On a host that is not macOS the runner skips without
invoking cargo, so the Apple-only tests report skipped rather than failed where
the SDK cannot build them at all. The target directory comes from
CARGO_TARGET_DIR, which the CMake registration points at the build tree, so a
run never leaves a target/ tree inside the checkout.
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import os
import pathlib
import platform
import re
import shutil
import subprocess
import sys
import tempfile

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
    "vmm-run-loop": ("run_loop", "vmm_run_loop"),
}

# The two hv_return_t answers that mean this host has no hypervisor to offer.
UNAVAILABLE_HOST = ("HV_UNSUPPORTED", "HV_DENIED", "0xfae9400f", "0xfae94007")
# The harness verdicts. Neither present means cargo never got as far as reporting
# on the test: a build error, a missing test target, or a body that left before
# the harness reported.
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


def pinned_channel(workspace: pathlib.Path) -> str | None:
    # rust-toolchain.toml pins the channel; a rustup-managed cargo selects a
    # pin only from the current directory tree, so name it explicitly.
    pin_file = workspace / "rust-toolchain.toml"
    if not pin_file.is_file():
        return None
    match = CHANNEL.search(pin_file.read_text(encoding="utf-8"))
    return match.group("channel") if match else None


def cargo_command(pinned: str | None) -> tuple[list[str] | None, str]:
    """The cargo prefix to run with, or None and the reason it is unusable.

    A host without cargo or without the pinned toolchain cannot run the test
    at all, which is a host limitation rather than a defect in the test.
    """
    cargo = os.environ.get("CARGO", "cargo")
    if shutil.which(cargo) is None:
        return None, f"{cargo} is not installed"
    if not pinned:
        return [cargo], ""
    try:
        probe = subprocess.run(
            [cargo, f"+{pinned}", "--version"],
            capture_output=True,
            stdin=subprocess.DEVNULL,
            timeout=60,
        )
    except OSError as error:
        return None, f"{cargo} +{pinned} is unavailable: {error}"
    except subprocess.TimeoutExpired:
        return None, f"{cargo} +{pinned} --version did not answer within 60s"
    if probe.returncode != 0:
        return None, f"the {pinned} toolchain that rust-toolchain.toml pins is not installed"
    return [cargo, f"+{pinned}"], ""


def target_directory(workspace: pathlib.Path) -> str:
    """Where cargo keeps its build tree, never inside the checkout.

    A target tree under darwin/vmm would show up as an untracked directory and
    fail the patch-series and embedded-artifact checks. The CMake registration
    passes the build-tree scratch path; a manual run falls back to a fixed
    temporary directory so the same guarantee holds without it.
    """
    configured = os.environ.get("CARGO_TARGET_DIR")
    if configured:
        return configured
    return str(pathlib.Path(tempfile.gettempdir()) / "kernarium-hvf-cargo-target")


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
        # A second skip class beside the hv_vm_create answers: this host runs no
        # cargo at all, because the Apple frameworks these tests link cannot
        # build there.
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

    cargo_arguments, unavailable_reason = cargo_command(pinned_channel(workspace))
    if cargo_arguments is None:
        print(
            f"{arguments.name}: SKIP: the cargo test cannot run here: "
            f"{unavailable_reason}",
            flush=True,
        )
        return SKIP

    command = [
        *cargo_arguments,
        "test",
        "--locked",
        "--test",
        target,
        "--",
        function,
        "--exact",
        # Without this libtest holds the body's output until it reports, and the
        # code a body prints before leaving never reaches the check below.
        "--nocapture",
    ]
    environment = dict(os.environ)
    environment["CARGO_TERM_COLOR"] = "never"
    environment["CARGO_TARGET_DIR"] = target_directory(workspace)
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
        print(f"{arguments.name}: FAIL: {cargo_arguments[0]}: {error}", file=sys.stderr)
        return 1

    output = completed.stdout + completed.stderr
    print(output, end="" if output.endswith("\n") else "\n", flush=True)

    # The harness verdict outranks any code its diagnostics quote. A check that
    # expects HV_DENIED and fails prints that identifier in its own failure
    # text, and a passing run may mention it in a log line; neither is a host
    # limitation. Only a run that never reached a verdict is inconclusive
    # enough to read the codes as the reason the host cannot host a VM.
    passed = [int(match.group("passed")) for match in PASSED.finditer(output)]
    if passed and min(passed) >= 1 and completed.returncode == 0:
        return 0
    if HARNESS.search(output) or completed.returncode != 0:
        reason = (
            f"cargo exited {completed.returncode}"
            if completed.returncode != 0
            else f"{target}::{function} did not run"
        )
        print(f"{arguments.name}: FAIL: {reason}", file=sys.stderr)
        return 1

    unavailable = [code for code in UNAVAILABLE_HOST if code in output]
    if unavailable:
        print(
            f"{arguments.name}: SKIP: hv_vm_create answered {unavailable[0]}",
            flush=True,
        )
        return SKIP
    print(
        f"{arguments.name}: FAIL: no test result and no hypervisor code in the output",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
