#!/bin/bash
set -euo pipefail

ios_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/bg-resume-check.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

mkdir -p "$tmp_dir/stubs"
cat > "$tmp_dir/stubs/Host+CoreDataClass.h" << 'EOF'
#import <Foundation/Foundation.h>
@interface Host : NSObject
@end
EOF
cat > "$tmp_dir/stubs/TestPrefix.h" << 'EOF'
#import <Foundation/Foundation.h>
#import "Logger.h"
EOF

xcrun --sdk macosx clang -fobjc-arc -framework Foundation -framework Security \
    -DUIAlertController=NSObject \
    -include "$tmp_dir/stubs/TestPrefix.h" \
    -I "$tmp_dir/stubs" \
    -I "$ios_root/Limelight/Stream" \
    -I "$ios_root/Limelight/Network" \
    -I "$ios_root/Limelight/Database" \
    -I "$ios_root/Limelight/Utility" \
    "$ios_root/Tests/BackgroundResumeCheck.m" \
    "$ios_root/Limelight/Stream/SLStreamBackgroundStateMachine.m" \
    "$ios_root/Limelight/Stream/StreamConfiguration.m" \
    "$ios_root/Limelight/Network/SLMeshProvider.m" \
    "$ios_root/Limelight/Network/SLNetworkRouter.m" \
    "$ios_root/Limelight/Network/TailscaleState.m" \
    "$ios_root/Limelight/Network/TailscaleManager.m" \
    "$ios_root/Limelight/Network/SLEasyTierState.m" \
    "$ios_root/Limelight/Network/SLEasyTierManager.m" \
    -o "$tmp_dir/check-bg-resume"

"$tmp_dir/check-bg-resume" "$ios_root"
