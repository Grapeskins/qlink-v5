#!/bin/bash
set -euo pipefail

ios_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/network-router-check.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

xcrun --sdk macosx clang -fobjc-arc -framework Foundation \
    -I "$ios_root/Limelight/Network" \
    "$ios_root/Tests/NetworkRouterCheck.m" \
    "$ios_root/Limelight/Network/SLMeshProvider.m" \
    "$ios_root/Limelight/Network/SLNetworkRouter.m" \
    "$ios_root/Limelight/Network/TailscaleState.m" \
    -o "$tmp_dir/check-network-router"

"$tmp_dir/check-network-router"
