#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# The guards a HVF kernel build runs before Kbuild: the line metadata must load
# its tree identity, a mismatched source tree is reported by name, and an
# output directory nested in the source tree is refused before it is created.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
LINE_ROOT="$ROOT_DIR/kernel/hvf-6.18"
BUILD_SCRIPT="$LINE_ROOT/build/build-kernel.sh"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/uml-hvf-build-guards.XXXXXX")
trap 'rm -rf -- "$TEST_ROOT"' EXIT HUP INT TERM

TEST_NAME=test_hvf_build_kernel_guards.sh
. "$(dirname -- "$0")/../support/expect.sh"

# The build refuses a non-Linux host before any guard runs.
[ "$(uname -s)" = Linux ] || exit 77
command -v git >/dev/null 2>&1 || fail "git is required"

# A developer's environment must not decide which gate a case reaches.
unset UML_KERNEL_MAKE UML_KERNEL_CROSS_COMPILE UML_KERNEL_HOST_CC
unset UML_KERNEL_HOST_TOOLS_PREFIX UML_KERNEL_PAHOLE UML_KERNEL_JOBS

export HOME="$TEST_ROOT/home"
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=probe GIT_AUTHOR_EMAIL=probe@example.invalid
export GIT_COMMITTER_NAME=probe GIT_COMMITTER_EMAIL=probe@example.invalid
mkdir -p "$HOME"

SOURCE="$TEST_ROOT/source"
mkdir -p "$SOURCE"
printf '%s\n' 'VERSION = 6' >"$SOURCE/Makefile"
git -C "$SOURCE" init --quiet
git -C "$SOURCE" add Makefile
git -C "$SOURCE" commit --quiet -m 'fixture: kernel source'
SOURCE_TREE=$(git -C "$SOURCE" rev-parse HEAD^{tree})
SOURCE=$(CDPATH= cd -- "$SOURCE" && pwd -P)

EXPECTED_TREE=$(sed -n "s/^UML_KERNEL_FINAL_TREE='\(.*\)'/\1/p" "$LINE_ROOT/patches/metadata.env")
[ -n "$EXPECTED_TREE" ] || fail "the line metadata has no UML_KERNEL_FINAL_TREE"
[ "$SOURCE_TREE" != "$EXPECTED_TREE" ] || fail "the fixture tree must differ from the line's"

run_script()
{
	script=$1
	label=$2
	shift 2
	set +e
	"$script" "$@" >"$TEST_ROOT/$label.out" 2>"$TEST_ROOT/$label.err"
	rc=$?
	set -e
}

# A: a mismatched source tree is refused by name, and the metadata is loaded
# rather than left unset.
run_script "$BUILD_SCRIPT" a --source "$SOURCE" --build "$TEST_ROOT/build-a"
[ "$rc" -eq 1 ] || fail "a mismatched source tree exited $rc, expected 1"
grep -F "kernel source tree is" "$TEST_ROOT/a.err" >/dev/null ||
	fail "the tree mismatch was not reported"
grep -F "$EXPECTED_TREE" "$TEST_ROOT/a.err" >/dev/null ||
	fail "the tree mismatch did not name the line's tree"
if grep -F "parameter not set" "$TEST_ROOT/a.err" >/dev/null; then
	fail "the tree guard read an unset metadata variable"
fi

# B: with the line's tree identity in place, the build passes the tree guard and
# stops at the cross compiler gate.
COPY_LINE_ROOT="$TEST_ROOT/repo/kernel/hvf-6.18"
mkdir -p "$COPY_LINE_ROOT" "$TEST_ROOT/repo/kernel"
cp -R "$LINE_ROOT/build" "$LINE_ROOT/config" "$LINE_ROOT/patches" "$COPY_LINE_ROOT/"
ln -s "$ROOT_DIR/kernel/common" "$TEST_ROOT/repo/kernel/common"
sed -e "s/^UML_KERNEL_FINAL_TREE=.*/UML_KERNEL_FINAL_TREE='$SOURCE_TREE'/" \
	-e "s/^UML_KERNEL_UPSTREAM_TREE=.*/UML_KERNEL_UPSTREAM_TREE='$SOURCE_TREE'/" \
	"$COPY_LINE_ROOT/patches/metadata.env" >"$TEST_ROOT/metadata.env"
mv -- "$TEST_ROOT/metadata.env" "$COPY_LINE_ROOT/patches/metadata.env"
UML_KERNEL_CROSS_COMPILE=/nonexistent/uml-
export UML_KERNEL_CROSS_COMPILE
run_script "$COPY_LINE_ROOT/build/build-kernel.sh" b \
	--source "$SOURCE" --build "$TEST_ROOT/build-b"
[ "$rc" -eq 1 ] || fail "the aligned tree exited $rc, expected 1"
grep -F 'kernel/hvf-6.18/build/build-kernel.sh: ' "$TEST_ROOT/b.err" >/dev/null ||
	fail "the build did not report a named failure"
if grep -F "kernel source tree is" "$TEST_ROOT/b.err" >/dev/null; then
	fail "the aligned tree was still reported as a mismatch"
fi
grep -F "cross compiler is unavailable" "$TEST_ROOT/b.err" >/dev/null ||
	fail "the aligned tree did not reach the cross compiler gate"
unset UML_KERNEL_CROSS_COMPILE

# C: an output directory nested in the source tree is refused, and nothing is
# created inside it; a sibling path that merely shares the prefix still passes.
run_script "$COPY_LINE_ROOT/build/build-kernel.sh" c1 \
	--source "$SOURCE" --build "$SOURCE/out"
[ "$rc" -eq 1 ] || fail "a nested output directory exited $rc, expected 1"
grep -F "kernel output must be outside the source tree" "$TEST_ROOT/c1.err" >/dev/null ||
	fail "the nested output directory was not refused"
[ ! -e "$SOURCE/out" ] || fail "the refused output directory was created"
run_script "$COPY_LINE_ROOT/build/build-kernel.sh" c2 \
	--source "$SOURCE" --build "$SOURCE"
[ "$rc" -eq 1 ] || fail "an output equal to the source tree exited $rc, expected 1"
grep -F "kernel output must be outside the source tree" "$TEST_ROOT/c2.err" >/dev/null ||
	fail "an output equal to the source tree was not refused"
run_script "$COPY_LINE_ROOT/build/build-kernel.sh" c3 \
	--source "$SOURCE" --build "$SOURCE-out"
if grep -F "outside the source tree" "$TEST_ROOT/c3.err" >/dev/null; then
	fail "a sibling output directory sharing the prefix was refused"
fi
[ -z "$(git -C "$SOURCE" status --porcelain --untracked-files=all)" ] ||
	fail "the refused paths left output inside the source tree"

# D: removing the metadata source reproduces the unset-variable failure, so the
# guard above is what makes A and B possible.
MISSING_LINE_ROOT="$TEST_ROOT/repo2/kernel/hvf-6.18"
mkdir -p "$MISSING_LINE_ROOT" "$TEST_ROOT/repo2/kernel"
cp -R "$LINE_ROOT/build" "$LINE_ROOT/config" "$LINE_ROOT/patches" "$MISSING_LINE_ROOT/"
ln -s "$ROOT_DIR/kernel/common" "$TEST_ROOT/repo2/kernel/common"
sed -e '/^\[ -r "\$METADATA" \]/d' -e '/^\. "\$METADATA"$/d' \
	"$MISSING_LINE_ROOT/build/build-kernel.sh" >"$TEST_ROOT/build-kernel-without-metadata.sh"
mv -- "$TEST_ROOT/build-kernel-without-metadata.sh" \
	"$MISSING_LINE_ROOT/build/build-kernel.sh"
chmod +x "$MISSING_LINE_ROOT/build/build-kernel.sh"
run_script "$MISSING_LINE_ROOT/build/build-kernel.sh" d \
	--source "$SOURCE" --build "$TEST_ROOT/build-d"
[ "$rc" -ne 0 ] || fail "the build without the metadata source was accepted"
grep -F "UML_KERNEL_FINAL_TREE:" "$TEST_ROOT/d.err" >/dev/null ||
	fail "the missing metadata source did not surface as an unset tree variable"
if grep -F "kernel source tree is" "$TEST_ROOT/d.err" >/dev/null; then
	fail "the missing metadata source still reached the tree guard"
fi

printf '%s\n' "hvf kernel build guard tests passed"
