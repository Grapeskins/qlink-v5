#!/bin/bash
set -euo pipefail

ios_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/app-settings-check.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

xcrun --sdk macosx clang -fobjc-arc -framework Foundation \
    -I "$ios_root/Limelight/Utility" \
    "$ios_root/Tests/AppSettingsCheck.m" \
    "$ios_root/Limelight/Utility/SLLanguageManager.m" \
    "$ios_root/Limelight/Utility/SLDiagnosticsLog.m" \
    "$ios_root/Limelight/Utility/Logger.m" \
    -o "$tmp_dir/check-app-settings"

"$tmp_dir/check-app-settings" "$ios_root"
