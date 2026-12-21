#!/bin/bash
set -euo pipefail

ios_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/native-touch-check.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror \
    -DSL_NATIVE_TOUCH_NO_UIKIT=1 \
    -DSL_NATIVE_TOUCH_NO_LIMELIGHT=1 \
    -framework Foundation -framework CoreGraphics \
    -I "$ios_root/Limelight/Input" \
    "$ios_root/Tests/NativeTouchCheck.m" \
    "$ios_root/Limelight/Input/NativeTouchHandler.m" \
    -o "$tmp_dir/check-native-touch"

"$tmp_dir/check-native-touch"
