#!/bin/sh
# Development: launch VRChat in desktop mode in the running VM, as pressing Play in
# Steam and choosing "Play in Desktop (Non-VR) Mode" would; waits until VRChat has
# entered a world. The dialog is answered with xdotool relative to its window
# ("Always use this option" is left unticked).
#
#   scripts/guest-launch-vrchat.sh [--progress | --sign-in-bounds]
# The managed app exchanges newline-delimited progress and agreement decisions.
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
  # Keep ordinary guest output in the launch log.
  exec 3>&1 1>&2
  progress() { printf '%s\n' "$1" >&3 || :; }
fi
steam_check() {
  # All callers pass fixed operation names and fixed numeric app IDs.
  "$ssh" /usr/libexec/vfm/steam-startup "$@"
}

steam_running() {
  "$ssh" 'pgrep -x steam >/dev/null'
}

start_steam() {
  # steam_mode is either empty or the fixed guest-local debugger argument.
  "$ssh" 'version='"$steam_version"' mode='"$steam_mode"'
    set -eu
    export DISPLAY=:0
    pgrep -x steam >/dev/null && exit 0
    for i in $(seq 30); do
      if xdpyinfo >/dev/null 2>&1; then break; fi
      [ "$i" -lt 30 ] || exit 1
      sleep 1
    done
    helper=/usr/libexec/vfm/steam-startup
    tool=proton_experimental
    if [ -f /usr/share/vfm/dxmt/d3d11.dll ]; then
      # Steam reads compatibilitytools.d only when it starts. Register proton-dxmt
      # now (a placeholder until Proton Experimental is installed) and map VRChat
      # to it, so the first session never restarts to change tools.
      /usr/libexec/vfm/install-proton-dxmt >/dev/null
      tool=proton-dxmt
    fi
    if [ "$("$helper" compat-tool)" != "$tool" ]; then
      /usr/libexec/vfm/steam-set-compat-tool 438100 "$tool"
    fi
    setsid -f /usr/libexec/vfm/steam --network-checked "$version" ${mode:+"$mode"} </dev/null >/dev/null 2>&1
  '
}

wait_for_steam() {
  sign_in_reported=no
  stopped=0
  attempts=0
  while [ "$attempts" -lt 180 ] || [ "$sign_in_reported" = yes ]; do
    if steam_check online; then return 0; fi
    if [ "$sign_in_reported" = no ] &&
       "$ssh" "$steam_sign_in"'signin_window >/dev/null'; then
      progress "$1"
      sign_in_reported=yes
    fi
    if "$ssh" 'pgrep -x steam >/dev/null'; then
      stopped=0
    else
      stopped=$((stopped + 1))
      [ "$stopped" -lt 6 ] || break
    fi
    attempts=$((attempts + 1))
    sleep 2
  done
  echo "guest-launch-vrchat: Steam did not come online" >&2
  return 1
}

restart_steam() {
  steam_check shutdown || return 1
  for i in $(seq 60); do
    if "$ssh" '! pgrep -x steam >/dev/null'; then break; fi
    if [ "$i" -eq 60 ]; then return 1; fi
    sleep 1
  done
  start_steam
}

progress N
steam_mode=-cef-enable-debugging
if ! "$ssh" 'test -x /usr/libexec/vfm/steam-startup'; then
  echo "guest-launch-vrchat: missing steam-startup in the development guest" >&2
  exit 18
fi
if ! "$ssh" 'test -x /usr/libexec/vfm/steam-agreement'; then
  echo "guest-launch-vrchat: missing steam-agreement in the development guest" >&2
  exit 19
fi
if steam_version=$(steam_check network); then
  case "$steam_version" in ''|*[!0-9]*) exit 12 ;; esac
else
  result=$?
  echo "guest-launch-vrchat: the guest could not reach Valve's Steam update service" >&2
  case "$result" in
    6) exit 15 ;;
    28) exit 16 ;;
    35|51|60) exit 17 ;;
    *) exit 11 ;;
  esac
fi
"$ssh" 'pgrep -x VRChat.exe >/dev/null' && { progress W; exit 0; }
if ! steam_check client-installed; then progress I; fi
if ! steam_check client-current "$steam_version" && "$ssh" 'pgrep -x steam >/dev/null'; then
  restart_steam || exit 12
else
  start_steam || exit 12
fi
# A fresh install can take longer than Steam's reconnect grace period.
for i in $(seq 300); do
  if steam_check client-installed; then break; fi
  if [ "$i" -eq 300 ]; then exit 12; fi
  sleep 2
done
progress U
for i in $(seq 300); do
  if steam_check client-current "$steam_version"; then break; fi
  if [ "$i" -eq 300 ]; then
    echo "guest-launch-vrchat: Steam did not finish applying its client update" >&2
    exit 12
  fi
  sleep 2
done
wait_for_steam S || exit 10
if ! steam_check debugging; then
  progress Q
  restart_steam || exit 12
  wait_for_steam A || exit 10
fi

"$ssh" 'pgrep -x VRChat.exe >/dev/null' && { progress W; echo "guest-launch-vrchat: VRChat is already running"; exit 0; }
progress G
expected_build=$(steam_check refresh) || exit 13
case "$expected_build" in ''|*[!0-9]*) exit 13 ;; esac
game_state=$(steam_check game-state "$expected_build") || exit 13
if [ "$game_state" = missing ]; then
  # Steam needs the free app license before it can check the account's agreements.
  steam_check license || exit 19
fi
if [ "${1:-}" = --progress ]; then
  "$ssh" /usr/libexec/vfm/steam-agreement >&3 || exit 19
else
  "$ssh" /usr/libexec/vfm/steam-agreement --interactive || exit 19
fi
# Prepare Proton, FEX and the runtime before requesting the game, so Steam never
# resolves the tool's requirements while it starts VRChat's install (a first-run
# Steam aborted with heap corruption when it did both at once).
progress T
if ! steam_check proton-installed; then
  steam_check install 1493710 || exit 14
fi
if ! steam_check fex-installed; then
  steam_check install 3127680 || exit 14
fi
for i in $(seq 900); do
  if steam_check proton-installed && steam_check fex-installed; then break; fi
  if [ "$((i % 15))" -eq 0 ] && ! steam_running; then
    echo "guest-launch-vrchat: Steam exited while preparing VRChat" >&2
    exit 12
  fi
  if [ "$i" -eq 900 ]; then exit 14; fi
  sleep 2
done
if [ "$(steam_check compat-tool)" = proton-dxmt ]; then
  # Fill the registered tool from Proton Experimental in this session.
  "$ssh" /usr/libexec/vfm/install-proton-dxmt >&2 || exit 14
  steam_check tool-ready || exit 14
  # Request the runtime the tool's manifest names before the game needs it.
  if ! steam_check runtime-installed; then
    steam_check install-runtime || exit 14
  fi
  for i in $(seq 900); do
    if steam_check runtime-installed; then break; fi
    if [ "$((i % 15))" -eq 0 ] && ! steam_running; then
      echo "guest-launch-vrchat: Steam exited while preparing VRChat" >&2
      exit 12
    fi
    if [ "$i" -eq 900 ]; then exit 14; fi
    sleep 2
  done
fi
# The Steam wrapper applies the Linux-fidelity FEX (ADR-0013) when Steam starts.
# A first session installs FEX later, so apply it before the game uses it.
"$ssh" '[ ! -f /usr/share/vfm/fex-eac.tar ] || /usr/libexec/vfm/install-fex-eac' >&2 || exit 14

progress C
agreement_count=$("$ssh" 'grep -ac "AppID 438100, .*waiting for user response to ShowEula" ~/.local/share/Steam/logs/console_log.txt || true')
unexpected_agreement() {
  count=$("$ssh" 'grep -ac "AppID 438100, .*waiting for user response to ShowEula" ~/.local/share/Steam/logs/console_log.txt || true')
  if [ "${count:-0}" -gt "${agreement_count:-0}" ]; then
    echo "guest-launch-vrchat: Steam requested another VRChat agreement after preflight" >&2
    exit 19
  fi
}
case "$game_state" in
  missing|installing|wrong-build)
    progress H
    steam_check install 438100 || exit 13
    ;;
  updating)
    progress J
    steam_check install 438100 || exit 13
    ;;
  ready|checking) ;;
  *) exit 13 ;;
esac

for i in $(seq 900); do
  unexpected_agreement
  if [ "$((i % 15))" -eq 0 ] && ! steam_running; then
    echo "guest-launch-vrchat: Steam exited while preparing VRChat" >&2
    exit 12
  fi
  game_state=$(steam_check game-state "$expected_build") || exit 13
  case "$game_state" in
    ready) break ;;
    missing|wrong-build)
      if [ "$i" -eq 6 ] && [ "$game_state" = missing ]; then
        # Steam may still have been applying the free license on the first request.
        steam_check install 438100 || exit 13
      fi
      if [ "$i" -eq 30 ]; then
        echo "guest-launch-vrchat: Steam did not queue the Windows VRChat build" >&2
        exit 13
      fi
      ;;
    installing) progress H ;;
    updating)
      progress J
      if [ "$((i % 30))" -eq 0 ]; then
        # A build can be published while Steam is already downloading another.
        expected_build=$(steam_check refresh) || exit 13
        case "$expected_build" in ''|*[!0-9]*) exit 13 ;; esac
      fi
      ;;
    checking) ;;
    *) exit 13 ;;
  esac
  if [ "$i" -eq 900 ]; then exit 13; fi
  sleep 2
done

if steam_check transient-session; then
  # Restarting discards a session signed in without Remember me. Preserve it;
  # the mapping is set before Steam starts, so this restart is a fallback only.
  if [ "$(steam_check compat-tool)" != proton-dxmt ]; then
    restart_steam || exit 10
  fi
else
  steam_mode=
  restart_steam || exit 10
fi
wait_for_steam X || exit 10
"$ssh" 'test -x "$HOME/.local/share/Steam/compatibilitytools.d/proton-dxmt/proton"' || exit 14
progress R
logs='~/.local/share/Steam/steamapps/compatdata/438100/pfx/drive_c/users/steamuser/AppData/LocalLow/VRChat/VRChat'
# the newest log before this launch: only a newer one can report this session
before=$("$ssh" "ls -t $logs/output_log_*.txt 2>/dev/null | head -1")
dialog_count=$("$ssh" 'grep -ac "AppID 438100, .*waiting for user response to ShowLaunchOption" ~/.local/share/Steam/logs/console_log.txt || true')
"$ssh" '
  R=$HOME/.local/share/Steam
  DISPLAY=:0 LD_LIBRARY_PATH=$R/steamrtarm64 setsid -f $R/steamrtarm64/steam steam://rungameid/438100 >/dev/null 2>&1 < /dev/null'
progress L
shown=
started=no
for i in $(seq 40); do
  unexpected_agreement
  if "$ssh" 'pgrep -x VRChat.exe >/dev/null'; then
    progress W
    started=yes
    break
  fi
  count=$("$ssh" 'grep -ac "AppID 438100, .*waiting for user response to ShowLaunchOption" ~/.local/share/Steam/logs/console_log.txt || true')
  if [ "${count:-0}" -gt "${dialog_count:-0}" ]; then shown=yes; fi
  [ "$shown" = yes ] && break
  sleep 3
done
if [ "$shown" = yes ]; then
  progress D
  sleep 3
  unexpected_agreement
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
  if [ "$started" = no ]; then unexpected_agreement; fi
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
