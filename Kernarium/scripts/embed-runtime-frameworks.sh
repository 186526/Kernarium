#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Embed the runtime frameworks the product loads, for the SDK being built.
#
# usage: embed-runtime-frameworks.sh
#
# An Embed Frameworks entry is copied for every build of the target and cannot
# be conditioned on a build setting, so a product whose runtimes differ per
# build embeds them here instead. The product is the deployment floor, the
# same input the loader compiles against: a floor below 26.0 is the 16.0
# product, whose one runtime is `KRuntime_16_6_18_4K` and which builds for the
# device alone; every other floor is the 26.0 product, which loads
# `KRuntime_6_18_4K` or `KRuntime_Android_6_18_4K` and builds for both SDKs.
# The names are the runtime build's (Kernarium/Runtime/CMakeLists.txt), and
# `GuestHost/Sources/KernariumRuntimeLoader.mm` derives the one framework it
# opens from the same floor, so a product cannot embed one runtime and ask for
# another.
#
# Each framework is embedded by embed-device-framework.sh, which copies this
# SDK's slice, signs it, and leaves an unchanged one alone. The 16.0 runtime is
# packaged for the device alone, so a Simulator build of it embeds nothing; a
# 26.0 runtime missing the slice of the SDK being built fails the build here,
# where the loader would otherwise refuse to start a guest.
set -eu

fail()
{
	printf '%s\n' "embed-runtime-frameworks.sh: $*" >&2
	exit 1
}

[ -n "${TARGET_BUILD_DIR:-}" ] && [ -n "${FRAMEWORKS_FOLDER_PATH:-}" ] &&
	[ -n "${TARGET_TEMP_DIR:-}" ] || fail "run it from an Xcode build phase"
[ -n "${IPHONEOS_DEPLOYMENT_TARGET:-}" ] ||
	fail "IPHONEOS_DEPLOYMENT_TARGET names the product, and is not set"

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
FRAMEWORKS="$HERE/../../.build/kernarium-xcframeworks"

FLOOR_MAJOR=${IPHONEOS_DEPLOYMENT_TARGET%%.*}
case "$FLOOR_MAJOR" in
'' | *[!0-9]*) fail "IPHONEOS_DEPLOYMENT_TARGET '$IPHONEOS_DEPLOYMENT_TARGET' names no release" ;;
esac
# The 16.0 runtime is packaged for the device alone, so a Simulator build of it
# embeds nothing; the 26.0 runtimes have a slice for each SDK, and one missing
# from a build that asks for it is a packaging step that did not run.
if [ "$FLOOR_MAJOR" -lt 26 ]; then
	RUNTIME_NAMES=KRuntime_16_6_18_4K
	RUNTIME_MODE=
else
	RUNTIME_NAMES="KRuntime_6_18_4K KRuntime_Android_6_18_4K"
	RUNTIME_MODE=--sdk-slice
fi

for name in $RUNTIME_NAMES; do
	"$HERE/embed-device-framework.sh" $RUNTIME_MODE \
		"$FRAMEWORKS/$name.xcframework" ||
		fail "$name is not packaged: run Kernarium/scripts/package-ios-frameworks.sh for this product"
done
