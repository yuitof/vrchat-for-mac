#!/bin/sh
# Shut down an existing development guest through its authenticated SSH forward.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
exec "$root/scripts/guest-ssh.sh" '
  export DISPLAY=:0
  for pid in $(pgrep -x VRChat.exe); do
    for window in $(xdotool search --onlyvisible --pid "$pid"); do
      xdotool windowquit "$window" >/dev/null 2>&1 || true
    done
  done
  for i in $(seq 15); do pgrep -x VRChat.exe >/dev/null || break; sleep 1; done
  R=$HOME/.local/share/Steam
  steam_pattern="^$R/steamrtarm64/steam([[:space:]]|$)"
  if pgrep -f "$steam_pattern" >/dev/null; then
    LD_LIBRARY_PATH=$R/steamrtarm64 timeout 20 "$R/steamrtarm64/steam" -shutdown >/dev/null 2>&1 || true
    for i in $(seq 40); do pgrep -f "$steam_pattern" >/dev/null || break; sleep 1; done
  fi
  sync
  sudo -n systemctl --no-block poweroff
'
