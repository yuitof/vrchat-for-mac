#!/bin/sh
# Development: launch VRChat in desktop mode in the running VM, as pressing Play in
# Steam and choosing "Play in Desktop (Non-VR) Mode" would; waits until VRChat has
# entered a world. The dialog is answered with xdotool relative to its window
# ("Always use this option" is left unticked).
#
#   scripts/guest-launch-vrchat.sh
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ssh="$root/scripts/guest-ssh.sh"
for i in $(seq 60); do
  "$ssh" 'grep -aE "Logged On|Logged Off" ~/.local/share/Steam/logs/connection_log.txt 2>/dev/null |
    tail -1 | grep -q "Logged On"' && break
  sleep 5
done
"$ssh" 'pgrep -x VRChat.exe >/dev/null' && { echo "guest-launch-vrchat: VRChat is already running"; exit 0; }
logs='~/.local/share/Steam/steamapps/compatdata/438100/pfx/drive_c/users/steamuser/AppData/LocalLow/VRChat/VRChat'
# the newest log before this launch: only a newer one can report this session
before=$("$ssh" "ls -t $logs/output_log_*.txt 2>/dev/null | head -1")
dialog_count=$("$ssh" 'grep -ac "waiting for user response to ShowLaunchOption" ~/.local/share/Steam/logs/console_log.txt || true')
"$ssh" '
  R=$HOME/.local/share/Steam
  DISPLAY=:0 LD_LIBRARY_PATH=$R/steamrtarm64 setsid -f $R/steamrtarm64/steam steam://rungameid/438100 >/dev/null 2>&1 < /dev/null'
shown=
for i in $(seq 40); do
  "$ssh" 'pgrep -x VRChat.exe >/dev/null' && break
  count=$("$ssh" 'grep -ac "waiting for user response to ShowLaunchOption" ~/.local/share/Steam/logs/console_log.txt || true')
  if [ "${count:-0}" -gt "${dialog_count:-0}" ]; then shown=yes; fi
  [ "$shown" = yes ] && break
  sleep 3
done
if [ "$shown" = yes ]; then
  sleep 3
  "$ssh" 'export DISPLAY=:0
    dialog=
    for window in $(xdotool search --onlyvisible --class steam); do
      [ "$(xdotool getwindowname "$window")" = VRChat ] || continue
      dialog=$window; break
    done
    [ -n "$dialog" ] || exit 1
    xdotool windowactivate --sync "$dialog"
    xdotool mousemove --window "$dialog" 50 167 click 1
    sleep 1
    xdotool mousemove --window "$dialog" 286 395 click 1'
fi
for i in $(seq 120); do
  n=$("$ssh" "pgrep -x VRChat.exe >/dev/null || exit 0; f=\$(ls -t $logs/output_log_*.txt 2>/dev/null | head -1); [ -n \"\$f\" ] && [ \"\$f\" != '$before' ] && grep -c 'Entering Room' \$f || true")
  [ "${n:-0}" -gt 0 ] && { echo "guest-launch-vrchat: in a world"; exit 0; }
  sleep 5
done
echo "guest-launch-vrchat: VRChat did not reach a world (is the launch dialog or a login screen waiting?)" >&2
exit 1
