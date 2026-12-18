#!/bin/bash
set -euo pipefail

ios_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/http-manager-noproxy-check.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

mkdir -p "$tmp_dir/stubs"
cat > "$tmp_dir/stubs/Host+CoreDataClass.h" << 'EOF'
#import <Foundation/Foundation.h>
@interface Host : NSObject
@end
EOF

cat > "$tmp_dir/stubs/App+CoreDataClass.h" << 'EOF'
#import <Foundation/Foundation.h>
@interface App : NSObject
@end
EOF

cat > "$tmp_dir/stubs/Limelight.h" << 'EOF'
#pragma once
#define VIDEO_FORMAT_MASK_10BIT 0xAA00
#define SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION(x) ((x) >> 16)
const char *LiGetLaunchUrlQueryParameters(void);
EOF

cat > "$tmp_dir/stubs/TestPrefix.h" << 'EOF'
#import <Foundation/Foundation.h>
#import "Logger.h"
EOF

sdk_path="$(xcrun --sdk macosx --show-sdk-path)"

xcrun --sdk macosx clang -fobjc-arc -framework Foundation -framework Security -lxml2 \
    -DUIAlertController=NSObject \
    -include "$tmp_dir/stubs/TestPrefix.h" \
    -I "$sdk_path/usr/include/libxml2" \
    -I "$tmp_dir/stubs" \
    -I "$ios_root/Limelight/Network" \
    -I "$ios_root/Limelight/Stream" \
    -I "$ios_root/Limelight/Database" \
    -I "$ios_root/Limelight/Utility" \
    -I "$ios_root/Limelight/Crypto" \
    "$ios_root/Tests/HttpManagerNoProxyCheck.m" \
    "$ios_root/Limelight/Network/HttpManager.m" \
    "$ios_root/Limelight/Network/HttpRequest.m" \
    "$ios_root/Limelight/Network/HttpResponse.m" \
    "$ios_root/Limelight/Network/SLClipboardProtocol.m" \
    "$ios_root/Limelight/Network/ManualVideoSettings.m" \
    "$ios_root/Limelight/Network/SLMeshProvider.m" \
    "$ios_root/Limelight/Network/SLNetworkRouter.m" \
    "$ios_root/Limelight/Network/TailscaleState.m" \
    -o "$tmp_dir/check-http-manager-noproxy"

"$tmp_dir/check-http-manager-noproxy" "$ios_root"
