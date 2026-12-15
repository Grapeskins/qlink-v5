#!/bin/bash
set -euo pipefail

fast_p2p_root="$(cd "$(dirname "$0")/.." && pwd)"
fast_p2p_check_dir="$(mktemp -d "${TMPDIR:-/tmp}/tailscale-fast-p2p-check.XXXXXX")"
trap 'rm -rf "$fast_p2p_check_dir"' EXIT

xcrun --sdk macosx clang -fobjc-arc -framework Foundation \
    -I "$fast_p2p_root/Limelight/Network" \
    "$fast_p2p_root/Tests/TailscaleFastP2PUXCheck.m" \
    "$fast_p2p_root/Limelight/Network/SLMeshProvider.m" \
    "$fast_p2p_root/Limelight/Network/TailscaleState.m" \
    -o "$fast_p2p_check_dir/check-fast-p2p"

"$fast_p2p_check_dir/check-fast-p2p" "$fast_p2p_root"

xcrun --sdk macosx clang -fobjc-arc -framework Foundation \
    -I "$fast_p2p_root/Limelight/Network" \
    "$fast_p2p_root/Tests/TailscaleStateCheck.m" \
    "$fast_p2p_root/Limelight/Network/SLMeshProvider.m" \
    "$fast_p2p_root/Limelight/Network/TailscaleState.m" \
    -o "$fast_p2p_check_dir/check-state"

"$fast_p2p_check_dir/check-state"
