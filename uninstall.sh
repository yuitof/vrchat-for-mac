#!/bin/sh
# Remove VRChat for Mac from this Mac:
#
#   curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/uninstall.sh | sh
#
# Quits VRChat, then removes the app, the virtual disk with its SSH key (it holds
# the Steam sign-in and the VRChat installation), the logs, the shader cache, the launcher's settings
# and its camera and microphone permissions. Docker images and volumes that a source install
# (install.sh --from-source) left behind are removed when Docker is running. The screenshots
# folder chosen in Settings is kept. The uninstaller asks before deleting the virtual disk.
#
# Options (pass them after "sh -s --" when piping):
#   --keep-data   keep the virtual disk, so a later install keeps the Steam sign-in and VRChat
#   --yes         do not ask before deleting the virtual disk
#   --app PATH    the app to remove instead of /Applications/VRChat.app
#
# SPDX-License-Identifier: MIT

set -eu

app=/Applications/VRChat.app
keep_data=no
assume_yes=no
support="$HOME/Library/Application Support/VRChat for Mac"
bundle_id=org.vfm.launcher

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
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
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
case $app in
    *.app) ;;
    *) die "The app path must end in .app: $app" ;;
esac
[ "$(uname -s)" = Darwin ] || die "This uninstaller is for macOS."

step "Quitting VRChat"
if pgrep -x VRChatPictures >/dev/null 2>&1; then
    osascript -e "tell application id \"$bundle_id.pictures\" to quit" >/dev/null 2>&1 || true
fi
if pgrep -x VRChatForMac >/dev/null 2>&1; then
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
remove "$app" || die "Could not remove $app."
if [ "$keep_data" = no ]; then
    remove "$support" || die "The app is removed, but not its virtual disk in $support."
else
    remove "$support/Window State"
    # Versions up to 0.1.5 had widgets, with copies of screenshots.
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
# macOS keeps what those widgets showed here, screenshots included. It can refuse to let a terminal in.
for folder in "$HOME/Library/Containers/$bundle_id.widgets" "$HOME/Library/Application Scripts/$bundle_id.widgets"; do
    remove "$folder" 2>/dev/null || {
        say "    could not remove $folder; move it to the Trash in Finder"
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
