#!/bin/bash
set -euo pipefail
if [ "$#" -ne 2 ]; then
    echo "Usage: $0 /path/to/Debug-iphonesimulator/Moonlight.app simulator-udid" >&2
    exit 2
fi
push_check_root="$(cd "$(dirname "$0")/.." && pwd)"
push_check_dir="$(mktemp -d "${TMPDIR:-/tmp}/device-detail-push-check.XXXXXX")"
trap 'rm -rf "$push_check_dir"' EXIT
push_check_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
push_check_bundle="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$1/Info.plist")"
xcrun --sdk iphonesimulator clang -fobjc-arc -dynamiclib -arch arm64 -isysroot "$push_check_sdk" \
    -mios-simulator-version-min=15.0 -framework Foundation -framework UIKit -framework CoreGraphics \
    "$push_check_root/Tests/DeviceDetailPushCheck.m" -o "$push_check_dir/check.dylib"
xcrun simctl install "$2" "$1"
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$push_check_dir/check.dylib" \
    xcrun simctl launch --console --terminate-running-process "$2" "$push_check_bundle" --sidelantern-device-list-preview \
    | tee "$push_check_dir/output.log"
rg -q 'Device detail push runtime checks passed:' "$push_check_dir/output.log"
