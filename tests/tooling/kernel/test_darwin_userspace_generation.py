#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Darwin port's user-mode return loop each kernel ships.

The loop (userspace() in arch/um/os-Darwin/skas/process.c) is built from the
series' own patches, in order, so a later topic that changes it is tested too.
The host keeps one active address-space generation per carrier thread, and the
guest entry and the fault retry depend on it being the task's own. The driver
runs the loop as one task whose every sleeping or migrating kernel call lets
another process's task run on the thread, and checks that no guest entry and no
fault retry finds another process's generation active.
"""
__import__("sys").dont_write_bytecode = True

from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "kernel/common/tooling"))
import kernel_series  # noqa: E402

# The sources and the series' own headers they include. Several topics change them.
FILES = (
    "arch/um/os-Darwin/skas/process.c",
    "arch/um/os-Darwin/bridge.h",
    "arch/um/os-Darwin/internal.h",
    "arch/um/os-Darwin/uml_darwin_abi.h",
    "arch/um/os-Darwin/uml_darwin_abi_identity.h",
    "arch/um/os-Darwin/uml_darwin_bridge.h",
    "arch/um/os-Darwin/uml_darwin_cpu.h",
    "arch/um/os-Darwin/uml_darwin_host.h",
    "arch/um/os-Darwin/uml_darwin_memory.h",
    "arch/um/os-Darwin/uml_darwin_network.h",
    "arch/um/include/shared/darwin-address-space.h",
    "arch/arm64/um/shared/sysdep/archsetjmp.h",
    "arch/arm64/um/shared/sysdep/faultinfo.h",
    "arch/arm64/um/shared/sysdep/ptrace.h",
    "arch/arm64/um/shared/sysdep/sme.h",
)
# Upstream headers the sources include and the fixture's os.h stands in for.
UPSTREAM_HEADERS = (
    "as-layout.h", "kern_util.h", "longjmp.h", "skas.h", "smp.h",
)
LINE = ROOT / "kernel/mainline-6.18/patches/metadata.env"
DIFF_HEADER = re.compile(rb"^diff --git a/(\S+) b/(\S+)$", re.MULTILINE)


def run(*args, cwd=None, timeout=120):
    subprocess.run(args, cwd=cwd, check=True, timeout=timeout)


def materialize(work, line):
    """Write the files as the line's series leave them."""
    include = [f"--include={name}" for name in FILES]
    for series in kernel_series.check(kernel_series.load_line(line)):
        for patch in series.patches:
            touched = {name.decode() for pair in DIFF_HEADER.findall(patch.read_bytes()) for name in pair}
            if touched & set(FILES):
                run("git", "apply", *include, str(patch), cwd=work)


def main():
    if platform.system() != "Darwin":
        print("Darwin user-mode return loop regression is only applicable on macOS")
        return
    fixtures = Path(__file__).with_name("userspace-generation")
    with tempfile.TemporaryDirectory(prefix="uml-userspace-generation-") as temporary:
        work = Path(temporary)
        materialize(work, LINE)
        include = work / "include"
        for name in UPSTREAM_HEADERS:
            (include / name).parent.mkdir(parents=True, exist_ok=True)
            (include / name).write_text("#include <os.h>\n")
        search = [f"-I{fixtures}", f"-I{include}", f"-I{work}/arch/um/os-Darwin",
                  f"-I{work}/arch/um/include/shared", f"-I{work}/arch/arm64/um/shared"]
        process = work / "process.o"
        run("cc", "-std=gnu11", "-Wall", "-Werror", "-D_GNU_SOURCE", "-DUML_HOST_DARWIN", *search,
            "-c", str(work / "arch/um/os-Darwin/skas/process.c"), "-o", str(process))
        run("c++", "-std=c++20", "-Wall", "-Wextra", "-Werror", "-DUML_HOST_DARWIN", *search,
            str(fixtures / "driver.cpp"), str(process), "-o", str(work / "check"))
        run(str(work / "check"))


if __name__ == "__main__":
    main()
