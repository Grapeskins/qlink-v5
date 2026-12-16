#!/bin/bash
set -euo pipefail
if [ "$#" -ne 2 ]; then
    echo "Usage: $0 /path/to/Debug-iphonesimulator/SideLantern.app simulator-udid" >&2
    exit 2
fi
check_root="$(cd "$(dirname "$0")/.." && pwd)"
check_dir="$(mktemp -d "${TMPDIR:-/tmp}/stream-settings-keyboard-check.XXXXXX")"
trap 'rm -rf "$check_dir"' EXIT
check_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
check_bundle="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$1/Info.plist")"
xcrun --sdk iphonesimulator clang -fobjc-arc -dynamiclib -arch arm64 -isysroot "$check_sdk" \
    -mios-simulator-version-min=15.0 -framework Foundation -framework UIKit -framework CoreGraphics \
    "$check_root/Tests/StreamSettingsKeyboardCheck.m" -o "$check_dir/check.dylib"
xcrun simctl install "$2" "$1"
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$check_dir/check.dylib" \
    xcrun simctl launch --console --terminate-running-process "$2" "$check_bundle" --sidelantern-stream-preview \
    | tee "$check_dir/output.log"
rg -q 'Stream settings keyboard checks passed:' "$check_dir/output.log"
