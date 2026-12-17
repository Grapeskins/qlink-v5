#!/bin/bash
set -euo pipefail

ios_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/easytier-check.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

xcrun --sdk macosx clang -fobjc-arc -framework Foundation -framework Security \
    -I "$ios_root/Limelight/Network" \
    "$ios_root/Tests/EasyTierCheck.m" \
    "$ios_root/Limelight/Network/SLMeshProvider.m" \
    "$ios_root/Limelight/Network/SLNetworkRouter.m" \
    "$ios_root/Limelight/Network/SLEasyTierState.m" \
    "$ios_root/Limelight/Network/SLEasyTierManager.m" \
    "$ios_root/Limelight/Network/SLEasyTierProvider.m" \
    -o "$tmp_dir/check-easytier"

"$tmp_dir/check-easytier" "$ios_root"
