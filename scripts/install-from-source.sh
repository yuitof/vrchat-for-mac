#!/bin/sh
# Install VRChat for Mac from source on an Apple silicon Mac (development; install.sh downloads
# the prebuilt release instead):
#
#   curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/install.sh | sh -s -- --from-source
#
# The installer checks the Mac and the build tools and offers to install missing Homebrew
# packages. It clones the project into a temporary folder, builds the guest and VRChat.app,
# installs the app and deletes the clone. It downloads the Docker images the build needs itself
# and tags them in vfm-ephemeral/, and labels the build volumes it creates. Afterwards, also after
# a failure, it removes what carries that tag or label. Images and volumes that existed before
# stay. Run it again to update: everything is built again, and the existing virtual disk keeps
# the Steam sign-in and VRChat installation while its VRChat for Mac system files are replaced.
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
formulae="libslirp meson ninja"
# Named volumes of the build scripts. Their containers run with --rm.
docker_volumes="vfm-kernel-build vfm-fex-build vfm-wine-build-arm64"
# The builder images the installer's steps run, as VARIABLE:platform. Each build script reads its
# image from the variable, with a release tag on its image= line. gpu/client/guest/build.sh
# runs ROOTFS_BUILDER_IMAGE for both platforms.
builder_pairs="KERNEL_BUILDER_IMAGE:linux/arm64 FEX_ROOTFS_BUILDER_IMAGE:linux/amd64
    FEX_BUILDER_IMAGE:linux/arm64 WINE_BUILDER_IMAGE:linux/arm64 ROOTFS_BUILDER_IMAGE:linux/arm64
    ROOTFS_BUILDER_IMAGE:linux/amd64 WINE_AUDIO_BUILDER_IMAGE:linux/amd64 AIRCONV_BUILDER_IMAGE:linux/arm64"
# Images the installer pulls get a tag in this repository and volumes it creates get this label.
# Cleanup selects by them, so it also finds what an interrupted run left behind.
ephemeral_repository=vfm-ephemeral
ephemeral_label=org.vfm.installer=ephemeral
support="$HOME/Library/Application Support/VRChat for Mac"
logs="$HOME/Library/Logs/VRChat for Mac"
instance=${VFM_INSTANCE:-default}
VFM_INSTANCE=$instance
export VFM_INSTANCE
disk="$support/Instances/$instance/system.img"
work_prefix="${TMPDIR:-/tmp}/vrchat-for-mac-install."
work=
src=
log=
vm_started=no
docker_ready=no
builder_items=
builder_refs=
known_refs=
present_before=
pulled=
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
    say "Usage: install.sh --from-source [--check] [--yes] [--app PATH] [--press-kit DIR]"
    say "       curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/install.sh | sh -s -- --from-source [options]"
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
    [ "${version%%.*}" -ge 26 ] || die "VRChat for Mac needs macOS 26 or later. This Mac runs macOS $version."
}

check_space() {
    free_kib=$(df -Pk "$HOME" | awk 'NR == 2 { print $4 }')
    free_gib=$((free_kib / 1048576))
    [ "$free_gib" -ge "$min_free_gib" ] ||
        problem "Free at least $min_free_gib GB on the startup disk ($free_gib GB free). The build, Docker and the virtual disk need the space, and VRChat needs more later."
}

# The developer directories of the copies of Xcode, best first: DEVELOPER_DIR, xcode-select,
# /Applications/Xcode.app, the other /Applications/Xcode*.app, then any Spotlight finds. The same
# search as scripts/find-xcode.sh, which is not here yet: this runs before the checkout.
find_xcodes() {
    {
        [ -z "${DEVELOPER_DIR:-}" ] || printf '%s\n' "${DEVELOPER_DIR%/}"
        env -u DEVELOPER_DIR xcode-select -p 2>/dev/null || true
        printf '%s\n' /Applications/Xcode.app/Contents/Developer
        for xcode in /Applications/Xcode*.app; do
            printf '%s\n' "$xcode/Contents/Developer"
        done
        mdfind "kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'" 2>/dev/null | sed 's|$|/Contents/Developer|'
    } | awk '!seen[$0]++' | while IFS= read -r developer; do
        if [ -x "$developer/usr/bin/xcodebuild" ]; then printf '%s\n' "$developer"; fi
    done
}

# Each command runs the xcodebuild inside that Xcode, which works on it whatever xcode-select names.
xcode_problem() {
    xcodebuild_path="$1/usr/bin/xcodebuild"
    if ! DEVELOPER_DIR=$1 "$xcodebuild_path" -license check >/dev/null 2>&1; then
        printf 'Accept the Xcode license: sudo "%s" -license accept' "$xcodebuild_path"
    elif ! DEVELOPER_DIR=$1 "$xcodebuild_path" -checkFirstLaunchStatus >/dev/null 2>&1; then
        printf 'Finish setting up Xcode: sudo "%s" -runFirstLaunch' "$xcodebuild_path"
    elif ! DEVELOPER_DIR=$1 xcrun -sdk macosx metal --version >/dev/null 2>&1; then
        printf 'Install Xcode'\''s Metal toolchain: "%s" -downloadComponent MetalToolchain' "$xcodebuild_path"
    fi
}

check_xcode() {
    xcodes=$(find_xcodes)
    if [ -z "$xcodes" ]; then
        problem "Install Xcode from the App Store and open it once."
        return
    fi
    # Build with the first Xcode that is ready. If none is, say what the first one still needs.
    first= ready= first_problem=
    while IFS= read -r developer; do
        xcode_issue=$(xcode_problem "$developer")
        if [ -z "$first" ]; then
            first=$developer
            first_problem=$xcode_issue
        fi
        if [ -z "$xcode_issue" ]; then
            ready=$developer
            break
        fi
    done <<EOF
$xcodes
EOF
    DEVELOPER_DIR=${ready:-$first}
    export DEVELOPER_DIR
    [ -n "$ready" ] || problem "$first_problem"
    command -v git >/dev/null 2>&1 && git --version >/dev/null 2>&1 || problem "Git is unavailable. Check the Xcode installation."
    command -v python3 >/dev/null 2>&1 && python3 -c '' 2>/dev/null || problem "Python 3 is unavailable. Check the Xcode installation."
}

check_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        problem "Install Docker Desktop (https://www.docker.com/products/docker-desktop/) and start it."
    elif ! with_timeout 30 docker info >/dev/null 2>&1; then
        problem "Start Docker Desktop and wait until it reports that it is running."
    elif [ "$(with_timeout 30 docker info --format '{{range .DriverStatus}}{{if eq (index . 0) "driver-type"}}{{index . 1}}{{end}}{{end}}' 2>/dev/null)" != io.containerd.snapshotter.v1 ]; then
        problem "In Docker Desktop, turn on Settings > General > Use containerd for pulling and storing images."
    elif ! with_timeout 30 docker buildx version >/dev/null 2>&1; then
        problem "Install Docker Buildx with Docker Desktop to resolve the builder image tags."
    elif ! docker image inspect --help 2>/dev/null | grep -q -- '--platform' ||
        ! docker image rm --help 2>/dev/null | grep -q -- '--platform'; then
        problem "Update Docker Desktop. The installer needs docker image inspect --platform and docker image rm --platform."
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

# The image a build script runs for VARIABLE: the variable's value, or else the default on the
# scripts' image=${VARIABLE:-reference} lines, which must name one image.
builder_image() {
    eval "value=\${$1:-}"
    if [ -z "$value" ]; then
        value=$(sed -n "s/^image=\\\${$1:-\\(.*\\)}\$/\\1/p" \
            "$src"/scripts/*.sh "$src"/guest/*/build.sh "$src"/gpu/client/guest/build.sh | sort -u)
    fi
    case $value in
        ''|*'
'*) die "The build scripts do not name exactly one image for $1." ;;
    esac
    printf '%s\n' "$value"
}

# Stops after a failed registry request. Docker Hub limits downloads per hour, more tightly without
# signing in, and reports that as "toomanyrequests" in the log.
registry_failure() {
    if tail -n 40 "$log" 2>/dev/null | grep -q -i -E 'toomanyrequests|429 Too Many Requests'; then
        printf '%s\n' "Docker Hub's download limit was reached. Sign in to Docker Desktop for a higher limit," \
            "or wait an hour and run the installer again." >&2
    fi
    die "$@"
}

# Resolve a release tag against the registry even if Docker has an older local copy.
# Use the index digest so both architectures come from the same publication. --raw reads only the
# index, the digest of its exact bytes, and counts as one Docker Hub download. A formatted inspect
# also reads every platform's manifest, which cost 5 downloads for fedora:45 and 9 for debian:trixie.
registry_image() {
    case $1 in
        *@*) digest=${1##*@} ;;
        *)
            index="$work/index.json"
            with_timeout 60 docker buildx imagetools inspect --raw "$1" < /dev/null > "$index" 2>> "$log" ||
                registry_failure "Could not resolve Docker image $1. See $log"
            digest=sha256:$(shasum -a 256 < "$index" | cut -c1-64)
            rm -f "$index" ;;
    esac
    if [ "${#digest}" -ne 71 ] || ! printf '%s\n' "$digest" | grep -Eq '^sha256:[0-9a-f]{64}$'; then
        die "Invalid Docker image digest for $1."
    fi
    printf '%s@%s\n' "$(repository_of "$1")" "$digest"
}

# Cache each lookup for this run and export the same references to all nested builds.
resolve_builder_images() {
    step "Resolving Docker builder images"
    builder_items=
    resolved_images=
    for pair in $builder_pairs; do
        variable=${pair%%:*}
        requested=$(builder_image "$variable") || exit 1
        case $requested in
            *[!a-zA-Z0-9_./:@-]*) die "Invalid image reference for $variable." ;;
        esac
        reference=
        for mapping in $resolved_images; do
            if [ "${mapping%%=*}" = "$requested" ]; then
                reference=${mapping#*=}
                break
            fi
        done
        if [ -z "$reference" ]; then
            reference=$(registry_image "$requested") || exit 1
            if [ "$requested" != "$reference" ]; then
                printf 'Resolved %s to %s\n' "$requested" "$reference" >> "$log"
            fi
            resolved_images="$resolved_images $requested=$reference"
        fi
        export "$variable=$reference"
        printf '%s=%s\n' "$variable" "$reference" >> "$log"
        builder_items="$builder_items $reference|${pair#*:}"
    done
    builder_refs=$(for item in $builder_items; do printf '%s\n' "${item%|*}"; done | sort -u)
}

# True when Docker holds REFERENCE's image for PLATFORM. inspect --platform also succeeds for a
# platform that the image lists but Docker has not downloaded. Its architecture is then empty.
platform_present() {
    [ -n "$(with_timeout 30 docker image inspect --platform "$2" "$1" --format '{{.Architecture}}' 2>/dev/null)" ]
}

# The repository of a reference: fedora@sha256:... and debian:trixie give fedora and debian.
repository_of() {
    name=${1%%@*}
    case ${name##*/} in
        *:*) name=${name%:*} ;;
    esac
    printf '%s\n' "$name"
}

# Include the parent digest so a later run can recover a platform even after its tag moves.
ephemeral_tag() {
    name=$(repository_of "$1")
    name=$(printf '%s' "${name##*/}" | tr -c 'a-z0-9._-' '-')
    kind=$(printf '%s' "$2" | tr / -)
    printf '%s/%s:%s-%s\n' "$ephemeral_repository" "$name" "$kind" "${1##*@sha256:}"
}

# The installer's tags as TAG|ID, one per line.
ephemeral_images() {
    with_timeout 60 docker image ls --no-trunc --filter "reference=$ephemeral_repository/*" \
        --format '{{.Repository}}:{{.Tag}}|{{.ID}}'
}

# True when this or an earlier run pulled all of REFERENCE's image.
whole_image_is_ephemeral() {
    id=$(docker image inspect "$1" --format '{{.Id}}' 2>/dev/null) || return 1
    ephemeral_images | grep -q ":all-[^|]*|$id\$"
}

quietly() {
    "$@" < /dev/null >> "$log" 2>&1
}

# Creates the build volumes and pulls the builder images that Docker lacks, marking each one so
# cleanup removes exactly that. Existing volumes and images stay untouched.
prepare_docker() {
    step "Downloading the build images"
    for volume in $docker_volumes; do
        if ! docker volume inspect "$volume" >/dev/null 2>&1; then
            quietly docker volume create --label "$ephemeral_label" "$volume" ||
                die "Could not create the Docker volume $volume. See $log"
        fi
    done
    for reference in $known_refs; do
        for platform in linux/arm64 linux/amd64; do
            if platform_present "$reference" "$platform"; then
                present_before="$present_before $reference|$platform"
            fi
        done
    done
    for item in $builder_items; do
        reference=${item%|*}
        platform=${item#*|}
        if platform_present "$reference" "$platform"; then
            continue
        fi
        if ! docker image inspect "$reference" >/dev/null 2>&1; then
            # Docker has no image by this name, so all of it belongs to the installer.
            quietly docker pull --platform "$platform" "$reference" || registry_failure "Could not download $reference. See $log"
            quietly docker tag "$reference" "$(ephemeral_tag "$reference" all)" ||
                die "Could not tag $reference. See $log"
        elif whole_image_is_ephemeral "$reference"; then
            quietly docker pull --platform "$platform" "$reference" || registry_failure "Could not download $reference. See $log"
        else
            # Your image lacks this platform. A tag on the multi-platform image would cover your
            # platforms too, so pull this platform's manifest by its digest and tag only that.
            manifest=$(docker image inspect --platform "$platform" "$reference" --format '{{.Id}}' 2>/dev/null) || manifest=
            [ -n "$manifest" ] || die "$reference has no image for $platform."
            by_digest="$(repository_of "$reference")@$manifest"
            quietly docker pull "$by_digest" &&
                quietly docker tag "$by_digest" "$(ephemeral_tag "$reference" "$platform")" &&
                quietly docker image rm "$by_digest" ||
                registry_failure "Could not download $reference for $platform. See $log"
        fi
        platform_present "$reference" "$platform" || die "Docker did not provide $reference for $platform."
        pulled="$pulled $item"
    done
}

# Names builder images that a build step pulled itself, without the installer's tag.
report_untagged_pulls() {
    tagged_ids=$(ephemeral_images | sed 's/.*|//' | tr '\n' ' ') || tagged_ids=
    for reference in $known_refs; do
        # Cleanup removes all of an image the installer pulled whole.
        if whole_image_is_ephemeral "$reference"; then
            continue
        fi
        for platform in linux/arm64 linux/amd64; do
            case " $present_before $pulled " in
                *" $reference|$platform "*) continue ;;
            esac
            if ! platform_present "$reference" "$platform"; then
                continue
            fi
            # Another name of the same image may carry the installer's tag for this platform.
            case " $tagged_ids " in
                *" $(docker image inspect --platform "$platform" "$reference" --format '{{.Id}}' 2>/dev/null) "*) continue ;;
            esac
            say "A build step downloaded $reference for $platform without the installer's tag."
            say "It stays in Docker. Remove it in Docker Desktop if you do not need it."
        done
    done
}

# Removes the volumes with the installer's label and the images with its tags, including those
# left by an interrupted run. TITLE is printed when there is something to remove.
clean_docker() {
    [ "$docker_ready" = yes ] || return 0
    volumes=$(with_timeout 60 docker volume ls -q --filter "label=$ephemeral_label") || volumes=
    images=$(ephemeral_images) || images=
    [ -n "$volumes$images" ] || return 0
    step "$1"
    leftover=
    for entry in $images; do
        tag=${entry%|*}
        id=${entry#*|}
        kind=${tag##*:}
        # Recover the original digest reference even when the registry now serves a
        # different image. Never pass a mutable local release tag to image rm.
        parent=${kind##*-}
        case $kind in
            all-*) parent=${id#sha256:} ;;
        esac
        refs=$builder_refs
        if [ "${#parent}" -eq 64 ]; then
            refs=
            for builder in $builder_refs; do
                repo_name=$(repository_of "$builder")
                case $tag in
                    "$ephemeral_repository/${repo_name##*/}:"*) refs="$refs $repo_name@sha256:$parent" ;;
                esac
            done
        fi
        case $kind in
            all-*)
                # Remove the pulled name as well. Docker then frees the image unless a name you
                # gave it remains.
                for reference in $refs; do
                    [ "$(with_timeout 30 docker image inspect "$reference" --format '{{.Id}}' 2>/dev/null)" = "$id" ] ||
                        continue
                    quietly with_timeout 120 docker image rm "$reference" || leftover="$leftover $reference"
                done ;;
            linux-*)
                # Remove the platform from the multi-platform image that lists this manifest.
                arch=${kind#linux-}
                platform=linux/${arch%%-*}
                for reference in $refs; do
                    [ "$(with_timeout 30 docker image inspect --platform "$platform" "$reference" --format '{{.Id}}' 2>/dev/null)" = "$id" ] ||
                        continue
                    platform_present "$reference" "$platform" || continue
                    quietly with_timeout 120 docker image rm --force --platform "$platform" "$reference" ||
                        leftover="$leftover $reference($platform)"
                done ;;
        esac
        quietly with_timeout 120 docker image rm "$tag" || leftover="$leftover $tag"
    done
    for volume in $volumes; do
        quietly with_timeout 120 docker volume rm "$volume" || leftover="$leftover $volume"
    done
    [ -z "$leftover" ] || say "Some Docker data could not be removed:$leftover. Remove it in Docker Desktop."
}

# Removes the build folders of earlier runs that ended without cleaning up, such as a killed
# run. Each folder holds its installer's process ID. A folder whose installer still runs stays.
remove_old_build_folders() {
    found=no
    for folder in "$work_prefix"*; do
        [ -d "$folder" ] || continue
        pid=$(cat "$folder/installer.pid" 2>/dev/null) || pid=
        case $pid in
            ''|*[!0-9]*) ;;
            *)
                if kill -0 "$pid" 2>/dev/null &&
                    ps -o comm= -p "$pid" 2>/dev/null | grep -q -E '(^|/)(ba|da|z)?sh$'; then
                    continue
                fi ;;
        esac
        if [ "$found" = no ]; then
            step "Removing build folders left by an earlier installer run"
            found=yes
        fi
        chmod -R u+w "$folder" 2>/dev/null || true
        rm -rf -- "$folder" || say "Could not remove $folder."
    done
}

cleanup() {
    status=$?
    trap - EXIT
    stop_guest || status=1
    clean_docker "Removing the Docker images and volumes used by the build"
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
    run_step "Updating the camera's files on the virtual disk" scripts/guest-install-camera.sh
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
    remove_old_build_folders
    work=$(mktemp -d "${work_prefix}XXXXXX")
    printf '%s\n' "$$" > "$work/installer.pid"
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
    resolve_builder_images
    # Builder images on other image= lines, for report_untagged_pulls.
    known_refs=$( { printf '%s\n' "$builder_refs"
        sed -n 's/^image=\${[A-Z_]*:-\([^}]*\)}$/\1/p' \
            "$src"/scripts/*.sh "$src"/guest/*/build.sh "$src"/gpu/client/guest/build.sh; } | sort -u)
    docker_ready=yes
    clean_docker "Removing Docker images and volumes left by an earlier installer run"
    prepare_docker

    run_step "Building the guest kernel" scripts/build-kernel.sh
    run_step "Building the x86-64 graphics runtime for FEX" scripts/build-fex-rootfs.sh
    run_step "Building FEX" scripts/build-fex-eac.sh
    run_step "Building DXMT for macOS" scripts/build-dxmt-host.sh
    run_step "Compiling DXMT's Metal shaders" scripts/build-metal-shaders.sh
    run_step "Building Wine libraries for DXMT" scripts/build-wine-pieces.sh
    run_step "Building DXMT for Windows" scripts/build-dxmt-pe.sh
    run_step "Building the guest shader compiler" guest/airconv-helper/build.sh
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
        run_step "Building and installing VRChat.app" scripts/build-app.sh "$app"
    fi

    report_untagged_pulls
    clean_docker "Removing the Docker images and volumes used by the build"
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
