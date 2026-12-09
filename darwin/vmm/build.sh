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

mkdir -p -- "$build_dir"
cargo +1.85.0 build --release --locked --target "$triple" \
	--target-dir "$build_dir/target" -p vmm-ffi

archive=$build_dir/target/$triple/release/libhvf_vmm.a
[ -f "$archive" ] || fail "cargo did not produce $archive"

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/hvf-vmm-object.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

# `ar x` selects members by name, so a member name that appears twice would
# make the extraction ambiguous. rustc names each member after its crate,
# codegen unit and metadata hash, so this only fires on a library the script
# cannot take apart faithfully.
member_names=$work_dir/members.txt
ar t "$archive" > "$member_names"
duplicates=$(sed -n 's/^\(.*\)$/\1/p' "$member_names" | LC_ALL=C sort | uniq -d)
[ -z "$duplicates" ] || fail "$archive repeats a member name: $duplicates"

# Every member is extracted into its own directory. A shared directory would
# let one member overwrite another that has the same basename.
members=()
index=0
while IFS= read -r member; do
	case "$member" in
	__.SYMDEF*) continue ;;
	esac
	member_dir=$work_dir/$index
	mkdir -p "$member_dir"
	(cd "$member_dir" && ar x "$archive" "$member") ||
		fail "cannot extract $member from $archive"
	members+=("$member_dir/$member")
	index=$((index + 1))
done < "$member_names"
[ "${#members[@]}" -gt 0 ] || fail "$archive holds no object members"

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
