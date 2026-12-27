#!/bin/sh
# Remove VRChat for Mac from this Mac:
#
#   curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/uninstall.sh | sh
#
# Quits VRChat, then removes the app with its widgets, the virtual disk with its SSH key (it holds
# the Steam sign-in and the VRChat installation), the logs, the shader cache, the launcher's settings
# and its camera and microphone permissions. Docker images and volumes that a source install
# (install.sh --from-source) left behind are removed when Docker is running. The screenshots
# folder chosen in Settings is kept. The uninstaller asks before deleting the virtual disk.
#
# Options (pass them after "sh -s --" when piping):
#   --keep-data   keep the virtual disk, so a later install keeps the Steam sign-in and VRChat
#   --yes         do not ask before deleting the virtual disk
#   --app PATH    the app to remove instead of /Applications/VRChat.app
#   --from-app PID  the running app that started this (VRChat > Uninstall, ADR-0063). It has asked
#                 the user and quits by itself. The app and the virtual disk go to the Trash, and
#                 an alert shows the result.
#
# SPDX-License-Identifier: MIT

set -eu

app=/Applications/VRChat.app
keep_data=no
assume_yes=no
launcher_pid=
left_over=
support="$HOME/Library/Application Support/VRChat for Mac"
bundle_id=org.vfm.launcher

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() {
    printf 'Error: %s\n' "$*" >&2
    [ -z "$launcher_pid" ] || show_result "VRChat for Mac wasn’t uninstalled" "$*"
    exit 1
}

# The app that started the uninstaller is gone by now, and there is no terminal.
show_result() {
    trap - EXIT
    osascript - "$1" "$2" >/dev/null 2>&1 <<'EOS' || true
on run argv
    activate
    display alert (item 1 of argv) message (item 2 of argv)
end run
EOS
}

usage() {
    say "Usage: uninstall.sh [--keep-data] [--yes] [--app PATH]"
    say "       curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/uninstall.sh | sh -s -- [options]"
}

# Prompts read the terminal because the script itself arrives on standard input.
ask() {
    [ "$assume_yes" = yes ] && return 0
    { : < /dev/tty; } 2>/dev/null || return 1
    printf '%s [y/N] ' "$1" > /dev/tty
    read -r answer < /dev/tty || return 1
    case $answer in
        [Yy]|[Yy][Ee][Ss]) return 0 ;;
        *) return 1 ;;
    esac
}

while [ "$#" -gt 0 ]; do
    case $1 in
        --keep-data) keep_data=yes ;;
        --yes) assume_yes=yes ;;
        --app)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            app=$2
            shift ;;
        --from-app)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            launcher_pid=$2
            assume_yes=yes
            shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
case $app in
    *.app) ;;
    *) die "The app path must end in .app: $app" ;;
esac
case $launcher_pid in
    *[!0-9]*) launcher_pid=; die "Invalid launcher PID." ;;
esac
[ "$(uname -s)" = Darwin ] || die "This uninstaller is for macOS."
[ -z "$launcher_pid" ] || trap 'die "The uninstaller stopped before it was done."' EXIT

step "Quitting VRChat"
# Quitting another app needs the user's permission, so the app that started this quits both itself.
if [ -z "$launcher_pid" ] && pgrep -x VRChatPictures >/dev/null 2>&1; then
    osascript -e "tell application id \"$bundle_id.pictures\" to quit" >/dev/null 2>&1 || true
fi
if [ -z "$launcher_pid" ] && pgrep -x VRChatForMac >/dev/null 2>&1; then
    # The launcher shuts Steam and the virtual machine down cleanly.
    osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
fi
tries=0
while pgrep -x VRChatForMac >/dev/null 2>&1 || pgrep -x vfm-vmm >/dev/null 2>&1; do
    tries=$((tries + 1))
    [ "$tries" -lt 180 ] || die "VRChat for Mac is still running. Quit it, then uninstall it again."
    sleep 1
done
say "    VRChat for Mac is not running."

if [ "$keep_data" = no ] && [ -d "$support/Instances" ]; then
    say ""
    say "The virtual disk holds your Steam sign-in and the VRChat installation:"
    say "  $support"
    if ! ask "Delete it?"; then
        keep_data=yes
        say "Keeping the virtual disk. Run the uninstaller with --yes to delete it without asking."
    fi
fi

step "Removing VRChat for Mac"
remove() {
    if [ -e "$1" ] || [ -L "$1" ]; then
        rm -rf -- "$1" && say "    removed $1"
    fi
}
# From the app, what cannot be downloaded again can be put back until the Trash is emptied.
discard() {
    if [ -z "$launcher_pid" ]; then
        remove "$1"
    elif [ -e "$1" ]; then
        trash -s "$1" && say "    moved $1 to the Trash"
    fi
}
discard "$app" || die "Could not remove $app."
if [ "$keep_data" = no ]; then
    discard "$support" || die "The app is removed, but not its virtual disk in $support."
else
    remove "$support/Window State"
    # Copies of screenshots and artworks. The play time stays with the disk.
    remove "$support/Widgets/Artworks"
    remove "$support/Widgets/Pictures"
    remove "$support/Widgets/pictures.json"
    remove "$support/Widgets/settings.json"
fi
remove "$HOME/Library/Logs/VRChat for Mac"
remove "$HOME/Library/Caches/vfm"
remove "$HOME/Library/Saved Application State/$bundle_id.savedState"
if defaults read "$bundle_id" >/dev/null 2>&1; then
    defaults delete "$bundle_id" >/dev/null 2>&1 || true
    say "    removed the launcher's settings"
fi
remove "$HOME/Library/Preferences/$bundle_id.plist"
defaults delete "$bundle_id.pictures" >/dev/null 2>&1 || true
remove "$HOME/Library/Preferences/$bundle_id.pictures.plist"
remove "$HOME/Library/Saved Application State/$bundle_id.pictures.savedState"
# macOS keeps what the widgets showed here, screenshots included. It can refuse to let a terminal in.
for folder in "$HOME/Library/Containers/$bundle_id.widgets" "$HOME/Library/Application Scripts/$bundle_id.widgets"; do
    remove "$folder" 2>/dev/null || {
        say "    could not remove $folder; move it to the Trash in Finder"
        left_over="$left_over
$folder"
    }
done
for service in Camera Microphone; do
    tccutil reset "$service" "$bundle_id" >/dev/null 2>&1 || true
done
say "    reset camera and microphone permissions"

# Source installs tag the Docker images they pull and label the volumes they create.
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    images=$(docker image ls -q --filter 'reference=vfm-ephemeral/*' 2>/dev/null | sort -u)
    volumes=$(docker volume ls -q --filter label=org.vfm.installer=ephemeral 2>/dev/null)
    if [ -n "$images$volumes" ]; then
        step "Removing Docker data from source installs"
        for image in $(docker image ls --format '{{.Repository}}:{{.Tag}}' --filter 'reference=vfm-ephemeral/*'); do
            docker image rm "$image" >/dev/null 2>&1 && say "    removed $image" || true
        done
        for volume in $volumes; do
            docker volume rm "$volume" >/dev/null 2>&1 && say "    removed volume $volume" || true
        done
    fi
fi

printf '\nVRChat for Mac is removed.\n'
[ "$keep_data" = no ] || say "The virtual disk is kept in $support."
say "Your VRChat screenshots folder is kept."
[ -n "$launcher_pid" ] || exit 0

if [ "$keep_data" = no ]; then
    result="The app and its guest disks are in the Trash. Empty it to free up their storage space."
else
    result="The app is in the Trash. Your guest disks are still in Library/Application Support/VRChat for Mac in your home folder."
fi
result="$result Your VRChat screenshots folder is kept."
[ -z "$left_over" ] || result="$result

macOS didn’t allow removing these folders. You can move them to the Trash in Finder:$left_over"
show_result "VRChat for Mac was uninstalled" "$result"
