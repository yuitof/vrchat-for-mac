#!/bin/sh
# Development: launch VRChat in desktop mode in the running VM, as pressing Play in
# Steam and choosing "Play in Desktop (Non-VR) Mode" would; waits until VRChat has
# entered a world. The dialog is answered with xdotool relative to its window
# ("Always use this option" is left unticked).
#
#   scripts/guest-launch-vrchat.sh [--progress | --sign-in-bounds]
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ssh="$root/scripts/guest-ssh.sh"
steam_sign_in='
  export DISPLAY=:0
  signin_window() {
    for window in $(xdotool search --onlyvisible --class steam 2>/dev/null); do
      case "$(xdotool getwindowname "$window" 2>/dev/null)" in
        "Sign in to Steam") printf "%s\n" "$window"; return 0 ;;
      esac
    done
    return 1
  }
'
if [ "${1:-}" = --sign-in-bounds ]; then
  "$ssh" "$steam_sign_in"'
    window=$(signin_window) && xdotool getwindowgeometry --shell "$window"
  ' | head -c 256
  exit 0
fi
progress() { :; }
if [ "${1:-}" = --progress ]; then
  # Only this host script writes progress to stdout. Keep guest output in the launch log.
  exec 3>&1 1>&2
  progress() { printf '%s' "$1" >&3 || :; }
fi
steam_seen=no
steam_online=no
for i in $(seq 150); do
  if "$ssh" "$steam_sign_in"'
    client="$HOME/.local/share/Steam/steamrtarm64/steam"
    pid=
    for candidate in $(pgrep -x steam); do
      if [ "$(readlink "/proc/$candidate/exe")" = "$client" ]; then pid=$candidate; break; fi
    done
    [ -n "$pid" ] || exit 1
    start=$(LC_ALL=C ps -p "$pid" -o lstart=) || exit 1
    since=$(LC_ALL=C date -d "$start" "+%F %T") || exit 1
    # connection_log.txt persists across process and VM restarts.
    if LC_ALL=C awk -v since="$since" '\''
      /^\[[0-9-]+ [0-9:]+\] \[Logged (On|Off), / && substr($0, 2, 19) >= since {
        online = $0 ~ /\] \[Logged On, /
      }
      END { exit !online }
    '\'' "$HOME/.local/share/Steam/logs/connection_log.txt" 2>/dev/null &&
      kill -0 "$pid" 2>/dev/null; then exit 0; fi
    if signin_window >/dev/null; then exit 2; fi
    exit 1'; then
    steam_online=yes
    break
  elif [ "$?" -eq 2 ] && [ "$steam_seen" = no ]; then
    progress S
    steam_seen=yes
  fi
  sleep 2
done
[ "$steam_online" = yes ] || {
  echo "guest-launch-vrchat: Steam did not come online" >&2
  exit 10
}
"$ssh" 'pgrep -x VRChat.exe >/dev/null' && { progress W; echo "guest-launch-vrchat: VRChat is already running"; exit 0; }
progress R
logs='~/.local/share/Steam/steamapps/compatdata/438100/pfx/drive_c/users/steamuser/AppData/LocalLow/VRChat/VRChat'
# the newest log before this launch: only a newer one can report this session
before=$("$ssh" "ls -t $logs/output_log_*.txt 2>/dev/null | head -1")
dialog_count=$("$ssh" 'grep -ac "waiting for user response to ShowLaunchOption" ~/.local/share/Steam/logs/console_log.txt || true')
"$ssh" '
  R=$HOME/.local/share/Steam
  DISPLAY=:0 LD_LIBRARY_PATH=$R/steamrtarm64 setsid -f $R/steamrtarm64/steam steam://rungameid/438100 >/dev/null 2>&1 < /dev/null'
progress L
shown=
started=no
for i in $(seq 40); do
  if "$ssh" 'pgrep -x VRChat.exe >/dev/null'; then
    progress W
    started=yes
    break
  fi
  count=$("$ssh" 'grep -ac "waiting for user response to ShowLaunchOption" ~/.local/share/Steam/logs/console_log.txt || true')
  if [ "${count:-0}" -gt "${dialog_count:-0}" ]; then shown=yes; fi
  [ "$shown" = yes ] && break
  sleep 3
done
if [ "$shown" = yes ]; then
  progress D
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
if [ "$started" = no ]; then progress P; fi
logging=no
for i in $(seq 120); do
  result=$("$ssh" "pgrep -x VRChat.exe >/dev/null || exit 0
    f=\$(ls -t $logs/output_log_*.txt 2>/dev/null | head -1)
    if [ -z \"\$f\" ] || [ \"\$f\" = '$before' ]; then
      echo running
    elif grep -q 'Entering Room' \"\$f\"; then
      echo world
    else
      echo logging
    fi")
  case "$result" in
    running|logging|world)
      if [ "$started" = no ]; then progress W; started=yes; fi
      if [ "$result" != running ] && [ "$logging" = no ]; then progress F; logging=yes; fi
      [ "$result" = world ] && { echo "guest-launch-vrchat: in a world"; exit 0; }
      ;;
  esac
  sleep 5
done
echo "guest-launch-vrchat: VRChat did not reach a world (is the launch dialog or a login screen waiting?)" >&2
exit 1
