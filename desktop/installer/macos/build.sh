#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DESKTOP_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPO_DIR="$(cd "$DESKTOP_DIR/.." && pwd)"

ELECTRON_APP="$DESKTOP_DIR/node_modules/electron/dist/Electron.app"
ENGINE_APP="$REPO_DIR/cmake-build-sidelantern/Sunshine.app"
TSNET_BIN="$DESKTOP_DIR/native/tsnet/bin/side-lantern-tsnet"
EASYTIER_BIN="$DESKTOP_DIR/native/easytier/bin/side-lantern-easytier"
PLAYER_BIN="$REPO_DIR/cmake-build-player/sidelantern-player"
PLAYER_BIN_EXPLICIT=0
OUTPUT_DIR="$DESKTOP_DIR/dist/macos"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
SKIP_CODESIGN=0
NOTARIZE_PROFILE=""
CREATE_DMG=1
MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
export MACOSX_DEPLOYMENT_TARGET

usage() {
  cat <<'EOF'
Usage: build.sh [options]
  --electron-app <path>     Path to Electron.app (default: desktop/node_modules/electron/dist/Electron.app)
  --engine-app <path>       Path to built Sunshine.app (default: cmake-build-sidelantern/Sunshine.app)
  --tsnet-bin <path>        Path to side-lantern-tsnet (default: desktop/native/tsnet/bin/side-lantern-tsnet)
  --easytier-bin <path>     Path to side-lantern-easytier (default: desktop/native/easytier/bin/side-lantern-easytier)
  --player-bin <path>       Path to sidelantern-player (default: cmake-build-player/sidelantern-player, optional)
  --output-dir <path>       Output directory (default: desktop/dist/macos)
  --sign-identity <id>      Signing identity (or set SIGN_IDENTITY env; auto-detects Developer ID / Apple Development by default)
  --skip-codesign           Use ad-hoc signing (-) for local Apple Silicon testing
  --notarize-profile <name> Keychain profile name for `xcrun notarytool submit` (requires --sign-identity)
  --no-dmg                  Build SideLantern.app only without creating a .dmg
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --electron-app) ELECTRON_APP="$2"; shift 2 ;;
    --engine-app) ENGINE_APP="$2"; shift 2 ;;
    --tsnet-bin) TSNET_BIN="$2"; shift 2 ;;
    --easytier-bin) EASYTIER_BIN="$2"; shift 2 ;;
    --player-bin) PLAYER_BIN="$2"; PLAYER_BIN_EXPLICIT=1; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --sign-identity) SIGN_IDENTITY="$2"; shift 2 ;;
    --skip-codesign) SKIP_CODESIGN=1; shift ;;
    --notarize-profile) NOTARIZE_PROFILE="$2"; shift 2 ;;
    --no-dmg) CREATE_DMG=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

require_arm64() {
  local binary="$1"
  local archs
  archs="$(lipo -archs "$binary")"
  if [[ "$archs" != *arm64* ]]; then
    echo "Expected arm64 binary at $binary (got: $archs)" >&2
    exit 1
  fi
}

[[ -d "$ELECTRON_APP" ]] || { echo "Missing Electron.app: $ELECTRON_APP" >&2; exit 1; }
[[ -x "$ENGINE_APP/Contents/MacOS/Sunshine" ]] || { echo "Missing Sunshine binary: $ENGINE_APP/Contents/MacOS/Sunshine" >&2; exit 1; }
[[ -f "$ENGINE_APP/Contents/Resources/assets/apps.json" ]] || { echo "Missing Sunshine assets/apps.json in $ENGINE_APP" >&2; exit 1; }
[[ -x "$TSNET_BIN" ]] || { echo "Missing side-lantern-tsnet binary: $TSNET_BIN" >&2; exit 1; }
[[ -x "$EASYTIER_BIN" ]] || { echo "Missing side-lantern-easytier binary: $EASYTIER_BIN" >&2; exit 1; }

require_arm64 "$ELECTRON_APP/Contents/MacOS/Electron"
require_arm64 "$ENGINE_APP/Contents/MacOS/Sunshine"
require_arm64 "$TSNET_BIN"
require_arm64 "$EASYTIER_BIN"

INCLUDE_PLAYER=0
if [[ -x "$PLAYER_BIN" ]]; then
  require_arm64 "$PLAYER_BIN"
  INCLUDE_PLAYER=1
elif [[ "$PLAYER_BIN_EXPLICIT" -eq 1 ]]; then
  echo "Missing sidelantern-player binary: $PLAYER_BIN" >&2
  exit 1
else
  echo "Warning: sidelantern-player not found at $PLAYER_BIN; bundling without native player."
fi

VERSION="$(node -p "require('$DESKTOP_DIR/package.json').version")"
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

APP_BUNDLE="$OUTPUT_DIR/SideLantern.app"
DMG_PATH="$OUTPUT_DIR/SideLantern-${VERSION}-arm64.dmg"
DMG_STAGE="$(mktemp -d /tmp/sidelantern-dmg.XXXXXX)"
cleanup() {
  rm -rf "$DMG_STAGE"
}
trap cleanup EXIT

rm -rf "$APP_BUNDLE" "$DMG_PATH" "$DMG_STAGE"

echo "Staging SideLantern.app ($VERSION)..."
ditto "$ELECTRON_APP" "$APP_BUNDLE"
mv "$APP_BUNDLE/Contents/MacOS/Electron" "$APP_BUNDLE/Contents/MacOS/SideLantern"
rm -f "$APP_BUNDLE/Contents/Resources/default_app.asar"

rename_helper() {
  local old_name="$1"
  local new_name="$2"
  local bundle_id="$3"
  local old_app="$APP_BUNDLE/Contents/Frameworks/${old_name}.app"
  local new_app="$APP_BUNDLE/Contents/Frameworks/${new_name}.app"
  if [[ ! -d "$old_app" ]]; then
    return
  fi
  mv "$old_app" "$new_app"
  if [[ -f "$new_app/Contents/MacOS/${old_name}" ]]; then
    mv "$new_app/Contents/MacOS/${old_name}" "$new_app/Contents/MacOS/${new_name}"
  fi
  local helper_plist="$new_app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $new_name" "$helper_plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string $new_name" "$helper_plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleName $new_name" "$helper_plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :CFBundleName string $new_name" "$helper_plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $new_name" "$helper_plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $new_name" "$helper_plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle_id" "$helper_plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $bundle_id" "$helper_plist"
}

rename_helper "Electron Helper" "SideLantern Helper" "com.sidelantern.desktop.helper"
rename_helper "Electron Helper (GPU)" "SideLantern Helper (GPU)" "com.sidelantern.desktop.helper.GPU"
rename_helper "Electron Helper (Plugin)" "SideLantern Helper (Plugin)" "com.sidelantern.desktop.helper.Plugin"
rename_helper "Electron Helper (Renderer)" "SideLantern Helper (Renderer)" "com.sidelantern.desktop.helper.Renderer"

rewrite_macho_uuid() {
  local binary="$1"
  local seed="$2"
  /usr/bin/python3 - "$binary" "$seed" <<'PY'
import struct, sys, uuid

path, seed = sys.argv[1], sys.argv[2]
new_uuid = uuid.uuid5(uuid.NAMESPACE_DNS, seed).bytes

with open(path, 'r+b') as f:
    data = f.read(32)
    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack('<IIIIIIII', data)
    if magic != 0xFEEDFACF:
        raise RuntimeError(f'Unsupported Mach-O magic 0x{magic:x} in {path}')
    offset = 32
    found = False
    for _ in range(ncmds):
        f.seek(offset)
        cmd, cmdsize = struct.unpack('<II', f.read(8))
        if cmd == 0x1B and cmdsize == 24:  # LC_UUID
            f.seek(offset + 8)
            f.write(new_uuid)
            found = True
            break
        offset += cmdsize
    if not found:
        raise RuntimeError(f'LC_UUID load command not found in {path}')
PY
}

echo "Assigning unique Mach-O LC_UUIDs to SideLantern binaries..."
rewrite_macho_uuid "$APP_BUNDLE/Contents/MacOS/SideLantern" "com.sidelantern.desktop/$VERSION/SideLantern"
for helper_name in "SideLantern Helper" "SideLantern Helper (GPU)" "SideLantern Helper (Plugin)" "SideLantern Helper (Renderer)"; do
  helper_bin="$APP_BUNDLE/Contents/Frameworks/${helper_name}.app/Contents/MacOS/${helper_name}"
  if [[ -f "$helper_bin" ]]; then
    rewrite_macho_uuid "$helper_bin" "com.sidelantern.desktop/$VERSION/$helper_name"
  fi
done

APP_RESOURCES="$APP_BUNDLE/Contents/Resources/app"
mkdir -p "$APP_RESOURCES"
cp "$DESKTOP_DIR/package.json" "$DESKTOP_DIR/main.cjs" "$DESKTOP_DIR/preload.cjs" "$DESKTOP_DIR/pairing-popup-preload.cjs" "$APP_RESOURCES/"
ditto "$DESKTOP_DIR/assets" "$APP_RESOURCES/assets"
ditto "$DESKTOP_DIR/lib" "$APP_RESOURCES/lib"
ditto "$DESKTOP_DIR/renderer" "$APP_RESOURCES/renderer"
rm -f "$APP_RESOURCES/renderer/app.test.cjs"

if [[ -f "$DESKTOP_DIR/assets/app-icon.png" || -f "$DESKTOP_DIR/assets/app.ico" ]]; then
  echo "Generating SideLantern.icns..."
  ICON_STAGE="$(mktemp -d /tmp/sidelantern-icon.XXXXXX)"
  ICONSET_DIR="$ICON_STAGE/SideLantern.iconset"
  mkdir -p "$ICONSET_DIR"
  ICON_SRC="$ICON_STAGE/source.png"
  if [[ -f "$DESKTOP_DIR/assets/app-icon.png" ]]; then
    cp "$DESKTOP_DIR/assets/app-icon.png" "$ICON_SRC"
  else
    sips -s format png "$DESKTOP_DIR/assets/app.ico" --out "$ICON_SRC" >/dev/null
  fi
  for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -z "$size" "$size" "$ICON_SRC" --out "$ICONSET_DIR/icon_${size}x${size}.png" >/dev/null
    sips -z "$double" "$double" "$ICON_SRC" --out "$ICONSET_DIR/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/SideLantern.icns"
  rm -rf "$ICON_STAGE"
elif [[ -f "$ENGINE_APP/Contents/Resources/sunshine.icns" ]]; then
  cp "$ENGINE_APP/Contents/Resources/sunshine.icns" "$APP_BUNDLE/Contents/Resources/SideLantern.icns"
fi
rm -f "$APP_BUNDLE/Contents/Resources/electron.icns"

ENGINE_DEST="$APP_BUNDLE/Contents/Resources/engine"
mkdir -p "$ENGINE_DEST/MacOS" "$ENGINE_DEST/Resources" "$ENGINE_DEST/Frameworks"
cp "$ENGINE_APP/Contents/MacOS/Sunshine" "$ENGINE_DEST/MacOS/Sunshine"
chmod +x "$ENGINE_DEST/MacOS/Sunshine"
ditto "$ENGINE_APP/Contents/Resources/assets" "$ENGINE_DEST/Resources/assets"
cp "$TSNET_BIN" "$ENGINE_DEST/MacOS/side-lantern-tsnet"
chmod +x "$ENGINE_DEST/MacOS/side-lantern-tsnet"
cp "$EASYTIER_BIN" "$ENGINE_DEST/MacOS/side-lantern-easytier"
chmod +x "$ENGINE_DEST/MacOS/side-lantern-easytier"

echo "Relocating non-system dylibs for self-contained distribution..."
FRAMEWORKS_DIR="$ENGINE_DEST/Frameworks"
SUNSHINE_BIN="$ENGINE_DEST/MacOS/Sunshine"

relocate_target() {
  local target="$1"
  local loader_prefix="$2"
  local frameworks_dir="${3:-$FRAMEWORKS_DIR}"
  local target_dir
  target_dir="$(cd "$(dirname "$target")" && pwd)"

  local -a deps=()
  local dep
  while IFS= read -r dep; do
    [[ -n "$dep" ]] && deps+=("$dep")
  done < <(otool -L "$target" | tail -n +2 | awk '{print $1}')

  for dep in "${deps[@]}"; do
    case "$dep" in
      /System/*|/usr/lib/*|@executable_path/*|@rpath/*)
        continue
        ;;
      @loader_path/*)
        local rel="${dep#@loader_path/}"
        if [[ -f "$target_dir/$rel" ]]; then
          continue
        fi
        local base_rel
        base_rel="$(basename "$rel")"
        if [[ -f "$frameworks_dir/$base_rel" ]]; then
          chmod u+w "$target"
          install_name_tool -change "$dep" "${loader_prefix}/$base_rel" "$target"
        fi
        continue
        ;;
    esac

    if [[ ! -f "$dep" ]]; then
      echo "Unresolvable non-system dependency referenced by $target: $dep" >&2
      exit 1
    fi

    local base
    base="$(basename "$dep")"
    local copied="$frameworks_dir/$base"
    if [[ ! -f "$copied" ]]; then
      cp -L "$dep" "$copied"
      chmod 755 "$copied"
      install_name_tool -id "@loader_path/$base" "$copied"
      relocate_target "$copied" "@loader_path" "$frameworks_dir"
    fi
    chmod u+w "$target"
    install_name_tool -change "$dep" "${loader_prefix}/$base" "$target"
  done
}

relocate_target "$SUNSHINE_BIN" "@loader_path/../Frameworks" "$FRAMEWORKS_DIR"
relocate_target "$ENGINE_DEST/MacOS/side-lantern-tsnet" "@loader_path/../Frameworks" "$FRAMEWORKS_DIR"
relocate_target "$ENGINE_DEST/MacOS/side-lantern-easytier" "@loader_path/../Frameworks" "$FRAMEWORKS_DIR"

PLAYER_DEST="$APP_BUNDLE/Contents/Resources/player"
PLAYER_FRAMEWORKS_DIR="$PLAYER_DEST/Frameworks"
PLAYER_BIN_DEST="$PLAYER_DEST/sidelantern-player"
if [[ "$INCLUDE_PLAYER" -eq 1 ]]; then
  echo "Staging sidelantern-player and relocating its dylibs..."
  mkdir -p "$PLAYER_FRAMEWORKS_DIR"
  cp "$PLAYER_BIN" "$PLAYER_BIN_DEST"
  chmod +x "$PLAYER_BIN_DEST"
  relocate_target "$PLAYER_BIN_DEST" "@loader_path/Frameworks" "$PLAYER_FRAMEWORKS_DIR"
fi

strip_homebrew_rpaths() {
  local target="$1"
  [[ -e "$target" ]] || return 0
  local -a rpaths=()
  local rpath
  while IFS= read -r rpath; do
    [[ -n "$rpath" ]] && rpaths+=("$rpath")
  done < <(otool -l "$target" | awk '
    $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
    in_rpath && $1 == "path" {
      sub(/^[[:space:]]*path[[:space:]]+/, "")
      sub(/[[:space:]]+\(offset [0-9]+\)$/, "")
      print
      in_rpath = 0
    }
  ')
  [[ ${#rpaths[@]} -eq 0 ]] && return 0
  for rpath in "${rpaths[@]}"; do
    case "$rpath" in
      /opt/homebrew/*|/usr/local/opt/*|/usr/local/Cellar/*|/usr/local/lib|/usr/local/lib/*)
        chmod u+w "$target"
        install_name_tool -delete_rpath "$rpath" "$target"
        ;;
    esac
  done
}

verify_relocated_list=("$SUNSHINE_BIN" "$ENGINE_DEST/MacOS/side-lantern-tsnet" "$ENGINE_DEST/MacOS/side-lantern-easytier" "$FRAMEWORKS_DIR"/*.dylib)
if [[ "$INCLUDE_PLAYER" -eq 1 ]]; then
  verify_relocated_list+=("$PLAYER_BIN_DEST" "$PLAYER_FRAMEWORKS_DIR"/*.dylib)
fi

for binary in "${verify_relocated_list[@]}"; do
  [[ -e "$binary" ]] || continue
  strip_homebrew_rpaths "$binary"
  while IFS= read -r dep; do
    [[ -z "$dep" ]] && continue
    case "$dep" in
      /System/*|/usr/lib/*|@loader_path/*|@executable_path/*|@rpath/*)
        ;;
      *)
        echo "Error: $binary still links non-relocated library: $dep" >&2
        exit 1
        ;;
    esac
  done < <(otool -L "$binary" | tail -n +2 | awk '{print $1}')
  while IFS= read -r rpath; do
    [[ -z "$rpath" ]] && continue
    case "$rpath" in
      /opt/homebrew/*|/usr/local/opt/*|/usr/local/Cellar/*|/usr/local/lib|/usr/local/lib/*)
        echo "Error: $binary still carries Homebrew LC_RPATH: $rpath" >&2
        exit 1
        ;;
    esac
  done < <(otool -l "$binary" | awk '
    $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
    in_rpath && $1 == "path" {
      sub(/^[[:space:]]*path[[:space:]]+/, "")
      sub(/[[:space:]]+\(offset [0-9]+\)$/, "")
      print
      in_rpath = 0
    }
  ')
done

version_gt() {
  local lhs="$1"
  local rhs="$2"
  local l_maj l_min l_pat _l_rest r_maj r_min r_pat _r_rest
  IFS='.' read -r l_maj l_min l_pat _l_rest <<< "${lhs}.0.0"
  IFS='.' read -r r_maj r_min r_pat _r_rest <<< "${rhs}.0.0"
  l_maj="${l_maj:-0}"; l_min="${l_min:-0}"; l_pat="${l_pat:-0}"
  r_maj="${r_maj:-0}"; r_min="${r_min:-0}"; r_pat="${r_pat:-0}"
  (( 10#$l_maj > 10#$r_maj )) && return 0
  (( 10#$l_maj < 10#$r_maj )) && return 1
  (( 10#$l_min > 10#$r_min )) && return 0
  (( 10#$l_min < 10#$r_min )) && return 1
  (( 10#$l_pat > 10#$r_pat )) && return 0
  return 1
}

extract_macho_minos_slices() {
  local target="$1"
  otool -arch all -l "$target" 2>/dev/null | awk '
    /^[^[:space:]]/ && $0 ~ /:$/ {
      slice = $0
      sub(/:$/, "", slice)
      next
    }
    $1 == "cmd" && $2 == "LC_BUILD_VERSION" { mode = "build"; next }
    $1 == "cmd" && $2 == "LC_VERSION_MIN_MACOSX" { mode = "legacy"; next }
    $1 == "cmd" { mode = ""; next }
    mode == "build" && $1 == "minos" { print slice "\t" $2; mode = ""; next }
    mode == "legacy" && $1 == "version" { print slice "\t" $2; mode = ""; next }
  '
}

minos_check_list=(
  "$APP_BUNDLE/Contents/MacOS/SideLantern"
  "${verify_relocated_list[@]}"
)
for helper_name in \
  "SideLantern Helper" \
  "SideLantern Helper (GPU)" \
  "SideLantern Helper (Plugin)" \
  "SideLantern Helper (Renderer)"; do
  helper_bin="$APP_BUNDLE/Contents/Frameworks/${helper_name}.app/Contents/MacOS/${helper_name}"
  if [[ -f "$helper_bin" ]]; then
    minos_check_list+=("$helper_bin")
  fi
done
if [[ -f "$APP_BUNDLE/Contents/Frameworks/Electron Framework.framework/Versions/A/Electron Framework" ]]; then
  minos_check_list+=("$APP_BUNDLE/Contents/Frameworks/Electron Framework.framework/Versions/A/Electron Framework")
fi

for binary in "${minos_check_list[@]}"; do
  [[ -e "$binary" ]] || continue
  while IFS=$'\t' read -r slice_label binary_minos; do
    [[ -z "$slice_label" && -z "$binary_minos" ]] && continue
    if [[ "$binary_minos" =~ ^[0-9]+(\.[0-9]+){0,2}$ && "$MACOSX_DEPLOYMENT_TARGET" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
      if version_gt "$binary_minos" "$MACOSX_DEPLOYMENT_TARGET"; then
        echo "Warning: $slice_label targets macOS $binary_minos (exceeds MACOSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET)" >&2
      fi
    fi
  done < <(extract_macho_minos_slices "$binary")
done

echo "Updating Info.plist metadata..."
PLIST="$APP_BUNDLE/Contents/Info.plist"
plist_set() {
  local key="$1"
  local type="$2"
  local value="$3"
  if /usr/libexec/PlistBuddy -c "Print :$key" "$PLIST" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c "Set :$key $value" "$PLIST"
  else
    /usr/libexec/PlistBuddy -c "Add :$key $type $value" "$PLIST"
  fi
}

plist_set "CFBundleExecutable" "string" "SideLantern"
plist_set "CFBundleName" "string" "SideLantern"
plist_set "CFBundleDisplayName" "string" "SideLantern"
plist_set "CFBundleIdentifier" "string" "com.sidelantern.desktop"
plist_set "CFBundleShortVersionString" "string" "$VERSION"
plist_set "CFBundleVersion" "string" "$VERSION"
if [[ -f "$APP_BUNDLE/Contents/Resources/SideLantern.icns" ]]; then
  plist_set "CFBundleIconFile" "string" "SideLantern.icns"
fi
plist_set "LSMinimumSystemVersion" "string" "$MACOSX_DEPLOYMENT_TARGET"
plist_set "NSScreenCaptureUsageDescription" "string" "SideLantern needs Screen Recording permission to capture your Mac display for Moonlight streaming."
plist_set "NSAudioCaptureUsageDescription" "string" "SideLantern needs System Audio Capture permission to stream your Mac audio output."
plist_set "NSMicrophoneUsageDescription" "string" "SideLantern may request Microphone access for audio capture compatibility."
plist_set "NSLocalNetworkUsageDescription" "string" "SideLantern advertises itself over your local network so Moonlight clients can discover and connect to this Mac."
/usr/libexec/PlistBuddy -c "Delete :ElectronAsarIntegrity" "$PLIST" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Delete :NSBonjourServices" "$PLIST" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :NSBonjourServices array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSBonjourServices:0 string _nvstream._tcp" "$PLIST"

detect_sign_identity() {
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]*[0-9A-Fa-f]*[[:space:]]*"\([^"]*\)".*/\1/p' || true)"
  [[ -n "$identities" ]] || return 0

  local match=""
  match="$(printf '%s\n' "$identities" | grep -m1 '^Developer ID Application:' || true)"
  if [[ -n "$match" ]]; then
    printf '%s\n' "$match"
    return 0
  fi

  match="$(printf '%s\n' "$identities" | grep '^Apple Development:' | grep -v 'Created via API' | head -n1 || true)"
  if [[ -n "$match" ]]; then
    printf '%s\n' "$match"
    return 0
  fi

  match="$(printf '%s\n' "$identities" | grep -m1 '^Apple Development:' || true)"
  if [[ -n "$match" ]]; then
    printf '%s\n' "$match"
    return 0
  fi
}

resolve_identity_label() {
  local id="$1"
  if [[ "$id" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    local upper_id
    upper_id="$(printf '%s' "$id" | tr '[:lower:]' '[:upper:]')"
    security find-identity -v -p codesigning 2>/dev/null | awk -v hash="$upper_id" '
      !found && toupper($2) == hash {
        if (match($0, /"[^"]+"/)) {
          label = substr($0, RSTART + 1, RLENGTH - 2)
          found = 1
        }
      }
      END { if (found) print label }
    ' || true
  else
    printf '%s\n' "$id"
  fi
}

is_developer_id_identity() {
  local id="$1"
  [[ "$id" == "Developer ID Application:"* ]] && return 0
  local label
  label="$(resolve_identity_label "$id")"
  [[ "$label" == "Developer ID Application:"* ]]
}

IS_DEVELOPER_ID=0

codesign_item() {
  local path="$1"
  local entitlements="${2:-}"
  local args=(--force --sign "${SIGN_IDENTITY:--}")
  if [[ "$SIGN_IDENTITY" != "-" ]]; then
    args+=(--options runtime)
    if [[ "$IS_DEVELOPER_ID" -eq 1 ]]; then
      args+=(--timestamp)
    else
      args+=(--timestamp=none)
    fi
  fi
  if [[ -n "$entitlements" ]]; then
    args+=(--entitlements "$entitlements")
  fi
  codesign "${args[@]}" "$path"
}

if [[ "$SKIP_CODESIGN" -eq 1 ]]; then
  SIGN_IDENTITY="-"
  echo "Signing SideLantern.app with ad-hoc signature (--skip-codesign)..."
else
  if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(detect_sign_identity)"
  fi
  if [[ -z "$SIGN_IDENTITY" || "$SIGN_IDENTITY" == "-" ]]; then
    SIGN_IDENTITY="-"
    echo "No valid codesigning identity found; signing SideLantern.app with ad-hoc signature..."
  else
    if is_developer_id_identity "$SIGN_IDENTITY"; then
      IS_DEVELOPER_ID=1
    fi
    echo "Signing SideLantern.app with identity: $SIGN_IDENTITY..."
  fi
fi

for dylib in "$FRAMEWORKS_DIR"/*.dylib; do
  [[ -e "$dylib" ]] || continue
  codesign_item "$dylib"
done
codesign_item "$ENGINE_DEST/MacOS/side-lantern-tsnet" "$SCRIPT_DIR/entitlements-engine.plist"
codesign_item "$ENGINE_DEST/MacOS/side-lantern-easytier" "$SCRIPT_DIR/entitlements-engine.plist"
codesign_item "$SUNSHINE_BIN" "$SCRIPT_DIR/entitlements-engine.plist"

if [[ "$INCLUDE_PLAYER" -eq 1 ]]; then
  for dylib in "$PLAYER_FRAMEWORKS_DIR"/*.dylib; do
    [[ -e "$dylib" ]] || continue
    codesign_item "$dylib"
  done
  codesign_item "$PLAYER_BIN_DEST" "$SCRIPT_DIR/entitlements-engine.plist"
fi

if [[ -d "$APP_BUNDLE/Contents/Frameworks" ]]; then
  while IFS= read -r item; do
    codesign_item "$item"
  done < <(find "$APP_BUNDLE/Contents/Frameworks" -type f \( -name "*.dylib" -o -name "chrome_crashpad_handler" -o -name "app_shim_loader" -o -name "ShipIt" \) | sort)

  while IFS= read -r helper_app; do
    codesign_item "$helper_app" "$SCRIPT_DIR/entitlements.plist"
  done < <(find "$APP_BUNDLE/Contents/Frameworks" -maxdepth 2 -type d -name "*.app" | sort)

  while IFS= read -r fw; do
    codesign_item "$fw"
  done < <(find "$APP_BUNDLE/Contents/Frameworks" -maxdepth 2 -type d -name "*.framework" | sort)
fi

codesign_item "$APP_BUNDLE" "$SCRIPT_DIR/entitlements.plist"
codesign --verify --deep --strict "$APP_BUNDLE"
touch "$APP_BUNDLE"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_BUNDLE" >/dev/null 2>&1 || true

if [[ "$CREATE_DMG" -eq 1 ]]; then
  echo "Creating DMG at $DMG_PATH..."
  mkdir -p "$DMG_STAGE"
  ditto "$APP_BUNDLE" "$DMG_STAGE/SideLantern.app"
  ln -s /Applications "$DMG_STAGE/Applications"
  if ! hdiutil create -volname "SideLantern" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH" >/dev/null; then
    echo "hdiutil create failed; retrying once after 3s..." >&2
    sleep 3
    hdiutil create -volname "SideLantern" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH" >/dev/null
  fi
  if [[ "$SIGN_IDENTITY" != "-" ]]; then
    if [[ "$IS_DEVELOPER_ID" -eq 1 ]]; then
      codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
    else
      codesign --force --timestamp=none --sign "$SIGN_IDENTITY" "$DMG_PATH"
    fi
    if [[ -n "$NOTARIZE_PROFILE" ]]; then
      echo "Submitting DMG for notarization ($NOTARIZE_PROFILE)..."
      xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARIZE_PROFILE" --wait
      xcrun stapler staple "$DMG_PATH"
    fi
  fi
fi

echo "Built macOS bundle: $APP_BUNDLE"
if [[ "$CREATE_DMG" -eq 1 ]]; then
  echo "Built macOS DMG:    $DMG_PATH"
fi
