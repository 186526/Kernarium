#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Unpacks the monitor's Rust dependencies from archives that
# dependencies/prepare.sh authenticated into a directory cargo reads as its
# crates-io replacement. The script is offline: it consumes only the cache
# `prepare.sh --archive-manifest dependencies/vmm/archives.tsv` fills, and it
# installs into the ignored build tree rather than the source tree.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CACHE_ROOT=${UML_DEPENDENCY_CACHE:-"$ROOT_DIR/.build/dependency-cache"}
OUTPUT=${UML_VMM_VENDOR_DIR:-"$ROOT_DIR/.build/vmm-vendor"}
MANIFEST="$ROOT_DIR/dependencies/vmm/archives.tsv"
PREPARE="$ROOT_DIR/dependencies/prepare.sh"
VERIFY_ONLY=0

fail()
{
	printf '%s\n' "dependencies/build-vmm-vendor.sh: $*" >&2
	exit 1
}

usage()
{
	printf '%s\n' \
		"Usage: dependencies/build-vmm-vendor.sh [options]" \
		"" \
		"Unpacks the .crate archives darwin/vmm/Cargo.lock resolves into a" \
		"directory cargo uses in place of the crates-io registry." \
		"" \
		"Options:" \
		"  --cache PATH     Dependency cache holding the pinned archives" \
		"  --output PATH    Vendor directory (default: .build/vmm-vendor)" \
		"  --manifest PATH  Archive manifest (default: dependencies/vmm/archives.tsv)" \
		"  --verify         Verify the cache and an existing vendor directory" \
		"  -h, --help       Show this help" \
		"" \
		"Prepare the archives first:" \
		"  dependencies/prepare.sh --archive-manifest dependencies/vmm/archives.tsv"
}

while [ "$#" -gt 0 ]; do
	case "$1" in
	--cache)
		[ "$#" -ge 2 ] || fail "--cache requires a path"
		CACHE_ROOT=$2
		shift 2
		;;
	--output)
		[ "$#" -ge 2 ] || fail "--output requires a path"
		OUTPUT=$2
		shift 2
		;;
	--manifest)
		[ "$#" -ge 2 ] || fail "--manifest requires a path"
		MANIFEST=$2
		shift 2
		;;
	--verify)
		VERIFY_ONLY=1
		shift
		;;
	-h|--help)
		usage
		exit 0
		;;
	*) fail "unknown option: $1" ;;
	esac
done

command -v tar >/dev/null 2>&1 || fail "tar is required to unpack the archives"
[ -f "$MANIFEST" ] || fail "archive manifest is absent: $MANIFEST"
[ -d "$CACHE_ROOT/archives" ] || fail "dependency archive cache is absent: $CACHE_ROOT/archives"

# The manifest's url and sha256 columns are already validated by prepare.sh;
# this reads the name and identity of each row.
manifest_names()
{
	awk -F '\t' '$1 !~ /^#/ && $1 != "name" && $1 != "" { print $1 }' "$MANIFEST"
}

archive_sha()
{
	awk -F '\t' -v name="$1" '$1 == name { print $3 }' "$MANIFEST"
}

# The crate directory a row unpacks to: the archive name without `.crate`.
crate_dir()
{
	printf '%s\n' "${1%.crate}"
}

# The cache file prepare.sh writes for one row.
cached_archive()
{
	printf '%s\n' "$CACHE_ROOT/archives/$2-$1"
}

# Every vendor entry is a crate directory holding the checksum cargo compares
# against the lock's own record for that package.
verify_crate()
{
	crate=$1
	sha=$2
	directory=$OUTPUT/$crate
	checksum_file=$directory/.cargo-checksum.json
	[ -d "$directory" ] || fail "vendor entry is absent: $directory"
	[ -f "$checksum_file" ] || fail "vendor entry has no $checksum_file"
	recorded=$(awk -F '"' '{ for (i = 1; i < NF; i++) if ($i == "package") { print $(i + 2); exit } }' \
		"$checksum_file")
	[ "$recorded" = "$sha" ] ||
		fail "$checksum_file records ${recorded:-nothing}, not $sha"
}

verify_cache()
{
	"$PREPARE" --archive-manifest "$MANIFEST" --cache "$CACHE_ROOT" --verify ||
		fail "the archive cache does not hold the manifest's archives"
}

verify_output()
{
	[ -d "$OUTPUT" ] || fail "vendor directory is absent: $OUTPUT"
	# A name is `[A-Za-z0-9][A-Za-z0-9._+%~-]*` as prepare.sh validated it, so
	# word splitting finds one name per word.
	for name in $(manifest_names); do
		verify_crate "$(crate_dir "$name")" "$(archive_sha "$name")"
	done
}

"$PREPARE" --archive-manifest "$MANIFEST" --validate-manifest-only ||
	fail "the archive manifest is invalid: $MANIFEST"
verify_cache

if [ "$VERIFY_ONLY" -eq 1 ]; then
	verify_output
	printf '%s\n' "verified the vmm vendor directory: $OUTPUT"
	exit 0
fi

if [ -e "$OUTPUT" ] || [ -L "$OUTPUT" ]; then
	verify_output
	printf '%s\n' "reusing the verified vmm vendor directory: $OUTPUT"
	exit 0
fi

OUTPUT_PARENT=$(dirname -- "$OUTPUT")
mkdir -p -- "$OUTPUT_PARENT"
STAGE=$(mktemp -d "$OUTPUT_PARENT/.vmm-vendor.XXXXXX")
cleanup()
{
	if [ -n "${STAGE:-}" ] && [ -d "$STAGE" ]; then
		rm -rf -- "$STAGE"
	fi
}
trap cleanup EXIT HUP INT TERM

for name in $(manifest_names); do
	sha=$(archive_sha "$name")
	archive=$(cached_archive "$name" "$sha")
	crate=$(crate_dir "$name")
	[ -f "$archive" ] || fail "cached dependency archive is absent: $archive"
	unpack=$STAGE/unpack-$crate
	mkdir -p -- "$unpack"
	tar -xzf "$archive" -C "$unpack" ||
		fail "cannot unpack $archive"
	[ -d "$unpack/$crate" ] ||
		fail "$archive does not hold the $crate directory"
	[ "$(ls -A "$unpack" | wc -l | tr -d ' ')" -eq 1 ] ||
		fail "$archive holds more than the $crate directory"
	mv -- "$unpack/$crate" "$STAGE/$crate"
	rmdir -- "$unpack"
	printf '{"files":{},"package":"%s"}' "$sha" >"$STAGE/$crate/.cargo-checksum.json"
done

# The staged tree is published only once every entry is complete.
mv -- "$STAGE" "$OUTPUT"
STAGE=
verify_output
printf '%s\n' "wrote the vmm vendor directory: $OUTPUT"
