#!/bin/sh
# Install VRChat for Mac from source on an Apple silicon Mac:
#
#   curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/install.sh | sh
#
# The installer checks the Mac and the build tools and offers to install missing Homebrew
# packages. It clones the project into a temporary folder, builds the guest and VRChat.app,
# installs the app and deletes the clone. Afterwards, also after a failure, it removes the Docker
# build volumes and the builder images named in the build scripts, except those that existed
# before the run. Run it again to update: everything is built
# again, and the existing virtual disk keeps the Steam sign-in and VRChat installation while its
# VRChat for Mac system files are replaced.
#
# Options (pass them after "sh -s --" when piping):
#   --check           only check the Mac and the build tools
#   --yes             install missing Homebrew packages without asking
#   --app PATH        install the app at PATH instead of /Applications/VRChat.app
#   --press-kit DIR   use local copies of the Press Kit files (README) instead of downloading them
#
# VFM_REPO and VFM_BRANCH select another repository or branch. VFM_INSTANCE selects another
# virtual machine instance, as for the development scripts.
#
# SPDX-License-Identifier: MIT

set -eu

repo=${VFM_REPO:-https://github.com/yuitof/vrchat-for-mac.git}
branch=${VFM_BRANCH:-main}
app=/Applications/VRChat.app
press_kit=
check_only=no
assume_yes=no
# Estimate for the clone with its build outputs, Docker's images and build volumes, and the
# guest disk before Steam downloads VRChat.
min_free_gib=60
formulae="cmake libslirp meson mingw-w64 ninja"
# Named volumes of the build scripts. Their containers run with --rm.
docker_volumes="vfm-kernel-build vfm-fex-build vfm-wine-build-arm64 vfm-llvm15-aarch64"
support="$HOME/Library/Application Support/VRChat for Mac"
logs="$HOME/Library/Logs/VRChat for Mac"
instance=${VFM_INSTANCE:-default}
VFM_INSTANCE=$instance
export VFM_INSTANCE
disk="$support/Instances/$instance/system.img"
work=
src=
log=
vm_started=no
docker_snapshot=no
volumes_before=
builder_images=
images_before=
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
    say "Usage: install.sh [--check] [--yes] [--app PATH] [--press-kit DIR]"
    say "       curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/install.sh | sh -s -- [options]"
}

# Prompts read the terminal because the script itself arrives on standard input.
ask() {
    [ "$assume_yes" = yes ] && return 0
    { : < /dev/tty; } 2>/dev/null || return 1
    printf '%s [Y/n] ' "$1" > /dev/tty
    read -r answer < /dev/tty || return 1
    case $answer in
        ''|[Yy]|[Yy][Ee][Ss]) return 0 ;;
        *) return 1 ;;
    esac
}

# macOS has no timeout(1). SIGTERM, not SIGALRM, because Go programs such as docker ignore SIGALRM.
with_timeout() {
    seconds=$1
    shift
    "$@" &
    command_pid=$!
    # The watcher must not hold the caller's output open, or a command substitution waits for it.
    (sleep "$seconds" && kill -TERM "$command_pid") < /dev/null > /dev/null 2>&1 &
    watcher_pid=$!
    command_status=0
    wait "$command_pid" || command_status=$?
    kill "$watcher_pid" 2>/dev/null || true
    wait "$watcher_pid" 2>/dev/null || true
    return "$command_status"
}

parse_arguments() {
    while [ "$#" -gt 0 ]; do
        case $1 in
            --check) check_only=yes ;;
            --yes) assume_yes=yes ;;
            --app)
                [ "$#" -ge 2 ] || { usage >&2; exit 2; }
                app=$2
                shift ;;
            --press-kit)
                [ "$#" -ge 2 ] || { usage >&2; exit 2; }
                press_kit=$2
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
    case $instance in
        ''|*[!a-z0-9-]*) die "Invalid VFM_INSTANCE: $instance" ;;
    esac
}

check_system() {
    [ "$(uname -s)" = Darwin ] || die "VRChat for Mac runs on macOS."
    [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ] ||
        die "VRChat for Mac needs a Mac with Apple silicon."
    [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" != 1 ] ||
        die "This Terminal runs under Rosetta. Open Terminal without Rosetta and run the installer again."
    version=$(sw_vers -productVersion)
    [ "${version%%.*}" -ge 15 ] || die "VRChat for Mac needs macOS 15 or later. This Mac runs macOS $version."
}

check_space() {
    free_kib=$(df -Pk "$HOME" | awk 'NR == 2 { print $4 }')
    free_gib=$((free_kib / 1048576))
    [ "$free_gib" -ge "$min_free_gib" ] ||
        problem "Free at least $min_free_gib GB on the startup disk ($free_gib GB free). The build, Docker and the virtual disk need the space, and VRChat needs more later."
}

check_xcode() {
    developer=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
    if [ ! -x "$developer/usr/bin/xcodebuild" ]; then
        problem "Install Xcode from the App Store and open it once."
        return
    fi
    DEVELOPER_DIR=$developer
    export DEVELOPER_DIR
    if ! xcodebuild -license check >/dev/null 2>&1; then
        problem "Accept the Xcode license: sudo xcodebuild -license accept"
    elif ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
        problem "Finish setting up Xcode: sudo xcodebuild -runFirstLaunch"
    elif ! xcrun metal --version >/dev/null 2>&1; then
        problem "Install Xcode's Metal toolchain: xcodebuild -downloadComponent MetalToolchain"
    fi
    command -v git >/dev/null 2>&1 && git --version >/dev/null 2>&1 || problem "Git is unavailable. Check the Xcode installation."
    command -v python3 >/dev/null 2>&1 && python3 -c '' 2>/dev/null || problem "Python 3 is unavailable. Check the Xcode installation."
}

check_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        problem "Install Docker Desktop (https://www.docker.com/products/docker-desktop/) and start it."
    elif ! with_timeout 30 docker info >/dev/null 2>&1; then
        problem "Start Docker Desktop and wait until it reports that it is running."
    fi
}

check_homebrew() {
    brew=$(command -v brew 2>/dev/null || true)
    [ -n "$brew" ] || [ ! -x /opt/homebrew/bin/brew ] || brew=/opt/homebrew/bin/brew
    if [ -z "$brew" ]; then
        problem "Install Homebrew (https://brew.sh), then run the installer again."
        return
    fi
    PATH="$(dirname -- "$brew"):$PATH"
    missing=
    for formula in $formulae; do
        "$brew" list --versions "$formula" >/dev/null 2>&1 || missing="$missing $formula"
    done
    command -v cargo >/dev/null 2>&1 || missing="$missing rust"
    missing=${missing# }
    [ -n "$missing" ] || return 0
    say "Missing Homebrew packages: $missing"
    if [ "$check_only" = no ] && ask "Install them with Homebrew now?"; then
        # shellcheck disable=SC2086 # one word per package
        "$brew" install $missing < /dev/null || problem "Homebrew could not install: $missing"
        hash -r
        command -v cargo >/dev/null 2>&1 || problem "Rust is installed, but cargo is not on PATH."
    else
        problem "Install the missing packages: brew install $missing"
    fi
}

check_idle() {
    if pgrep -x vfm-vmm >/dev/null 2>&1 || pgrep -f '/Contents/MacOS/VRChatForMac' >/dev/null 2>&1 ||
        { [ -f "$disk" ] && lsof -t -- "$disk" >/dev/null 2>&1; }; then
        problem "Quit VRChat and shut down any running VRChat for Mac virtual machine."
    fi
    app_parent=$(dirname -- "$app")
    [ -d "$app_parent" ] && [ -w "$app_parent" ] || problem "Cannot write the app to $app_parent. Choose an existing folder you can write to."
}

check_mac() {
    step "Checking this Mac"
    check_system
    check_space
    check_xcode
    check_docker
    check_homebrew
    check_idle
    if [ -n "$problems" ]; then
        printf '\nFix these, then run the installer again:%s\n' "$problems" >&2
        exit 1
    fi
    say "This Mac is ready to build VRChat for Mac."
}

# Runs one build step in the clone. Its output goes to the log.
run_step() {
    title=$1
    shift
    step "$title"
    printf '\n==> %s\n$ %s\n' "$title" "$*" >> "$log"
    started=$(date +%s)
    if ! (cd "$src" && "$@") < /dev/null >> "$log" 2>&1; then
        printf '\nThis step failed. The end of the log:\n\n' >&2
        tail -n 25 "$log" >&2
        printf '\nFull log: %s\n' "$log" >&2
        exit 1
    fi
    elapsed=$(($(date +%s) - started))
    if [ "$elapsed" -lt 60 ]; then
        say "    done in $elapsed s"
    else
        say "    done in $((elapsed / 60)) min"
    fi
}

stop_guest() {
    [ "$vm_started" = yes ] || return 0
    "$src/scripts/guest-poweroff.sh" < /dev/null >> "$log" 2>&1 || true
    # vm-restart.sh starts the VMM by a relative path. The VMM keeps the disk open until it exits.
    tries=0
    while lsof -t -- "$disk" >/dev/null 2>&1; do
        tries=$((tries + 1))
        if [ "$tries" -ge 180 ]; then
            printf 'The virtual machine did not shut down. Quit it with "pkill -x vfm-vmm" before opening VRChat.\n' >&2
            return 1
        fi
        sleep 1
    done
    vm_started=no
}

# The images the build scripts pull: the default reference of each image=${..._IMAGE:-reference}
# line, such as a digest-pinned fedora@sha256:... One reference covers every platform pulled
# under it in Docker's containerd image store, which Docker Desktop uses by default.
find_builder_images() {
    sed -n 's/^image=\${[A-Z_]*:-\([^}]*\)}$/\1/p' \
        "$src"/scripts/*.sh "$src"/guest/*/build.sh "$src"/gpu/client/guest/build.sh | sort -u
}

# Records which volumes and images exist before the build. Cleanup keeps those.
snapshot_docker() {
    for volume in $docker_volumes; do
        if with_timeout 30 docker volume inspect "$volume" >/dev/null 2>&1; then
            volumes_before="$volumes_before $volume"
        fi
    done
    builder_images=$(find_builder_images)
    [ -n "$builder_images" ] || die "Could not find the builder images in the build scripts."
    for image in $builder_images; do
        if with_timeout 30 docker image inspect "$image" >/dev/null 2>&1; then
            images_before="$images_before $image"
        fi
    done
    docker_snapshot=yes
}

clean_docker() {
    [ "$docker_snapshot" = yes ] || return 0
    docker_snapshot=no
    step "Removing the Docker volumes and images used by the build"
    leftover=
    for volume in $docker_volumes; do
        case " $volumes_before " in
            *" $volume "*) continue ;;
        esac
        with_timeout 30 docker volume inspect "$volume" >/dev/null 2>&1 || continue
        with_timeout 120 docker volume rm "$volume" >> "$log" 2>&1 || leftover="$leftover $volume"
    done
    for image in $builder_images; do
        case " $images_before " in
            *" $image "*) continue ;;
        esac
        with_timeout 30 docker image inspect "$image" >/dev/null 2>&1 || continue
        with_timeout 120 docker image rm "$image" >> "$log" 2>&1 || leftover="$leftover $image"
    done
    [ -z "$leftover" ] || say "Some Docker data could not be removed:$leftover. Remove it in Docker Desktop."
}

cleanup() {
    status=$?
    trap - EXIT
    stop_guest || status=1
    clean_docker
    if [ -n "$work" ] && [ -d "$work" ]; then
        chmod -R u+w "$work" 2>/dev/null || true
        rm -rf -- "$work"
    fi
    exit "$status"
}

update_guest() {
    mkdir -p "$src/build/logs"
    vm_started=yes
    run_step "Starting the virtual machine to update it" scripts/vm-restart.sh --cmdline vfm.launcher
    run_step "Updating the system files on the virtual disk" scripts/guest-install-dev.sh
    step "Shutting down the virtual machine"
    stop_guest || exit 1
}

main() {
    parse_arguments "$@"
    PATH="$PATH:/usr/local/bin:$HOME/.docker/bin:$HOME/.cargo/bin"
    export PATH
    check_mac
    [ "$check_only" = no ] || exit 0

    mkdir -p "$logs"
    log="$logs/install-$(date +%Y%m%d-%H%M%S).log"
    : > "$log"
    work=$(mktemp -d "${TMPDIR:-/tmp}/vrchat-for-mac-install.XXXXXX")
    src="$work/vrchat-for-mac"
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    caffeinate -i -w $$ 2>/dev/null &

    say ""
    say "The build takes a long time and downloads several gigabytes."
    say "Progress is logged to $log"
    step "Downloading VRChat for Mac ($branch)"
    git clone --quiet --depth 1 --branch "$branch" -- "$repo" "$src" < /dev/null >> "$log" 2>&1 ||
        die "Could not clone $repo ($branch). See $log"
    snapshot_docker

    run_step "Building the guest kernel" scripts/build-kernel.sh
    run_step "Building the x86-64 graphics runtime for FEX" scripts/build-fex-rootfs.sh
    run_step "Building FEX" scripts/build-fex-eac.sh
    run_step "Building DXMT for macOS (includes LLVM 15)" scripts/build-dxmt-host.sh
    run_step "Building Wine libraries for DXMT" scripts/build-wine-pieces.sh
    run_step "Building DXMT for Windows" scripts/build-dxmt-pe.sh
    run_step "Building the guest graphics client" gpu/client/guest/build.sh
    run_step "Building the guest input agent" guest/input-agent/build.sh
    run_step "Building the virtual machine runtime" scripts/build-vmm.sh

    if [ -f "$disk" ]; then
        update_guest
    else
        run_step "Creating the virtual disk" scripts/build-rootfs.sh
    fi

    if [ -n "$press_kit" ]; then
        run_step "Building and installing VRChat.app" scripts/build-app.sh --press-kit "$press_kit" "$app"
    else
        run_step "Building and installing VRChat.app" scripts/build-app.sh --download-press-kit "$app"
    fi

    clean_docker
    step "Removing the build folder"
    trap - EXIT
    build_folder=$work
    work=
    chmod -R u+w "$build_folder" 2>/dev/null || true
    rm -rf -- "$build_folder" || say "Could not remove the build folder $build_folder completely."

    printf '\nVRChat for Mac is installed at %s.\n' "$app"
    say "Open it from Finder. The first launch installs Steam in the virtual machine and asks you to"
    say "sign in to Steam, then downloads VRChat. To use voice chat, allow microphone access when asked."
}

main "$@"
