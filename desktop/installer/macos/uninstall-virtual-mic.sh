#!/usr/bin/env bash
set -euo pipefail

DEST="/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver"
DEVICE_NAME="SideLantern Virtual Mic"

if [[ -d "$DEST" ]]; then
  PREV_PID="$(/usr/bin/pgrep -x coreaudiod 2>/dev/null | awk 'NR==1 { print }' || true)"
  sudo rm -rf "$DEST"
  if sudo /usr/bin/killall coreaudiod >/dev/null 2>&1 || sudo /bin/launchctl kill SIGTERM system/com.apple.audio.coreaudiod >/dev/null 2>&1; then
    READY=0
    for _ in $(seq 1 25); do
      CUR_PID="$(/usr/bin/pgrep -x coreaudiod 2>/dev/null | awk 'NR==1 { print }' || true)"
      if [[ -n "$CUR_PID" && ( -z "$PREV_PID" || "$CUR_PID" != "$PREV_PID" ) ]]; then
        AUDIO_JSON="$(/usr/sbin/system_profiler SPAudioDataType -json 2>/dev/null || true)"
        if [[ -n "$AUDIO_JSON" ]] && ! grep -Fq "\"$DEVICE_NAME\"" <<<"$AUDIO_JSON"; then
          READY=1
          break
        fi
      fi
      sleep 0.4
    done
    if [[ "$READY" -eq 1 ]]; then
      echo "Removed $DEST and restarted coreaudiod."
    else
      echo "Removed $DEST, but coreaudiod has not refreshed yet. Please log out or restart your Mac for the change to take full effect."
    fi
  else
    echo "Removed $DEST, but could not restart coreaudiod automatically. Please log out or restart your Mac for the change to take full effect."
  fi
else
  echo "$DEST is not installed."
fi
