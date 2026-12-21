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

HOMEBREW_LIB_DIRS=()
if command -v brew >/dev/null 2>&1; then
  brew_prefix="$(brew --prefix 2>/dev/null || true)"
  if [[ -n "$brew_prefix" && -d "$brew_prefix/lib" ]]; then
    HOMEBREW_LIB_DIRS+=("$brew_prefix/lib")
  fi
fi
for candidate_brew_lib in /opt/homebrew/lib /usr/local/lib; do
  if [[ -d "$candidate_brew_lib" ]]; then
    already_listed=0
    if [[ ${#HOMEBREW_LIB_DIRS[@]} -gt 0 ]]; then
      for existing in "${HOMEBREW_LIB_DIRS[@]}"; do
        if [[ "$existing" == "$candidate_brew_lib" ]]; then
          already_listed=1
          break
        fi
      done
    fi
    if [[ "$already_listed" -eq 0 ]]; then
      HOMEBREW_LIB_DIRS+=("$candidate_brew_lib")
    fi
  fi
done

get_macho_rpaths() {
  local target="$1"
  [[ -e "$target" ]] || return 0
  otool -l "$target" | awk '
    $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
    in_rpath && $1 == "path" {
      sub(/^[[:space:]]*path[[:space:]]+/, "")
      sub(/[[:space:]]+\(offset [0-9]+\)$/, "")
      if ($0 != "" && !seen[$0]++) print
      in_rpath = 0
    }
  '
}

get_macho_ids() {
  local target="$1"
  [[ -e "$target" ]] || return 0
  otool -D "$target" | awk '
    /:$/ { next }
    {
      sub(/^[[:space:]]+/, "")
      sub(/[[:space:]]+$/, "")
      if ($0 != "" && !seen[$0]++) print
    }
  '
}

get_macho_deps() {
  local target="$1"
  [[ -e "$target" ]] || return 0
  {
    otool -D "$target"
    printf '%s\n' "__OTOOL_DEPS_SECTION__"
    otool -L "$target"
  } | awk '
    $0 == "__OTOOL_DEPS_SECTION__" { in_deps = 1; slice_key = ""; entry = 0; next }
    !in_deps {
      if ($0 ~ /:$/) { slice_key = $0; next }
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (line != "" && slice_key != "") slice_id[slice_key] = line
      next
    }
    {
      if ($0 ~ /:$/) { slice_key = $0; entry = 0; next }
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+\(compatibility version .*$/, "", line)
      if (line == "") next
      entry++
      if (entry == 1 && (slice_key in slice_id) && line == slice_id[slice_key]) next
      if (!seen[line]++) print line
    }
  '
}

normalize_path() {
  /usr/bin/python3 -c 'import os, sys; print(os.path.normpath(sys.argv[1]))' "$1"
}

realpath_file() {
  /usr/bin/python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

canonical_existing_path() {
  local p="$1"
  local resolved
  resolved="$(realpath_file "$p")"
  if [[ -f "$resolved" ]]; then
    printf '%s\n' "$resolved"
    return 0
  fi
  return 1
}

resolve_existing_file() {
  local candidate="$1"
  local dir base
  dir="$(dirname "$candidate")"
  base="$(basename "$candidate")"
  if [[ -d "$dir" && -f "$dir/$base" ]]; then
    printf '%s/%s\n' "$(cd "$dir" && pwd)" "$base"
    return 0
  fi
  return 1
}

path_is_within() {
  local path="$1"
  local root="$2"
  [[ "$path" == "$root" || "$path" == "$root/"* ]]
}

expand_rpath_dir() {
  local entry="$1"
  local loader_dir="$2"
  local exec_dir="$3"
  case "$entry" in
    @loader_path)
      printf '%s\n' "$loader_dir"
      ;;
    @loader_path/*)
      printf '%s/%s\n' "$loader_dir" "${entry#@loader_path/}"
      ;;
    @executable_path)
      printf '%s\n' "$exec_dir"
      ;;
    @executable_path/*)
      printf '%s/%s\n' "$exec_dir" "${entry#@executable_path/}"
      ;;
    *)
      printf '%s\n' "$entry"
      ;;
  esac
}

resolve_dep_source() {
  local dep="$1"
  local source_target="$2"
  local source_exec_dir="$3"
  local inherited_rpaths="${4:-}"
  local source_dir source_real_dir
  source_dir="$(cd "$(dirname "$source_target")" && pwd)"
  source_real_dir="$(dirname "$(realpath_file "$source_target")")"

  local resolved=""
  case "$dep" in
    @rpath/*)
      local rel="${dep#@rpath/}"
      local base_rel
      base_rel="$(basename "$rel")"
      local rpath expanded
      while IFS= read -r rpath; do
        [[ -z "$rpath" ]] && continue
        expanded="$(expand_rpath_dir "$rpath" "$source_dir" "$source_exec_dir")"
        if resolved="$(resolve_existing_file "$expanded/$rel")"; then
          printf '%s\n' "$resolved"
          return 0
        fi
        if [[ "$source_real_dir" != "$source_dir" ]]; then
          expanded="$(expand_rpath_dir "$rpath" "$source_real_dir" "$source_exec_dir")"
          if resolved="$(resolve_existing_file "$expanded/$rel")"; then
            printf '%s\n' "$resolved"
            return 0
          fi
        fi
      done < <(
        get_macho_rpaths "$source_target"
        if [[ -n "$inherited_rpaths" ]]; then
          printf '%s\n' "$inherited_rpaths"
        fi
      )

      if resolved="$(resolve_existing_file "$source_dir/$rel")"; then
        printf '%s\n' "$resolved"
        return 0
      fi
      if [[ "$source_real_dir" != "$source_dir" ]]; then
        if resolved="$(resolve_existing_file "$source_real_dir/$rel")"; then
          printf '%s\n' "$resolved"
          return 0
        fi
      fi
      if [[ ${#HOMEBREW_LIB_DIRS[@]} -gt 0 ]]; then
        local lib_dir
        for lib_dir in "${HOMEBREW_LIB_DIRS[@]}"; do
          if resolved="$(resolve_existing_file "$lib_dir/$rel")"; then
            printf '%s\n' "$resolved"
            return 0
          fi
          if [[ "$base_rel" != "$rel" ]]; then
            if resolved="$(resolve_existing_file "$lib_dir/$base_rel")"; then
              printf '%s\n' "$resolved"
              return 0
            fi
          fi
        done
      fi
      return 1
      ;;
    @loader_path/*)
      local rel="${dep#@loader_path/}"
      local base_rel
      base_rel="$(basename "$rel")"
      if resolved="$(resolve_existing_file "$source_dir/$rel")"; then
        printf '%s\n' "$resolved"
        return 0
      fi
      if [[ "$source_real_dir" != "$source_dir" ]]; then
        if resolved="$(resolve_existing_file "$source_real_dir/$rel")"; then
          printf '%s\n' "$resolved"
          return 0
        fi
      fi
      if [[ "$rel" == ../lib/* && ${#HOMEBREW_LIB_DIRS[@]} -gt 0 ]]; then
        local lib_dir
        for lib_dir in "${HOMEBREW_LIB_DIRS[@]}"; do
          if resolved="$(resolve_existing_file "$lib_dir/$base_rel")"; then
            printf '%s\n' "$resolved"
            return 0
          fi
        done
      fi
      return 1
      ;;
    @executable_path/*)
      local rel="${dep#@executable_path/}"
      if resolved="$(resolve_existing_file "$source_exec_dir/$rel")"; then
        printf '%s\n' "$resolved"
        return 0
      fi
      return 1
      ;;
    *)
      if resolved="$(resolve_existing_file "$dep")"; then
        printf '%s\n' "$resolved"
        return 0
      fi
      return 1
      ;;
  esac
}

relocate_target() {
  local target="$1"
  local loader_prefix="$2"
  local frameworks_dir="${3:-$FRAMEWORKS_DIR}"
  local source_target="${4:-$target}"
  local source_exec_dir="${5:-$(cd "$(dirname "$source_target")" && pwd)}"
  local inherited_rpaths="${6:-}"

  local source_dir source_real_dir
  source_dir="$(cd "$(dirname "$source_target")" && pwd)"
  source_real_dir="$(dirname "$(realpath_file "$source_target")")"

  local next_inherited_rpaths="$inherited_rpaths"
  local rpath expanded_rp
  while IFS= read -r rpath; do
    [[ -z "$rpath" ]] && continue
    expanded_rp="$(expand_rpath_dir "$rpath" "$source_dir" "$source_exec_dir")"
    if [[ -n "$next_inherited_rpaths" ]]; then
      if ! printf '%s\n' "$next_inherited_rpaths" | grep -Fxq -- "$expanded_rp"; then
        next_inherited_rpaths+=$'\n'"$expanded_rp"
      fi
    else
      next_inherited_rpaths="$expanded_rp"
    fi
    if [[ "$source_real_dir" != "$source_dir" ]]; then
      expanded_rp="$(expand_rpath_dir "$rpath" "$source_real_dir" "$source_exec_dir")"
      if ! printf '%s\n' "$next_inherited_rpaths" | grep -Fxq -- "$expanded_rp"; then
        next_inherited_rpaths+=$'\n'"$expanded_rp"
      fi
    fi
  done < <(get_macho_rpaths "$source_target")

  local -a deps=()
  local dep
  while IFS= read -r dep; do
    [[ -n "$dep" ]] && deps+=("$dep")
  done < <(get_macho_deps "$target")

  [[ ${#deps[@]} -eq 0 ]] && return 0

  for dep in "${deps[@]}"; do
    case "$dep" in
      /System/*|/usr/lib/*)
        continue
        ;;
    esac

    local resolved=""
    if ! resolved="$(resolve_dep_source "$dep" "$source_target" "$source_exec_dir" "$inherited_rpaths")"; then
      echo "Unresolvable non-system dependency referenced by $target (source: $source_target): $dep" >&2
      echo "  Searched source dir: $source_dir (real: $source_real_dir)" >&2
      if [[ -n "$next_inherited_rpaths" ]]; then
        echo "  Searched rpaths: $(printf '%s' "$next_inherited_rpaths" | tr '\n' ' ')" >&2
      fi
      if [[ ${#HOMEBREW_LIB_DIRS[@]} -gt 0 ]]; then
        echo "  Searched Homebrew lib dirs: ${HOMEBREW_LIB_DIRS[*]}" >&2
      fi
      exit 1
    fi

    local base
    base="$(basename "$dep")"
    local copied="$frameworks_dir/$base"
    if [[ ! -f "$copied" ]]; then
      cp -L "$resolved" "$copied"
      chmod 755 "$copied"
      install_name_tool -id "@loader_path/$base" "$copied"
      relocate_target "$copied" "@loader_path" "$frameworks_dir" "$resolved" "$source_exec_dir" "$next_inherited_rpaths"
    fi

    local new_dep="${loader_prefix}/$base"
    if [[ "$dep" != "$new_dep" ]]; then
      chmod u+w "$target"
      install_name_tool -change "$dep" "$new_dep" "$target"
    fi
  done
}

relocate_target "$SUNSHINE_BIN" "@loader_path/../Frameworks" "$FRAMEWORKS_DIR" "$ENGINE_APP/Contents/MacOS/Sunshine"
relocate_target "$ENGINE_DEST/MacOS/side-lantern-tsnet" "@loader_path/../Frameworks" "$FRAMEWORKS_DIR" "$TSNET_BIN"
relocate_target "$ENGINE_DEST/MacOS/side-lantern-easytier" "@loader_path/../Frameworks" "$FRAMEWORKS_DIR" "$EASYTIER_BIN"

PLAYER_DEST="$APP_BUNDLE/Contents/Resources/player"
PLAYER_FRAMEWORKS_DIR="$PLAYER_DEST/Frameworks"
PLAYER_BIN_DEST="$PLAYER_DEST/sidelantern-player"
if [[ "$INCLUDE_PLAYER" -eq 1 ]]; then
  echo "Staging sidelantern-player and relocating its dylibs..."
  mkdir -p "$PLAYER_FRAMEWORKS_DIR"
  cp "$PLAYER_BIN" "$PLAYER_BIN_DEST"
  chmod +x "$PLAYER_BIN_DEST"
  relocate_target "$PLAYER_BIN_DEST" "@loader_path/Frameworks" "$PLAYER_FRAMEWORKS_DIR" "$PLAYER_BIN"
fi

DRIVER_SRC=""
if [[ -d "$ENGINE_APP/Contents/Resources/drivers/SideLanternMic.driver" ]]; then
  DRIVER_SRC="$ENGINE_APP/Contents/Resources/drivers/SideLanternMic.driver"
elif [[ -d "$REPO_DIR/cmake-build-sidelantern/SideLanternMic.driver" ]]; then
  DRIVER_SRC="$REPO_DIR/cmake-build-sidelantern/SideLanternMic.driver"
fi
DRIVER_DEST="$APP_BUNDLE/Contents/Resources/drivers/SideLanternMic.driver"
if [[ -n "$DRIVER_SRC" ]]; then
  echo "Staging SideLanternMic.driver..."
  require_arm64 "$DRIVER_SRC/Contents/MacOS/SideLanternMic"
  mkdir -p "$APP_BUNDLE/Contents/Resources/drivers"
  ditto "$DRIVER_SRC" "$DRIVER_DEST"
fi

strip_stale_rpaths() {
  local target="$1"
  local bundle_root="$2"
  local exec_dir="$3"
  [[ -e "$target" ]] || return 0
  local bundle_real exec_real binary_dir
  bundle_real="$(cd "$bundle_root" && pwd -P)"
  exec_real="$(cd "$exec_dir" && pwd -P)"
  binary_dir="$(cd "$(dirname "$target")" && pwd -P)"

  local -a rpaths=()
  local rpath
  while IFS= read -r rpath; do
    [[ -n "$rpath" ]] && rpaths+=("$rpath")
  done < <(get_macho_rpaths "$target")
  [[ ${#rpaths[@]} -eq 0 ]] && return 0

  for rpath in "${rpaths[@]}"; do
    local should_delete=0
    case "$rpath" in
      /opt/homebrew/*|/usr/local/opt/*|/usr/local/Cellar/*|/usr/local/lib|/usr/local/lib/*)
        should_delete=1
        ;;
      @loader_path/../lib|@loader_path/../lib/*)
        should_delete=1
        ;;
      @loader_path|@loader_path/*|@executable_path|@executable_path/*)
        local expanded_rp normalized_rp
        expanded_rp="$(expand_rpath_dir "$rpath" "$binary_dir" "$exec_real")"
        normalized_rp="$(normalize_path "$expanded_rp")"
        if ! path_is_within "$normalized_rp" "$bundle_real"; then
          should_delete=1
        fi
        ;;
      /*)
        should_delete=1
        ;;
    esac
    if [[ "$should_delete" -eq 1 ]]; then
      chmod u+w "$target"
      install_name_tool -delete_rpath "$rpath" "$target"
    fi
  done
}

verify_bundle_macho() {
  local bundle_label="$1"
  local bundle_root="$2"
  local exec_dir="$3"
  shift 3
  local bundle_real exec_real
  bundle_real="$(cd "$bundle_root" && pwd -P)"
  exec_real="$(cd "$exec_dir" && pwd -P)"

  local failures=0
  local binary
  for binary in "$@"; do
    [[ -e "$binary" ]] || continue
    local binary_dir
    binary_dir="$(cd "$(dirname "$binary")" && pwd -P)"

    if [[ "$binary" == *.dylib ]]; then
      local expected_id id_count=0 own_id
      expected_id="@loader_path/$(basename "$binary")"
      while IFS= read -r own_id; do
        [[ -z "$own_id" ]] && continue
        id_count=$((id_count + 1))
        if [[ "$own_id" != "$expected_id" ]]; then
          echo "Error: [$bundle_label] $binary has unexpected LC_ID_DYLIB '$own_id' (expected '$expected_id')" >&2
          failures=$((failures + 1))
        fi
      done < <(get_macho_ids "$binary")
      if (( id_count == 0 )); then
        echo "Error: [$bundle_label] $binary is missing LC_ID_DYLIB (expected '$expected_id')" >&2
        failures=$((failures + 1))
      fi
    fi

    local -a bin_rpaths=()
    local rpath
    while IFS= read -r rpath; do
      [[ -z "$rpath" ]] && continue
      bin_rpaths+=("$rpath")
      case "$rpath" in
        /opt/homebrew/*|/usr/local/opt/*|/usr/local/Cellar/*|/usr/local/lib|/usr/local/lib/*)
          echo "Error: [$bundle_label] $binary still carries Homebrew LC_RPATH: $rpath" >&2
          failures=$((failures + 1))
          ;;
        @loader_path/../lib|@loader_path/../lib/*)
          echo "Error: [$bundle_label] $binary still carries non-bundle LC_RPATH: $rpath" >&2
          failures=$((failures + 1))
          ;;
        @loader_path|@loader_path/*|@executable_path|@executable_path/*)
          local expanded_rp normalized_rp
          expanded_rp="$(expand_rpath_dir "$rpath" "$binary_dir" "$exec_real")"
          normalized_rp="$(normalize_path "$expanded_rp")"
          if ! path_is_within "$normalized_rp" "$bundle_real"; then
            echo "Error: [$bundle_label] $binary has LC_RPATH escaping bundle root ($rpath -> $normalized_rp)" >&2
            failures=$((failures + 1))
          fi
          ;;
        /*)
          echo "Error: [$bundle_label] $binary carries absolute LC_RPATH: $rpath" >&2
          failures=$((failures + 1))
          ;;
        *)
          echo "Error: [$bundle_label] $binary has unsupported LC_RPATH: $rpath" >&2
          failures=$((failures + 1))
          ;;
      esac
    done < <(get_macho_rpaths "$binary")

    local dep
    while IFS= read -r dep; do
      [[ -z "$dep" ]] && continue
      case "$dep" in
        /System/*|/usr/lib/*)
          continue
          ;;
        @loader_path/*)
          local rel="${dep#@loader_path/}"
          local candidate resolved_real=""
          candidate="$(normalize_path "$binary_dir/$rel")"
          if ! resolved_real="$(canonical_existing_path "$candidate")"; then
            echo "Error: [$bundle_label] $binary references missing library: $dep (expected at $candidate)" >&2
            failures=$((failures + 1))
          elif ! path_is_within "$resolved_real" "$bundle_real"; then
            echo "Error: [$bundle_label] $binary references library outside bundle root: $dep -> $resolved_real" >&2
            failures=$((failures + 1))
          fi
          ;;
        @executable_path/*)
          local rel="${dep#@executable_path/}"
          local candidate resolved_real=""
          candidate="$(normalize_path "$exec_real/$rel")"
          if ! resolved_real="$(canonical_existing_path "$candidate")"; then
            echo "Error: [$bundle_label] $binary references missing library: $dep (expected at $candidate)" >&2
            failures=$((failures + 1))
          elif ! path_is_within "$resolved_real" "$bundle_real"; then
            echo "Error: [$bundle_label] $binary references library outside bundle root: $dep -> $resolved_real" >&2
            failures=$((failures + 1))
          fi
          ;;
        @rpath/*)
          local rel="${dep#@rpath/}"
          local found_rpath=0
          if [[ ${#bin_rpaths[@]} -gt 0 ]]; then
            local rp expanded_rp candidate resolved_real
            for rp in "${bin_rpaths[@]}"; do
              expanded_rp="$(expand_rpath_dir "$rp" "$binary_dir" "$exec_real")"
              candidate="$(normalize_path "$expanded_rp/$rel")"
              if resolved_real="$(canonical_existing_path "$candidate")" && path_is_within "$resolved_real" "$bundle_real"; then
                found_rpath=1
                break
              fi
            done
          fi
          if [[ "$found_rpath" -eq 0 ]]; then
            echo "Error: [$bundle_label] $binary still references unresolvable @rpath library: $dep" >&2
            failures=$((failures + 1))
          fi
          ;;
        *)
          echo "Error: [$bundle_label] $binary still links non-relocated library: $dep" >&2
          failures=$((failures + 1))
          ;;
      esac
    done < <(get_macho_deps "$binary")
  done

  if (( failures > 0 )); then
    echo "Error: [$bundle_label] $failures Mach-O relocation verification failure(s) detected." >&2
    exit 1
  fi
  echo "Verified [$bundle_label] Mach-O dependencies and LC_RPATHs ($# target(s))."
}

shopt -s nullglob
engine_relocated_list=("$SUNSHINE_BIN" "$ENGINE_DEST/MacOS/side-lantern-tsnet" "$ENGINE_DEST/MacOS/side-lantern-easytier" "$FRAMEWORKS_DIR"/*.dylib)
player_relocated_list=()
if [[ "$INCLUDE_PLAYER" -eq 1 ]]; then
  player_relocated_list=("$PLAYER_BIN_DEST" "$PLAYER_FRAMEWORKS_DIR"/*.dylib)
fi
shopt -u nullglob

for binary in "${engine_relocated_list[@]}"; do
  strip_stale_rpaths "$binary" "$ENGINE_DEST" "$ENGINE_DEST/MacOS"
done
verify_bundle_macho "engine" "$ENGINE_DEST" "$ENGINE_DEST/MacOS" "${engine_relocated_list[@]}"

verify_relocated_list=("${engine_relocated_list[@]}")
if [[ "$INCLUDE_PLAYER" -eq 1 ]]; then
  for binary in "${player_relocated_list[@]}"; do
    strip_stale_rpaths "$binary" "$PLAYER_DEST" "$PLAYER_DEST"
  done
  verify_bundle_macho "player" "$PLAYER_DEST" "$PLAYER_DEST" "${player_relocated_list[@]}"
  verify_relocated_list+=("${player_relocated_list[@]}")
fi
if [[ -f "$DRIVER_DEST/Contents/MacOS/SideLanternMic" ]]; then
  strip_stale_rpaths "$DRIVER_DEST/Contents/MacOS/SideLanternMic" "$DRIVER_DEST" "$DRIVER_DEST/Contents/MacOS"
  verify_bundle_macho "virtual-mic-driver" "$DRIVER_DEST" "$DRIVER_DEST/Contents/MacOS" "$DRIVER_DEST/Contents/MacOS/SideLanternMic"
fi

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
if [[ -f "$DRIVER_DEST/Contents/MacOS/SideLanternMic" ]]; then
  minos_check_list+=("$DRIVER_DEST/Contents/MacOS/SideLanternMic")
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

if [[ -d "$DRIVER_DEST" ]]; then
  codesign_item "$DRIVER_DEST"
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
if [[ "$INCLUDE_PLAYER" -eq 1 ]]; then
  echo "Smoke-checking bundled sidelantern-player dynamic linking..."
  player_smoke_output=""
  if ! player_smoke_output="$(env -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH -u DYLD_INSERT_LIBRARIES -u DYLD_FRAMEWORK_PATH "$PLAYER_BIN_DEST" --help 2>&1)"; then
    echo "Error: Bundled sidelantern-player failed smoke check (--help):" >&2
    printf '%s\n' "$player_smoke_output" >&2
    exit 1
  fi
fi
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
