#!/bin/sh
# Install or update VRChat for Mac on an Apple silicon Mac:
#
#   curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/install.sh | sh
#
# The installer downloads the latest release, which GitHub Actions builds
# (.github/workflows/release.yml): VRChat.app and the Linux system for the virtual machine. It
# checks both against the release's SHA256SUMS and adds the VRChat and Steam artwork on this Mac,
# because the release does not contain it. A new install unpacks the virtual disk. An update
# starts the existing disk once with the new system attached and copies VRChat for Mac's files
# from it; the Steam sign-in and VRChat stay. Then it installs /Applications/VRChat.app. Nothing
# is compiled, and no developer tools, Homebrew or Docker are needed.
#
# Options (pass them after "sh -s --" when piping):
#   --check           only check the Mac
#   --app PATH        install the app at PATH instead of /Applications/VRChat.app
#   --press-kit DIR   use local copies of the Press Kit files (README) instead of downloading them
#   --version TAG     install the release TAG instead of the latest one
#   --from-source     build everything on this Mac instead (scripts/install-from-source.sh)
#   --in-place        keep the app already at --app (installed by Homebrew, for example): add the
#                     artwork to it and create or update the virtual disk with the system of the
#                     app's release. The app carries this script for that.
#   --disk-only       leave the app at --app unchanged: only create or update the virtual disk with
#                     the system of the app's release. Settings creates guest disks this way
#                     (ADR-0049). That starts no virtual machine, so VRChat can stay open. For an
#                     app built from source, it is the release that the source is based on, or the
#                     latest one if the build did not know it.
#   --capacity GB     how large a new virtual disk is, 64 without this. An existing one keeps its size.
#   --release-files DIR  use the release's VRChat.app.zip, system.img.tar.xz and SHA256SUMS in DIR
#                     instead of downloading them. The installer package carries them (ADR-0047).
#   --launcher-pid PID  the running app that started this update (ADR-0033); it does not
#                     count as a running VRChat
#
# VFM_REPO selects another GitHub repository (owner/name), VFM_BRANCH the branch that
# --from-source builds. VFM_INSTANCE selects another virtual machine instance.
#
# SPDX-License-Identifier: MIT

set -eu

repo=${VFM_REPO:-yuitof/vrchat-for-mac}
case $repo in
    https://github.com/*) repo=${repo#https://github.com/}; repo=${repo%.git} ;;
esac

# --from-source hands every other option to the source installer.
from_source=no
for arg do
    shift
    if [ "$arg" = --from-source ]; then from_source=yes; else set -- "$@" "$arg"; fi
done
if [ "$from_source" = yes ]; then
    script=$(mktemp "${TMPDIR:-/tmp}/vrchat-for-mac-install-from-source.XXXXXX")
    curl -fsSL --proto '=https' -o "$script" \
        "https://raw.githubusercontent.com/$repo/${VFM_BRANCH:-main}/scripts/install-from-source.sh"
    VFM_REPO="https://github.com/$repo.git"
    export VFM_REPO
    status=0
    sh "$script" "$@" || status=$?
    rm -f "$script"
    exit "$status"
fi

app=/Applications/VRChat.app
press_kit=
release_files=
version=
check_only=no
in_place=no
disk_only=no
system_version=
launcher_pid=
for arg do
    case $arg in --in-place) in_place=yes ;; esac
done
# Homebrew runs the cask's steps with a temporary HOME; the disk belongs in the user's own.
home=$HOME
if [ "$in_place" = yes ]; then
    # The user's record: name:password:uid:gid:class:change:expire:gecos:home:shell.
    home=$(id -P 2>/dev/null | cut -d: -f9)
    [ -n "$home" ] || home=$HOME
fi
# Free space in MB, as macOS counts it. Linux, Steam and VRChat take about 11 GB, and the rest is for
# updates, worlds and avatars. The app lowers the disk's capacity of 64 GB on a Mac without space for
# it. An update only needs room for the download and the unpacked system.
min_free_mb=16000
min_free_update_mb=5000
disk_capacity_gb=64
support="$home/Library/Application Support/VRChat for Mac"
logs="$home/Library/Logs/VRChat for Mac"
instance=${VFM_INSTANCE:-default}
if [ -z "${VFM_INSTANCE:-}" ] && [ ! -f "$support/Instances/default/system.img" ]; then
    # Settings can delete the disk named default. The app has then saved which one it uses.
    chosen=$(defaults read "$home/Library/Preferences/org.vfm.launcher" instance 2>/dev/null) || chosen=
    [ ! -f "$support/Instances/$chosen/system.img" ] || instance=$chosen
fi
case $instance in
    ''|*[!a-z0-9-]*) printf 'Error: Invalid VFM_INSTANCE: %s\n' "$instance" >&2; exit 1 ;;
esac
instance_dir="$support/Instances/$instance"
disk="$instance_dir/system.img"
key="$instance_dir/ssh/id_ed25519"
work=
log=
vm_pid=
problems=

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}
problem() {
    problems="$problems
  - $*"
}

usage() {
    say "Usage: install.sh [--check] [--app PATH] [--press-kit DIR] [--version TAG] [--in-place]"
    say "                  [--disk-only] [--capacity GB] [--release-files DIR] [--launcher-pid PID]"
    say "                  [--from-source]"
    say "       curl -fsSL https://raw.githubusercontent.com/$repo/main/install.sh | sh -s -- [options]"
}

read_app_version() {
    system_version=$(plutil -extract CFBundleShortVersionString raw -o - "$1/Contents/Info.plist" 2>/dev/null) ||
        die "Cannot read the version of $1."
}

parse_arguments() {
    while [ "$#" -gt 0 ]; do
        case $1 in
            --check) check_only=yes ;;
            --in-place) ;;   # read above
            --disk-only) disk_only=yes ;;
            --capacity)
                [ "$#" -ge 2 ] || { usage >&2; exit 2; }
                case $2 in ''|0*|*[!0-9]*|???????*) die "Invalid capacity: $2" ;; esac
                # The files of Linux, Steam and VRChat need this much.
                [ "$2" -ge 16 ] || die "The capacity is at least 16 GB."
                disk_capacity_gb=$2
                shift ;;
            --yes) ;;   # accepted for compatibility; nothing is installed with Homebrew
            --app)
                [ "$#" -ge 2 ] || { usage >&2; exit 2; }
                app=$2
                shift ;;
            --press-kit)
                [ "$#" -ge 2 ] || { usage >&2; exit 2; }
                press_kit=$2
                shift ;;
            --version)
                [ "$#" -ge 2 ] || { usage >&2; exit 2; }
                version=$2
                shift ;;
            --release-files)
                [ "$#" -ge 2 ] || { usage >&2; exit 2; }
                release_files=$2
                shift ;;
            --launcher-pid)
                [ "$#" -ge 2 ] || { usage >&2; exit 2; }
                launcher_pid=$2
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
    case $app in
        /*) ;;
        *) app="$(pwd)/$app" ;;
    esac
    if [ -n "$press_kit" ]; then
        [ -d "$press_kit" ] || die "Press Kit folder not found: $press_kit"
        press_kit=$(CDPATH= cd -- "$press_kit" && pwd)
    fi
    if [ -n "$release_files" ]; then
        [ -d "$release_files" ] || die "Release files folder not found: $release_files"
        release_files=$(CDPATH= cd -- "$release_files" && pwd)
    fi
    if [ "$in_place" = yes ] || [ "$disk_only" = yes ]; then
        [ -x "$app/Contents/MacOS/vfm-vmm" ] || die "No VRChat for Mac app at $app."
    fi
    # The app's release, so the system on the disk matches the app.
    if [ "$disk_only" = yes ]; then
        # scripts/build-app.sh records it. Read now: an update can replace the app meanwhile.
        [ -n "$version" ] ||
            version=$(plutil -extract VFMSystemRelease raw -o - "$app/Contents/Info.plist" 2>/dev/null) || version=
        system_version=${version#v}
    elif [ "$in_place" = yes ]; then
        read_app_version "$app"
        [ -n "$version" ] || version=v$system_version
    fi
    case $version in
        *[!A-Za-z0-9._-]*) die "Invalid release: $version" ;;
    esac
    case $launcher_pid in
        *[!0-9]*) die "Invalid launcher PID: $launcher_pid" ;;
    esac
}

check_mac() {
    step "Checking this Mac"
    [ "$(uname -s)" = Darwin ] || die "VRChat for Mac runs on macOS."
    [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ] ||
        die "VRChat for Mac needs a Mac with Apple silicon."
    [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" != 1 ] ||
        die "This Terminal runs under Rosetta. Open Terminal without Rosetta and run the installer again."
    macos=$(sw_vers -productVersion)
    [ "${macos%%.*}" -ge 26 ] || die "VRChat for Mac needs macOS 26 or later. This Mac runs macOS $macos."
    free_kib=$(df -Pk "$home" | awk 'NR == 2 { print $4 }')
    free_mb=$((free_kib * 1024 / 1000000))
    if [ -f "$disk" ]; then needed_mb=$min_free_update_mb; else needed_mb=$min_free_mb; fi
    [ "$free_mb" -ge "$needed_mb" ] ||
        problem "Free at least $((needed_mb / 1000)) GB on the startup disk. It has $((free_mb / 1000)).$((free_mb % 1000 / 100)) GB available."
    # Creating a disk next to an installed app starts nothing and replaces nothing.
    if [ "$disk_only" = no ] || [ -f "$disk" ]; then
        # The app that started this update waits for it and has not started its virtual machine.
        launchers=$(pgrep -x VRChatForMac 2>/dev/null | grep -vx "${launcher_pid:-0}" || true)
        if pgrep -x vfm-vmm >/dev/null 2>&1 || [ -n "$launchers" ] ||
            { [ -f "$disk" ] && lsof -t -- "$disk" >/dev/null 2>&1; }; then
            problem "Quit VRChat and shut down any running VRChat for Mac virtual machine."
        fi
        if lsof -nP -iTCP:2222 -sTCP:LISTEN >/dev/null 2>&1; then
            problem "Another program uses port 2222, which the installer needs to update the virtual disk. Quit it."
        fi
    fi
    if [ "$disk_only" = no ]; then
        app_parent=$(dirname -- "$app")
        [ "$in_place" = yes ] && app_parent=$app
        [ -d "$app_parent" ] && [ -w "$app_parent" ] || problem "Cannot write the app to $app_parent. Choose an existing folder you can write to."
    fi
    if [ -n "$problems" ]; then
        printf '\nFix these, then run the installer again:%s\n' "$problems" >&2
        exit 1
    fi
    say "This Mac is ready for VRChat for Mac."
}

release_url() {
    if [ -n "$version" ]; then
        printf 'https://github.com/%s/releases/download/%s/%s\n' "$repo" "$version" "$1"
    else
        printf 'https://github.com/%s/releases/latest/download/%s\n' "$repo" "$1"
    fi
}

# Downloads release file NAME into the work folder, or copies it from --release-files, and checks
# it against SHA256SUMS.
fetch() {
    name=$1
    file="$work/$name"
    if [ -n "$release_files" ]; then
        cp -- "$release_files/$name" "$file" || die "Could not copy $name from $release_files."
    else
        progress=--silent
        [ "${2:-}" = progress ] && progress=--progress-bar
        curl --fail --location --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 15 \
            $progress --show-error --output "$file" "$(release_url "$name")" ||
            die "Could not download $name from the release. See https://github.com/$repo/releases"
    fi
    [ "$name" = SHA256SUMS ] && return 0
    expected=$(awk -v name="$name" '$2 == name || $2 == "*" name { print $1 }' "$work/SHA256SUMS")
    [ -n "$expected" ] || die "SHA256SUMS does not list $name."
    actual=$(shasum -a 256 < "$file" | cut -d' ' -f1)
    [ "$actual" = "$expected" ] || die "Checksum mismatch for $name. Run the installer again."
}

ssh_guest() {
    ssh -q -i "$key" -p 2222 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=5 vfm@127.0.0.1 "$@" < /dev/null
}

stop_vm() {
    [ -n "$vm_pid" ] || return 0
    ssh_guest 'sudo -n systemctl poweroff' >> "$log" 2>&1 || true
    tries=0
    while kill -0 "$vm_pid" 2>/dev/null; do
        tries=$((tries + 1))
        if [ "$tries" -ge 180 ]; then
            kill "$vm_pid" 2>/dev/null || true
            sleep 2
            break
        fi
        sleep 1
    done
    vm_pid=
}

cleanup() {
    status=$?
    trap - EXIT
    stop_vm
    [ -z "$work" ] || rm -rf -- "$work"
    exit "$status"
}

prepare_app() {
    if [ -n "$release_files" ]; then
        step "Unpacking VRChat for Mac"
    else
        step "Downloading VRChat for Mac${version:+ $version}"
    fi
    fetch SHA256SUMS
    fetch VRChat.app.zip progress
    ditto -x -k "$work/VRChat.app.zip" "$work/app" || die "Could not unpack VRChat.app.zip."
    new_app="$work/app/VRChat.app"
    [ -x "$new_app/Contents/MacOS/vfm-vmm" ] || die "The downloaded app is incomplete."
    read_app_version "$new_app"
    rm -f "$work/VRChat.app.zip"
    add_artwork
}

# Adds the artwork to $new_app and signs it again.
add_artwork() {
    step "Adding the VRChat and Steam artwork"
    artwork="$new_app/Contents/Resources/Runtime/scripts/install-artwork.sh"
    if [ -n "$press_kit" ]; then
        sh "$artwork" --press-kit "$press_kit" "$new_app" || die "Could not add the artwork. See the messages above."
    else
        sh "$artwork" "$new_app" || die "Could not add the artwork. See the messages above."
    fi
}

prepare_key() {
    [ -f "$key" ] && [ -f "$key.pub" ] && return 0
    [ ! -e "$key" ] && [ ! -e "$key.pub" ] || die "The SSH key pair in $instance_dir/ssh is incomplete."
    mkdir -p -m 700 "$instance_dir"
    mkdir -p -m 700 "$instance_dir/ssh"
    ssh-keygen -q -t ed25519 -N '' -C "vrchat-for-mac@$instance" -f "$key" || die "Could not create the SSH key."
}

fetch_system() {
    [ -n "$release_files" ] || step "Downloading the Linux system for the virtual machine"
    fetch system.img.tar.xz progress
    # Settings shows the first word of these steps while it adds a disk (GuestDisks.swift).
    step "Unpacking the Linux system for the virtual machine"
    mkdir "$work/system"
    tar -xf "$work/system.img.tar.xz" -C "$work/system" system.img || die "Could not unpack the system image."
    rm -f "$work/system.img.tar.xz"
}

# Records the release whose system files the disk has. The app updates a disk with another record
# before it starts it (ADR-0049).
record_system() {
    printf '%s\n' "${system_version:-unknown}" > "$instance_dir/system-version" || die "Could not write to $instance_dir."
}

create_disk() {
    fetch_system
    step "Creating the virtual disk"
    # After the download, so a failed or cancelled one leaves no folder behind.
    prepare_key
    # Publish the disk only when it is complete.
    mv "$work/system/system.img" "$instance_dir/.system.img.new"
    # Sparse: the file only takes the space the guest uses. The guest grows its file system.
    # GB as macOS counts them, up to a whole MiB, so that the last block of the file system is complete.
    truncate -s "$(((disk_capacity_gb * 1000000000 + 1048575) / 1048576))M" "$instance_dir/.system.img.new"
    record_system
    mv -n "$instance_dir/.system.img.new" "$disk"
    [ ! -e "$instance_dir/.system.img.new" ] || die "Another installer created $disk at the same time."
    say "    $disk"
}

update_disk() {
    fetch_system
    step "Updating the system files on the virtual disk"
    say "    The virtual machine starts once. The Steam sign-in and VRChat stay on the disk."
    "$new_app/Contents/MacOS/vfm-vmm" --kernel "$new_app/Contents/Resources/Runtime/build/guest/Image" \
        --disk "$disk" --dev-ssh --no-gpu --no-snd --ssh-authorized-key "$key.pub" \
        --update-image "$work/system/system.img" < /dev/null >> "$log" 2>&1 &
    vm_pid=$!
    tries=0
    until ssh_guest true >> "$log" 2>&1; do
        kill -0 "$vm_pid" 2>/dev/null || die "The virtual machine stopped while starting. See $log"
        tries=$((tries + 1))
        [ "$tries" -lt 120 ] || die "The virtual machine did not start. See $log"
        sleep 2
    done
    ssh_guest 'set -e
        sudo -n mkdir -p /run/vfm-update
        sudo -n mount -o ro,noload /dev/vdb /run/vfm-update
        status=0
        sudo -n /run/vfm-update/usr/libexec/vfm/update-system /run/vfm-update || status=$?
        sudo -n umount /run/vfm-update
        exit $status' >> "$log" 2>&1 || die "Could not update the virtual disk. See $log"
    step "Shutting down the virtual machine"
    stop_vm
    record_system
}

install_app() {
    step "Installing $app"
    parent=$(dirname -- "$app")
    old=
    if [ -e "$app" ]; then
        old="$parent/.VRChat-previous.$$.app"
        mv "$app" "$old" || die "Could not move the previous app aside."
    fi
    if ! mv "$new_app" "$app"; then
        [ -z "$old" ] || mv "$old" "$app"
        die "Could not install the app at $app."
    fi
    [ -z "$old" ] || rm -rf -- "$old"
}

main() {
    parse_arguments "$@"
    check_mac
    [ "$check_only" = no ] || exit 0
    mkdir -p "$logs"
    log="$logs/install-$(date +%Y%m%d-%H%M%S).log"
    : > "$log"
    work=$(mktemp -d "${TMPDIR:-/tmp}/vrchat-for-mac-install.XXXXXX")
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    caffeinate -i -w $$ 2>/dev/null &

    if [ "$disk_only" = yes ]; then
        fetch SHA256SUMS
        new_app=$app
    elif [ "$in_place" = yes ]; then
        fetch SHA256SUMS
        new_app=$app
        add_artwork
    else
        prepare_app
    fi
    if [ -f "$disk" ]; then
        prepare_key
        update_disk
    else
        create_disk
    fi
    [ "$disk_only" = no ] || return 0
    [ "$in_place" = yes ] || install_app

    printf '\nVRChat for Mac is installed at %s.\n' "$app"
    say "Open it from Finder. The first launch installs Steam in the virtual machine and asks you to"
    say "sign in to Steam, then downloads VRChat. To use voice chat, allow microphone access when asked."
    [ "$in_place" = yes ] && return 0
    say "To remove VRChat for Mac, run:"
    say "  curl -fsSL https://raw.githubusercontent.com/$repo/main/uninstall.sh | sh"
}

main "$@"
