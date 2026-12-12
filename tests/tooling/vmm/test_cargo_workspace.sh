#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Check the HVF Rust workspace in darwin/vmm: formatting, the lint set the
# whole workspace must stay clean under, the documentation it publishes, and
# the unit tests that need no hypervisor. A host without cargo, the pinned
# toolchain, rustfmt or clippy skips the test, and so does a tree whose
# workspace does not exist yet.
set -eu

REPOSITORY=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
WORKSPACE=$REPOSITORY/darwin/vmm
TEST_NAME=test_cargo_workspace.sh

fail()
{
	printf '%s\n' "$TEST_NAME: $*" >&2
	exit 1
}

skip()
{
	printf '%s\n' "$TEST_NAME: SKIP: $*" >&2
	exit 77
}

[ -f "$WORKSPACE/Cargo.toml" ] || skip "$WORKSPACE/Cargo.toml is absent"
CARGO=${CARGO:-cargo}
command -v "$CARGO" >/dev/null 2>&1 || skip "cargo is not installed"

# The workspace pins its toolchain in rust-toolchain.toml. A rustup-managed
# cargo selects a pin by itself only when the checkout is the current
# directory tree, so name the pinned toolchain explicitly.
TOOLCHAIN=
if [ -f "$WORKSPACE/rust-toolchain.toml" ]; then
	TOOLCHAIN=$(
		sed -n 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
			"$WORKSPACE/rust-toolchain.toml" | head -n 1
	)
fi

run_cargo()
{
	if [ -n "$TOOLCHAIN" ]; then
		"$CARGO" "+$TOOLCHAIN" "$@"
	else
		"$CARGO" "$@"
	fi
}

run_cargo --version >/dev/null 2>&1 ||
	skip "rust-toolchain.toml pins $TOOLCHAIN, which is not installed"
run_cargo fmt --version >/dev/null 2>&1 || skip "the rustfmt component is absent"
run_cargo clippy --version >/dev/null 2>&1 ||
	skip "the clippy component is absent"

cd "$WORKSPACE"
CARGO_TERM_COLOR=never
export CARGO_TERM_COLOR
# cargo would otherwise build into ./target inside the checkout, which leaves an
# untracked tree that fails the patch-series and embedded-artifact checks. The
# tooling suite exports TMPDIR for this test; a manual run falls back to /tmp.
CARGO_TARGET_DIR=${TMPDIR:-/tmp}/cargo-target
export CARGO_TARGET_DIR

printf '%s\n' "$TEST_NAME: cargo fmt --check"
run_cargo fmt --check || fail "cargo fmt --check reported unformatted sources"

printf '%s\n' "$TEST_NAME: cargo clippy --workspace --locked -- -D warnings"
run_cargo clippy --workspace --locked -- -D warnings ||
	fail "cargo clippy reported a warning"

# rustdoc ships with rustc, so this needs no component the host may lack. A doc
# warning fails the check: a link to a private item or an unresolved name is a
# defect of the published documentation, and nothing else in the suite reads it.
# The subshell keeps the setting off the test run's doctest phase below, where
# it would report a doc warning as a test failure. A prefix assignment does not
# do that here: bash before 5.1 leaves the variable set after a function call,
# and macOS ships bash 3.2 as /bin/sh.
printf '%s\n' "$TEST_NAME: cargo doc --workspace --locked --no-deps"
(
	RUSTDOCFLAGS="-D warnings"
	export RUSTDOCFLAGS
	run_cargo doc --workspace --locked --no-deps
) || fail "cargo doc reported a warning"

printf '%s\n' "$TEST_NAME: cargo test --locked"
run_cargo test --locked || fail "cargo test failed"
