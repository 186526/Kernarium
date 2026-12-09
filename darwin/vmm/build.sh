#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Builds the monitor's Rust workspace for one Apple target and reduces its
# static library to one relocatable object that the emulator archive embeds.
#
# The object carries the platform tag of the xcframework slice it ends up in
# and exports only the entry points include/uml_hvf_vmm.h declares. The cargo
# target directory is the caller's, never one inside this source tree.
set -euo pipefail

fail()
{
	printf '%s\n' "darwin/vmm/build.sh: $*" >&2
	exit 1
}

usage()
{
	printf '%s\n' \
		"Usage: darwin/vmm/build.sh --target TRIPLE --min-version VERSION" \
		"                             --output PATH --build-dir PATH" \
		"                             [--platform macos|ios|ios-simulator]" \
		"" \
		"Builds -p vmm-ffi for TRIPLE and links its members into PATH: one" \
		"relocatable object exporting the four uml_hvf_vmm_ entry points." \
		"" \
		"Options:" \
		"  --target TRIPLE      aarch64-apple-darwin, aarch64-apple-ios or" \
		"                       aarch64-apple-ios-sim" \
		"  --platform NAME      Slice platform of the object (default: macos)" \
		"  --min-version VERSION  Deployment target recorded in the object" \
		"  --output PATH        Relocatable object to write" \
		"  --build-dir PATH     Directory that holds the cargo target tree;" \
		"                       defaults to HVF_VMM_BUILD_DIR" \
		"  -h, --help           Show this help"
}

triple=
platform=macos
min_version=
output=
build_dir=${HVF_VMM_BUILD_DIR:-}

while [ "$#" -gt 0 ]; do
	case "$1" in
	--target)
		[ "$#" -ge 2 ] || fail "--target requires a triple"
		triple=$2
		shift 2
		;;
	--platform)
		[ "$#" -ge 2 ] || fail "--platform requires macos, ios or ios-simulator"
		platform=$2
		shift 2
		;;
	--min-version)
		[ "$#" -ge 2 ] || fail "--min-version requires a version"
		min_version=$2
		shift 2
		;;
	--output)
		[ "$#" -ge 2 ] || fail "--output requires a path"
		output=$2
		shift 2
		;;
	--build-dir)
		[ "$#" -ge 2 ] || fail "--build-dir requires a path"
		build_dir=$2
		shift 2
		;;
	-h|--help)
		usage
		exit 0
		;;
	*) fail "unknown option: $1" ;;
	esac
done

[ -n "$triple" ] || fail "--target is required"
[ -n "$min_version" ] || fail "--min-version is required"
[ -n "$output" ] || fail "--output is required"
[ -n "$build_dir" ] || fail "--build-dir or HVF_VMM_BUILD_DIR is required"

case "$triple" in
aarch64-apple-darwin)
	expected_platform=macos
	sdk=macosx
	;;
aarch64-apple-ios)
	expected_platform=ios
	sdk=iphoneos
	;;
aarch64-apple-ios-sim)
	expected_platform=ios-simulator
	sdk=iphonesimulator
	;;
*)
	fail "unsupported target: $triple (expected aarch64-apple-darwin, aarch64-apple-ios or aarch64-apple-ios-sim)"
	;;
esac
[ "$platform" = "$expected_platform" ] ||
	fail "$triple is the $expected_platform slice, not $platform"

command -v xcrun >/dev/null 2>&1 || fail "xcrun is required to read the SDK version"
sdk_version=$(xcrun --sdk "$sdk" --show-sdk-version < /dev/null) ||
	fail "cannot read the $sdk SDK version"

case "$build_dir" in
/*) ;;
*) build_dir=$PWD/$build_dir ;;
esac
case "$output" in
/*) ;;
*) output=$PWD/$output ;;
esac

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$script_dir"

# The crates come from the vendor directory dependencies/build-vmm-vendor.sh
# writes, so the link runs without the registry or the network. The path is
# absolute because cargo reads it from the configuration, not from `--target-dir`.
vendor_dir=${HVF_VMM_VENDOR_DIR:-"$(CDPATH= cd -- "$script_dir/../.." && pwd)/.build/vmm-vendor"}
case "$vendor_dir" in
/*) ;;
*) vendor_dir=$PWD/$vendor_dir ;;
esac
[ -d "$vendor_dir" ] ||
	fail "$vendor_dir is absent; run dependencies/prepare.sh --archive-manifest dependencies/vmm/archives.tsv and then dependencies/build-vmm-vendor.sh"

# The iOS device slice links the decompiled hypervisor as a static library.
# Its checkout is a dependency source, and the archive beside it is built from
# that checkout on an Apple host; the library's own build script produces a
# shared object, so the archive is not something the checkout ships.
if [ "$triple" = aarch64-apple-ios ]; then
	dependency_source_root=${UML_DEPENDENCY_SOURCE_ROOT:-"$(CDPATH= cd -- "$script_dir/../.." && pwd)/external/sources"}
	case "$dependency_source_root" in
	/*) ;;
	*) dependency_source_root=$PWD/$dependency_source_root ;;
	esac
	hypervisor_source=$dependency_source_root/hypervisor
	# A missing checkout makes `find` exit non-zero, which `pipefail` would
	# turn into a silent exit; the empty answer is the case below reports.
	hypervisor_library=$(find "$hypervisor_source" -name libHypervisor.a -type f -print 2>/dev/null |
		head -n 1 || true)
	if [ -z "$hypervisor_library" ]; then
		{
			printf '%s\n' \
				"darwin/vmm/build.sh: $hypervisor_source holds no libHypervisor.a" \
				"Run dependencies/prepare.sh --product hvf-vmm to materialize the checkout," \
				"then build the archive in it on an Apple host, from its own directory." \
				"Its ios_build_lib.sh produces a shared Hypervisor, so the static" \
				"archive is one extra step:" \
				"  1. ./make_fixed_headers.sh  (needs the macOS SDK; it rewrites the" \
				"     Hypervisor.framework headers into fixed_hv_headers/Hypervisor/)" \
				"  2. xcrun -sdk iphoneos clang -c -fmodules -Os -g -target arm64-apple-ios14 \\" \
				"       -DUSE_EXTERNAL_HV_TRAP -Ifixed_hv_headers \\" \
				"       -Ifixed_hv_headers/Hypervisor hv.c userclient_hv_trap.m" \
				"  3. xcrun libtool -static -o libHypervisor.a hv.o userclient_hv_trap.o" \
				"The emulator's final link then needs -framework IOKit, because" \
				"userclient_hv_trap.m calls IOConnectTrap6."
		} >&2
		exit 1
	fi
	HVF_SYS_IOS_LIBRARY_DIR=$(dirname -- "$hypervisor_library")
	export HVF_SYS_IOS_LIBRARY_DIR
fi

mkdir -p -- "$build_dir"
# The staticlib joins the device layer that defines the four `darwin_uml_net_*`
# imports, so `net-sys` resolves them instead of compiling its stub.
NET_SYS_PROVIDER=linked cargo +1.85.0 build --release --locked --target "$triple" \
	--target-dir "$build_dir/target" \
	--config 'source.crates-io.replace-with="vendored-sources"' \
	--config "source.vendored-sources.directory=\"$vendor_dir\"" \
	-p vmm-ffi

archive=$build_dir/target/$triple/release/libhvf_vmm.a
[ -f "$archive" ] || fail "cargo did not produce $archive"

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/hvf-vmm-object.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

member_names=$work_dir/members.txt
ar t "$archive" > "$member_names"

# A Rust `staticlib` can carry two members with the same basename from
# different codegen units. `ar x` selects a member by name and always takes
# the first match, so each name is annotated with its occurrence in the
# archive and extracted with `ar xN`, which takes the N-th one. Each copy goes
# into its own directory, because a shared directory would let one silently
# overwrite the other. `__.SYMDEF*` is the archive's index rather than an
# object member.
armed_members=$work_dir/members-numbered.txt
awk '{ occurrence[$0] += 1; print occurrence[$0], $0 }' "$member_names" \
	> "$armed_members"

members=()
index=0
while read -r occurrence member; do
	case "$member" in
	__.SYMDEF*) continue ;;
	esac
	member_dir=$work_dir/$index
	mkdir -p "$member_dir"
	(cd "$member_dir" && ar xN "$occurrence" "$archive" "$member") ||
		fail "cannot extract occurrence $occurrence of $member from $archive"
	# GNU `ar` reports a missing member on stderr but still exits 0.
	[ -f "$member_dir/$member" ] ||
		fail "cannot extract occurrence $occurrence of $member from $archive"
	mv "$member_dir/$member" "$member_dir/$index-$member"
	members+=("$member_dir/$index-$member")
	index=$((index + 1))
done < "$armed_members"
[ "$index" -gt 0 ] || fail "$archive holds no object members"

total_members=$(wc -l < "$member_names" | tr -d ' ')
index_members=$(awk '/^__.SYMDEF/ { count += 1 } END { print count + 0 }' \
	"$member_names")
object_members=$((total_members - index_members))
[ "$index" -eq "$object_members" ] ||
	fail "extracted $index of $object_members object members from $archive"

# The object carries the four entry points and nothing else, so no Rust
# internal symbol reaches the archive the emulator links.
symbols_file=$work_dir/exports.txt
nm -g "$archive" |
	awk '$2 == "T" && $3 ~ /^_uml_hvf_vmm_/ { print $3 }' |
	LC_ALL=C sort -u > "$symbols_file"
for entry_point in create run stop destroy; do
	grep -qx "_uml_hvf_vmm_$entry_point" "$symbols_file" ||
		fail "$archive does not define _uml_hvf_vmm_$entry_point"
done
[ "$(wc -l < "$symbols_file" | tr -d ' ')" -eq 4 ] ||
	fail "$archive defines an unexpected uml_hvf_vmm_ entry point"

mkdir -p -- "$(dirname -- "$output")"
ld -r -o "$output" -arch arm64 \
	-platform_version "$platform" "$min_version" "$sdk_version" \
	-exported_symbols_list "$symbols_file" "${members[@]}"

# `ld -r` given an archive writes an empty object, so the result is checked
# rather than trusted.
[ -f "$output" ] || fail "ld did not write $output"
unexpected=$(nm -g "$output" | awk 'NF == 3 { print $3 }' |
	grep -v -x -F -f "$symbols_file" || true)
[ -z "$unexpected" ] || fail "$output also exports: $unexpected"
[ "$(wc -c < "$output" | tr -d ' ')" -ge 1024 ] ||
	fail "$output is empty"

printf '%s\n' "wrote $output"
