#!/usr/bin/env bash
set -euo pipefail

HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DRIVER_NAME="SideLanternMic.driver"
DEVICE_NAME="SideLantern Virtual Mic"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ -n "${1:-}" ]]; then
  DRIVER_SRC="$1"
elif [[ -d "$SCRIPT_DIR/../../dist/macos/SideLantern.app/Contents/Resources/drivers/$DRIVER_NAME" ]]; then
  DRIVER_SRC="$SCRIPT_DIR/../../dist/macos/SideLantern.app/Contents/Resources/drivers/$DRIVER_NAME"
elif [[ -d "$SCRIPT_DIR/../../../cmake-build-sidelantern/$DRIVER_NAME" ]]; then
  DRIVER_SRC="$SCRIPT_DIR/../../../cmake-build-sidelantern/$DRIVER_NAME"
else
  echo "Usage: $0 <path-to-SideLanternMic.driver>" >&2
  exit 1
fi

[[ -d "$DRIVER_SRC" && -f "$DRIVER_SRC/Contents/MacOS/SideLanternMic" && -f "$DRIVER_SRC/Contents/Info.plist" ]] || {
  echo "Driver bundle incomplete or not found: $DRIVER_SRC" >&2
  exit 1
}

DEST="$HAL_DIR/$DRIVER_NAME"
PREV_PID="$(/usr/bin/pgrep -x coreaudiod 2>/dev/null | awk 'NR==1 { print }' || true)"

sudo mkdir -p "$HAL_DIR"
sudo rm -rf "$DEST"
sudo ditto "$DRIVER_SRC" "$DEST"
sudo chown -R root:wheel "$DEST"
sudo chmod -R a+rX,go-w "$DEST"

if sudo /usr/bin/killall coreaudiod >/dev/null 2>&1 || sudo /bin/launchctl kill SIGTERM system/com.apple.audio.coreaudiod >/dev/null 2>&1; then
  READY=0
  for _ in $(seq 1 25); do
    CUR_PID="$(/usr/bin/pgrep -x coreaudiod 2>/dev/null | awk 'NR==1 { print }' || true)"
    if [[ -n "$CUR_PID" && ( -z "$PREV_PID" || "$CUR_PID" != "$PREV_PID" ) ]]; then
      AUDIO_JSON="$(/usr/sbin/system_profiler SPAudioDataType -json 2>/dev/null || true)"
      if [[ -n "$AUDIO_JSON" ]] && grep -Fq "\"$DEVICE_NAME\"" <<<"$AUDIO_JSON"; then
        READY=1
        break
      fi
    fi
    sleep 0.4
  done
  if [[ "$READY" -eq 1 ]]; then
    echo "Installed $DRIVER_NAME to $DEST, restarted coreaudiod, and verified $DEVICE_NAME."
  else
    echo "Installed $DRIVER_NAME to $DEST, but $DEVICE_NAME is not visible yet. Please log out or restart your Mac for it to take effect."
  fi
else
  echo "Installed $DRIVER_NAME to $DEST, but could not restart coreaudiod automatically. Please log out or restart your Mac for it to take effect."
fi
