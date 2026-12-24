#!/bin/sh
# Quit VRChat in the running guest and wait until Steam's session for it has ended, so
# that scripts/guest-launch-vrchat.sh can start it again in the same VM. With
# --clear-cache, then delete VRChat's caches of downloaded worlds, avatars and images
# (the *Cache-WindowsPlayer folders, also under config.json's cache_directory) and give their
# space back to the Mac.
# --graceful requires VRChat to exit in response to a window close.
#
#   scripts/guest-quit-vrchat.sh [--clear-cache | --graceful]
# Exit status: 1 VRChat did not quit, 2 Steam's session did not end, 3 a cache folder
# could not be deleted.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
case "${1:-}" in
  '') mode=quit ;;
  --clear-cache) mode=clear ;;
  --graceful) mode=graceful ;;
  *) echo "usage: $0 [--clear-cache | --graceful]" >&2; exit 64 ;;
esac
exec "$root/scripts/guest-ssh.sh" 'mode='"$mode"'
  export DISPLAY=:0
  # Close the window as its close button would; end the game only if it stays.
  for pid in $(pgrep -x VRChat.exe); do
    for window in $(xdotool search --onlyvisible --pid "$pid"); do
      xdotool windowquit "$window" >/dev/null 2>&1 || true
    done
  done
  for i in $(seq 20); do pgrep -x VRChat.exe >/dev/null || break; sleep 1; done
  if pgrep -x VRChat.exe >/dev/null; then
    if [ "$mode" = graceful ]; then echo "VRChat did not quit" >&2; exit 1; fi
    pkill -TERM -x VRChat.exe || true
    for i in $(seq 10); do pgrep -x VRChat.exe >/dev/null || break; sleep 1; done
    if pgrep -x VRChat.exe >/dev/null; then echo "VRChat did not quit" >&2; exit 1; fi
  fi

  # Steam starts the game only after its previous session has ended (its reaper has
  # exited); until then a launch fails with AppError_16. The brackets keep the pattern
  # from matching this shell.
  session="[r]eaper SteamLaunch AppId=438100 "
  for i in $(seq 30); do
    pgrep -f "$session" >/dev/null || break
    sleep 1
  done
  if pgrep -f "$session" >/dev/null; then echo "Steam still runs the VRChat session" >&2; exit 2; fi

  [ "$mode" = clear ] || exit 0
  prefix=$HOME/.local/share/Steam/steamapps/compatdata/438100/pfx
  data=$prefix/drive_c/users/steamuser/AppData/LocalLow/VRChat/VRChat
  # VRChat keeps Cache-WindowsPlayer in cache_directory when config.json names one.
  custom=$(python3 -I -c "
import json, re, sys
from pathlib import Path, PureWindowsPath
try:
    folder = json.loads(Path(sys.argv[1]).read_text(encoding=\"utf-8-sig\")).get(\"cache_directory\")
    windows = PureWindowsPath(folder or \"\")
    if windows.root and re.fullmatch(r\"[a-zA-Z]:\", windows.drive):
        print(Path(sys.argv[2], windows.drive.lower(), *windows.parts[1:]))
except (OSError, ValueError, AttributeError, TypeError):
    pass
" "$data/config.json" "$prefix/dosdevices" 2>/dev/null || true)
  for cache in "$data/Cache-WindowsPlayer" "$data/HTTPCache-WindowsPlayer" \
               "$data/TextureDiskCache-WindowsPlayer" ${custom:+"$custom/Cache-WindowsPlayer"}; do
    rm -rf -- "$cache" || { echo "could not delete $cache" >&2; exit 3; }
  done
  # The disk on the Mac shrinks only once the deleted blocks are discarded.
  sync
  sudo -n fstrim / || true
'
