#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Build the standard arm64 4 KiB Linux kernel the HVF product boots, out of
# tree, on a Linux host with a cross compiler.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
LINE_ROOT="$ROOT_DIR/kernel/hvf-6.18"
COMMON_ROOT="$ROOT_DIR/kernel/common"
CONFIG_DIR="$LINE_ROOT/config"
CONFIG_FRAGMENTS="$COMMON_ROOT/tooling/config-fragments.sh"
METADATA="$LINE_ROOT/patches/metadata.env"

fail()
{
	printf '%s\n' "kernel/hvf-6.18/build/build-kernel.sh: $*" >&2
	exit 1
}

# The line metadata carries the upstream identity this build verifies, so a
# missing or unreadable copy is reported here instead of as an unset variable
# at the tree guard.
[ -r "$METADATA" ] || fail "missing or unreadable kernel line metadata: $METADATA"
# shellcheck disable=SC1090
. "$METADATA"

# shellcheck disable=SC1091
. "$CONFIG_DIR/cross.env"

usage()
{
	cat <<'EOF'
Usage: kernel/hvf-6.18/build/build-kernel.sh --source PATH --build PATH
       [--jobs N]

Builds the standard arm64 4 KiB Linux kernel for the HVF product. The host
must be Linux: the pinned host-tool patches exist only for a Darwin host, and
this build cross-compiles with ARCH=arm64 on a Linux one. The output directory
must be outside the Linux source tree.

The compiler, make program, cross prefix, and host tools are configured through
UML_KERNEL_{MAKE,CROSS_COMPILE,HOST_CC,AR,NM,OBJCOPY,OBJDUMP,READELF,STRIP,
JOBS}. pahole and the static libelf used for BTF come from
UML_KERNEL_HOST_TOOLS_PREFIX (default .build/dependencies/kernel-host-tools,
built by dependencies/build-kernel-host-tools.sh); UML_KERNEL_PAHOLE may select
another pahole v1.29 or newer.

The configuration is `make ARCH=arm64 defconfig`, then config/hvf.fragment.
The build refuses a configuration that lacks a symbol of
config/hvf-required-builtins.txt or has one of config/hvf-forbidden-options.txt.
An omitted jobs value uses all online host processors.
EOF
}

SOURCE_DIR=''
BUILD_DIR=''
while [ "$#" -gt 0 ]; do
	case "$1" in
	--source)
		[ "$#" -ge 2 ] || fail "--source requires a path"
		SOURCE_DIR=$2
		shift 2
		;;
	--build)
		[ "$#" -ge 2 ] || fail "--build requires a path"
		BUILD_DIR=$2
		shift 2
		;;
	--jobs)
		[ "$#" -ge 2 ] || fail "--jobs requires a positive integer"
		UML_KERNEL_JOBS=$2
		shift 2
		;;
	-h|--help)
		usage
		exit 0
		;;
	*)
		fail "unknown option: $1"
		;;
	esac
done

[ -n "$SOURCE_DIR" ] && [ -n "$BUILD_DIR" ] || {
	usage >&2
	exit 2
}
case "$UML_KERNEL_JOBS" in
*[!0-9]*|'') fail "UML_KERNEL_JOBS must be a positive integer" ;;
esac
[ "$UML_KERNEL_JOBS" -gt 0 ] || fail "UML_KERNEL_JOBS must be a positive integer"

[ "$(uname -s)" = Linux ] ||
	fail "build the HVF kernel on a Linux host: the pinned host-tool patches adapt Kbuild to Darwin only"

[ -f "$SOURCE_DIR/Makefile" ] || fail "not a Linux source tree: $SOURCE_DIR"
[ -z "$(git -C "$SOURCE_DIR" status --porcelain --untracked-files=all)" ] ||
	fail "kernel source working tree is dirty"
source_tree=$(git -C "$SOURCE_DIR" rev-parse HEAD^{tree} 2>/dev/null || true)
[ "$source_tree" = "$UML_KERNEL_FINAL_TREE" ] ||
	fail "kernel source tree is $source_tree; expected $UML_KERNEL_FINAL_TREE"

SOURCE_DIR=$(CDPATH= cd -- "$SOURCE_DIR" && pwd -P)
# Reject a nested output before creating it, so a refused path leaves nothing
# behind in the source tree. The physical-path checks after mkdir then cover a
# path that reaches the source tree through ".." or a symbolic link.
case "$BUILD_DIR" in
"$SOURCE_DIR"/*) fail "kernel output must be outside the source tree: $BUILD_DIR" ;;
esac
mkdir -p -- "$BUILD_DIR"
BUILD_DIR=$(CDPATH= cd -- "$BUILD_DIR" && pwd -P)
[ "$SOURCE_DIR" != "$BUILD_DIR" ] ||
	fail "kernel output must be outside the source tree"
case "$BUILD_DIR" in
"$SOURCE_DIR"/*) fail "kernel output must be outside the source tree: $BUILD_DIR" ;;
esac

command -v "$UML_KERNEL_MAKE" >/dev/null 2>&1 ||
	fail "make program is unavailable: $UML_KERNEL_MAKE"
command -v "$UML_KERNEL_HOST_CC" >/dev/null 2>&1 ||
	fail "host C compiler is unavailable: $UML_KERNEL_HOST_CC"
command -v "${UML_KERNEL_CROSS_COMPILE}gcc" >/dev/null 2>&1 ||
	fail "cross compiler is unavailable: ${UML_KERNEL_CROSS_COMPILE}gcc"

# Every kernel generates BTF. pahole encodes it at each vmlinux link and
# resolve_btfids links the static libelf; both come from the pinned
# kernel-host-tools prefix, never from PATH. Kconfig derives the BTF options
# from the pahole version, and 1.29 is the first release whose parallel
# encoding is always ordered.
pahole_help="build it with dependencies/build-kernel-host-tools.sh or set UML_KERNEL_PAHOLE"
[ -x "$UML_KERNEL_PAHOLE" ] ||
	fail "pahole is unavailable: $UML_KERNEL_PAHOLE ($pahole_help)"
pahole_version=$("$UML_KERNEL_PAHOLE" --version 2>/dev/null) ||
	fail "pahole does not run: $UML_KERNEL_PAHOLE ($pahole_help)"
case "$pahole_version" in
v[0-9]*.[0-9]*)
	pahole_major=${pahole_version#v}
	pahole_major=${pahole_major%%.*}
	pahole_minor=${pahole_version#v*.}
	pahole_minor=${pahole_minor%%[!0-9]*}
	;;
*) fail "unrecognized pahole version '$pahole_version': $UML_KERNEL_PAHOLE" ;;
esac
case "$pahole_major$pahole_minor" in
''|*[!0-9]*) fail "unrecognized pahole version '$pahole_version': $UML_KERNEL_PAHOLE" ;;
esac
[ "$pahole_major" -gt 1 ] || { [ "$pahole_major" -eq 1 ] && [ "$pahole_minor" -ge 29 ]; } ||
	fail "pahole $pahole_version is older than v1.29: $UML_KERNEL_PAHOLE ($pahole_help)"
for host_tool_file in include/libelf.h include/gelf.h include/elf.h lib/libelf.a; do
	[ -f "$UML_KERNEL_HOST_TOOLS_PREFIX/$host_tool_file" ] ||
		fail "kernel host tools lack $host_tool_file: $UML_KERNEL_HOST_TOOLS_PREFIX ($pahole_help)"
done

# Linux 6.18 uses __counted_by flexible arrays through type expressions. GCC
# and LLVM accept the attribute but must also compile those expressions, so
# diagnose that toolchain mismatch before a long Kbuild.
if ! printf '%s\n' \
	'#define __counted_by(member) __attribute__((__counted_by__(member)))' \
	'struct uml_counted_by_probe { int count; int values[] __counted_by(count); };' \
	'int uml_counted_by_probe(struct uml_counted_by_probe *probe) {' \
	'  return __builtin_types_compatible_p(__typeof__(probe->values), __typeof__(&(probe->values)[0]));' \
	'}' | "${UML_KERNEL_CROSS_COMPILE}gcc" -x c -Werror -c -o /dev/null - >/dev/null 2>&1; then
	fail "cross compiler lacks Linux 6.18 __counted_by type-expression support: ${UML_KERNEL_CROSS_COMPILE}gcc"
fi

[ -r "$CONFIG_FRAGMENTS" ] || fail "missing config fragment helper: $CONFIG_FRAGMENTS"
# shellcheck disable=SC1090
. "$CONFIG_FRAGMENTS"

run_make()
{
	# resolve_btfids asks pkg-config for libelf; only the pinned prefix may
	# answer, and the library path serves a host without pkg-config.
	set -- "HOSTCFLAGS=-I$UML_KERNEL_HOST_TOOLS_PREFIX/include" \
		"HOSTLDFLAGS=-L$UML_KERNEL_HOST_TOOLS_PREFIX/lib" \
		"PAHOLE=$UML_KERNEL_PAHOLE" "$@"
	for uml_kernel_tool in AR NM OBJCOPY OBJDUMP READELF STRIP; do
		eval "uml_kernel_tool_value=\${UML_KERNEL_$uml_kernel_tool:-}"
		if [ -n "$uml_kernel_tool_value" ]; then
			set -- "$uml_kernel_tool=$uml_kernel_tool_value" "$@"
		fi
	done
	# The Linux banner names the build user and host; every kernel is built
	# as kernarium@kernarium so it names neither the builder's account nor
	# machine. scripts/check-embedded-artifacts.py refuses any other pair.
	KBUILD_BUILD_USER=kernarium KBUILD_BUILD_HOST=kernarium \
		PKG_CONFIG_LIBDIR="$UML_KERNEL_HOST_TOOLS_PREFIX/lib/pkgconfig" \
		PKG_CONFIG_PATH= "$UML_KERNEL_MAKE" \
		-C "$SOURCE_DIR" "O=$BUILD_DIR" \
		ARCH=arm64 "CROSS_COMPILE=$UML_KERNEL_CROSS_COMPILE" \
		"HOSTCC=$UML_KERNEL_HOST_CC" "$@"
}

run_make defconfig
[ -f "$BUILD_DIR/.config" ] ||
	fail "defconfig did not produce $BUILD_DIR/.config"
uml_config_source="$SOURCE_DIR"
uml_config_file="$BUILD_DIR/.config"
uml_config_fragment="$CONFIG_DIR/hvf.fragment"
uml_kernel_config_apply || fail "cannot apply the HVF configuration overlay"
run_make olddefconfig
uml_kernel_config_verify "$BUILD_DIR/.config" "$CONFIG_DIR/hvf.fragment" ||
	fail "kernel configuration does not match its fragment"
python3 -B "$COMMON_ROOT/artifacts/verify-config-policy.py" \
	--config "$BUILD_DIR/.config" \
	--required "$CONFIG_DIR/hvf-required-builtins.txt" \
	--forbidden "$CONFIG_DIR/hvf-forbidden-options.txt" ||
	fail "the HVF kernel configuration violates its product policy"
run_make -j"$UML_KERNEL_JOBS"
[ -f "$BUILD_DIR/vmlinux" ] ||
	fail "Kbuild completed without producing $BUILD_DIR/vmlinux"
printf '%s\n' "built arm64 hvf 4k kernel: $BUILD_DIR/vmlinux"
