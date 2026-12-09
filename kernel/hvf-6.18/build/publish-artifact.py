#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import os
import sys
from pathlib import Path


def fail(message: str) -> None:
    raise SystemExit(f"hvf kernel artifact publisher: {message}")


def absolute_directory(path: Path, label: str) -> Path:
    if not path.is_absolute():
        fail(f"{label} must be an absolute local path")
    resolved = path.resolve()
    if not resolved.is_dir():
        fail(f"{label} is not a directory: {resolved}")
    return resolved


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--output-root", type=Path, required=True)
    parser.add_argument("--release-id", required=True)
    parser.add_argument(
        "--objcopy",
        type=Path,
        required=True,
        help="aarch64 objcopy of the toolchain that built the kernel; it strips "
        "the DWARF that only pahole consumes",
    )
    args = parser.parse_args()

    line_root = Path(__file__).resolve().parents[1]
    outer_root = line_root.parents[1]
    common_root = outer_root / "kernel/common"
    sys.path.insert(0, str(common_root / "artifacts"))
    from kernel_artifact import (  # noqa: PLC0415
        RELEASE_ID_RE,
        publish_artifact,
        verify_config_policy,
    )

    source = absolute_directory(args.source, "kernel source")
    build = absolute_directory(args.build, "kernel build")
    if not args.output_root.is_absolute():
        fail("output root must be an absolute local path")
    output_root = args.output_root.resolve()
    if RELEASE_ID_RE.fullmatch(args.release_id) is None:
        fail("release ID has an unsafe format")
    objcopy = args.objcopy
    if not objcopy.is_absolute() or not objcopy.is_file() or not os.access(
        objcopy, os.X_OK
    ):
        fail("--objcopy must name an absolute executable")

    def check_release(release: str, metadata: dict[str, str]) -> None:
        if not release.startswith(metadata["UML_KERNEL_RELEASE_VERSION"]):
            fail("built kernel release does not match tracked release version")

    def verify_hvf_policy(staging: Path) -> None:
        verify_config_policy(
            staging / "kernel/config",
            line_root / "config/hvf-required-builtins.txt",
            line_root / "config/hvf-forbidden-options.txt",
        )

    destination = publish_artifact(
        fail,
        family="hvf-6.18",
        kernel_slice="arm64",
        source=source,
        source_label="kernel source",
        build=build,
        output_root=output_root,
        release_id=args.release_id,
        objcopy=objcopy,
        common_root=common_root,
        metadata_path=line_root / "patches/metadata.env",
        check_release=check_release,
        verify_staged=verify_hvf_policy,
    )
    print(f"published arm64 hvf kernel artifact: {destination}")


if __name__ == "__main__":
    main()
