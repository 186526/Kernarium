# HVF kernel line

This directory owns the standard arm64 Linux kernel the HVF product boots. It
is an upstream stable 6.18 kernel with no patch of its own: the identity in
[`patches/metadata.env`](patches/metadata.env) is both the upstream commit and
the final tree, and [`patches/series/series.tsv`](patches/series/series.tsv)
holds the tree row alone. Every guest page is 4 KiB, as in every other family.

The kernel is built out of tree on a Linux host with an arm64 cross compiler.
Darwin host-tool adaptations do not apply, and `uname -s` other than `Linux` is
refused. The image keeps `CONFIG_RELOCATABLE=y` from the upstream defconfig, so
`arch/arm64/Makefile` links it as `ET_DYN`, and each load segment carries equal
physical and virtual addresses.

## Build

```sh
kernel/hvf-6.18/build/build-kernel.sh --source /case-sensitive/linux --build /case-sensitive/build-hvf
```

The script runs `make ARCH=arm64 defconfig`, applies
[`config/hvf.fragment`](config/hvf.fragment), resolves it with `olddefconfig`,
verifies the result against the fragment and against
[`config/hvf-required-builtins.txt`](config/hvf-required-builtins.txt) and
[`config/hvf-forbidden-options.txt`](config/hvf-forbidden-options.txt), then
runs Kbuild. The source must be a clean checkout at the tracked final tree.
[`config/cross.env`](config/cross.env) supplies the `UML_KERNEL_*` defaults;
an environment value set before the run overrides them.

## Publication

```sh
kernel/hvf-6.18/build/publish-artifact.py --source /case-sensitive/linux \
  --build /case-sensitive/build-hvf --output-root /case-sensitive/artifacts \
  --release-id <id> --objcopy /path/to/aarch64-objcopy
```

The publisher requires a clean source at the tracked final tree, stages the
compact runtime bundle with DWARF stripped, and writes the artifact under the
`hvf-6.18` family and the `arm64` slice. The result verifies with
`kernel/common/artifacts/verify-kernel-artifact.py`:

```sh
python3 -B kernel/common/artifacts/verify-kernel-artifact.py \
  --artifact /case-sensitive/artifacts/<directory> \
  --common-root kernel/common \
  --kernel-metadata kernel/hvf-6.18/patches/metadata.env
```

The family boots a standard arm64 image rather than a Darwin UML guest, so its
manifest carries no bridge ABI identity and verification reads no ABI
metadata.

## Accepted artifact

`artifacts/accepted-4k.env` records the accepted publication in the shape
[`../mainline-6.18/artifacts/accepted-4k.env`](../mainline-6.18/artifacts/accepted-4k.env)
uses, minus its two bridge ABI fields. It names release `6.18.60-gf45ed76d6791`
from upstream tree `9231c4adacfb0401b6383f598da2eecf873c6f8f`, published as
`hvf-6.18-arm64-4k-hvf-a1`. `kernel/CMakeLists.txt` selects it through
`UML_HVF_618_KERNEL_ARTIFACT_DIR` when `UML_KERNEL_PRODUCT=hvf-6.18`, which the
VMM binary uses.
