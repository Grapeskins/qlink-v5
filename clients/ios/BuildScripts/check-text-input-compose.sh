#!/bin/bash
set -euo pipefail

ios_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/text-input-compose-check.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror \
    -DSL_TEXT_INPUT_NO_LIMELIGHT=1 \
    -framework Foundation \
    -I "$ios_root/Limelight/Input" \
    "$ios_root/Tests/TextInputComposeCheck.m" \
    "$ios_root/Limelight/Input/SLTextInputSender.m" \
    -o "$tmp_dir/check-text-input-compose"

"$tmp_dir/check-text-input-compose" "$ios_root"
