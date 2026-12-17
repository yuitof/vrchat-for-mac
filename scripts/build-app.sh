#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
usage() {
    printf 'Usage: %s [output.app fallback.icns [app-icon.icon]]\n' "$0" >&2
    printf '       %s --press-kit directory output.app\n' "$0" >&2
    printf '       %s --download-press-kit output.app\n' "$0" >&2
    exit 1
}
icon=
composer_icon=
press_kit=
download_press_kit=no
splash_art=${VFM_SPLASH_ART_DIR:-}
case "${1:-}" in
    '')
        [ "$#" -eq 0 ] || usage
        download_press_kit=yes
        app="/Applications/VRChat.app"
        ;;
    --press-kit)
        [ "$#" -eq 3 ] || usage
        press_kit="$2"
        if [ ! -d "$press_kit" ]; then
            printf 'Press Kit directory not found: %s\n' "$press_kit" >&2
            exit 1
        fi
        app="$3"
        ;;
    --download-press-kit)
        [ "$#" -eq 2 ] || usage
        download_press_kit=yes
        app="$2"
        ;;
    *)
        case "$#" in
            2|3)
                app="$1"
                icon="$2"
                composer_icon="${3:-}"
                if [ ! -f "$icon" ]; then
                    printf 'App icon not found: %s\n' "$icon" >&2
                    exit 1
                fi
                if [ "$#" -eq 3 ] && [ ! -d "$composer_icon" ]; then
                    printf 'Icon Composer package not found: %s\n' "$composer_icon" >&2
                    exit 1
                fi
                ;;
            *) usage ;;
        esac
        ;;
esac
case "$app" in
    *.app) ;;
    *) printf '%s\n' 'The output path must end in .app.' >&2; exit 1 ;;
esac
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    export DEVELOPER_DIR
fi
# The app carries the guest kernel and the helper scripts it runs, so it works without the checkout.
kernel="$root/build/guest/Image"
runtime_scripts="guest-disk.sh guest-ssh.sh guest-poweroff.sh guest-launch-vrchat.sh
    guest-mount-share.sh guest-mount-screenshots.sh guest-export-screenshots.py"
if [ ! -f "$kernel" ]; then
    printf 'Guest kernel not found: %s. Run scripts/build-kernel.sh.\n' "$kernel" >&2
    exit 1
fi
build_temp=$(mktemp -d "${TMPDIR:-/tmp}/vfm-app-build.XXXXXX")
publish_temp=
output_app=
cleanup() {
    rm -rf -- "$build_temp"
    if [ -n "$publish_temp" ]; then
        if [ -e "$publish_temp/previous.app" ] && [ ! -e "$output_app" ]; then
            mv "$publish_temp/previous.app" "$output_app" || return
        fi
        rm -rf -- "$publish_temp"
    fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
if [ "$download_press_kit" = yes ]; then
    press_kit="$build_temp/Press Kit"
    sh "$root/scripts/fetch-press-kit.sh" "$press_kit"
    # Pin Valve's About page SVG alongside the other downloaded artwork. Check it with Unix line
    # endings: on 2026-12-17 the CDN served the pinned file with CRLF.
    steam_logo="$build_temp/steam.svg"
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 30 --retry 2 --output "$steam_logo.download" \
        'https://cdn.akamai.steamstatic.com/store/about/logo_steam.svg'
    tr -d '\r' < "$steam_logo.download" > "$steam_logo"
    sum=$(shasum -a 256 < "$steam_logo")
    if [ "${sum%% *}" != 9720a2b19519e0d51f44f91d7dd0cd57ccee7347efe38f5815acc6d984f79a8b ]; then
        printf 'Steam logo checksum mismatch.\n' >&2
        exit 1
    fi
fi
if [ -n "$press_kit" ]; then
    splash_art="$press_kit"
fi
if [ -n "$splash_art" ]; then
    for file in Landscape_CoverArt_Blue.png VRC_Campfire_1440.png VRC_Treehouse_5_1440.png; do
        if [ ! -f "$splash_art/$file" ] || [ ! -r "$splash_art/$file" ]; then
            printf 'Splash image not found or unreadable: %s\n' "$splash_art/$file" >&2
            exit 1
        fi
    done
fi
if [ -n "$composer_icon" ] || [ -n "$press_kit" ]; then
    icon_dir="$build_temp/icon"
    mkdir "$icon_dir"
    if [ -n "$press_kit" ]; then
        composer_icon="$icon_dir/Blue Gradient.icon"
        python3 "$root/scripts/prepare-app-icon.py" "$press_kit/VRChat Logo Black.svg" "$composer_icon"
    fi
    xcrun actool --compile "$icon_dir" --platform macosx --minimum-deployment-target 15.0 \
        --app-icon "$(basename "$composer_icon" .icon)" --target-device mac \
        --output-partial-info-plist "$icon_dir/IconInfo.plist" "$composer_icon" >&2
    if [ ! -s "$icon_dir/Assets.car" ]; then
        printf 'Could not compile Icon Composer package: %s\n' "$composer_icon" >&2
        exit 1
    fi
    icon_name=$(plutil -extract CFBundleIconName raw "$icon_dir/IconInfo.plist")
    if [ -n "$press_kit" ]; then
        icon="$icon_dir/$icon_name.icns"
        if [ ! -s "$icon" ]; then
            printf 'Could not create the fallback icon: %s\n' "$icon" >&2
            exit 1
        fi
    fi
fi
dxmt="$root/build/dxmt-host/src/nativemetal/winemetal_noairconv.dylib"
[ -f "$dxmt" ] || "$root/scripts/build-dxmt-host.sh" >&2
"$root/scripts/build-vmm.sh" >&2

output_dir=$(dirname -- "$app")
mkdir -p -- "$output_dir"
output_dir=$(CDPATH= cd -- "$output_dir" && pwd)
output_app="$output_dir/$(basename -- "$app")"
if [ -e "$output_app" ] && [ ! -d "$output_app/Contents" ]; then
    printf 'App output path is occupied: %s\n' "$output_app" >&2
    exit 1
fi
publish_temp=$(mktemp -d "$output_dir/.vfm-app.XXXXXX")
app="$publish_temp/new/$(basename -- "$output_app")"
macos="$app/Contents/MacOS"
frameworks="$app/Contents/Frameworks"
mkdir -p "$macos" "$frameworks"

# Keep the standalone runtime in build/bin. Relocate and sign the bundle's copies.
bin="$root/build/bin"
cp "$bin/vfm-vmm" "$bin/VRChat" "$macos/"
cp "$bin/libkrun.2.dylib" "$bin/libvfm_gpu_provider.dylib" "$bin/winemetal_noairconv.dylib" "$frameworks/"
install_name_tool -rpath @executable_path @executable_path/../Frameworks "$macos/vfm-vmm"
install_name_tool -id @rpath/libvfm_gpu_provider.dylib "$frameworks/libvfm_gpu_provider.dylib"

# Follow linked dylibs such as libslirp and GLib into Frameworks.
bundle_dependencies() (
    binary=$1
    dependencies=$(otool -L "$binary")
    printf '%s\n' "$dependencies" |
        sed -nE 's/^[[:space:]]+(.*) \(compatibility version .*$/\1/p' |
        while IFS= read -r dependency; do
            case "$dependency" in
                /usr/lib/*|/System/Library/*) continue ;;
                @rpath/*)
                    [ -f "$frameworks/${dependency#@rpath/}" ] && continue
                    printf 'Missing bundled dependency %s for %s\n' "$dependency" "$binary" >&2
                    exit 1 ;;
                /*.dylib) ;;
                *)
                    printf 'Unsupported dependency %s for %s\n' "$dependency" "$binary" >&2
                    exit 1 ;;
            esac
            name=$(basename -- "$dependency")
            bundled="$frameworks/$name"
            if [ ! -f "$bundled" ]; then
                cp -L "$dependency" "$bundled"
                chmod u+w "$bundled"
                install_name_tool -id "@rpath/$name" "$bundled"
                bundle_dependencies "$bundled"
            fi
            install_name_tool -change "$dependency" "@rpath/$name" "$binary"
        done
)
for binary in "$macos/vfm-vmm" "$macos/VRChat" "$frameworks"/*.dylib; do
    bundle_dependencies "$binary"
done
swiftc -O -target arm64-apple-macos15.0 -parse-as-library \
    -import-objc-header "$root/app/Notifications.h" \
    "$root/app/VRChatForMac.swift" "$root/app/CameraPermission.swift" \
    "$root/app/SteamDesktopConnection.swift" "$root/app/SteamDesktopZRLE.swift" "$root/app/SteamDesktopWindow.swift" \
    "$root/app/SteamSignInWindow.swift" "$root/app/SteamAgreementWindow.swift" \
    -o "$macos/VRChatForMac"
plist="$app/Contents/Info.plist"
cp "$root/app/Info.plist" "$plist"
resources="$app/Contents/Resources"
mkdir -p "$resources/Runtime/build/guest" "$resources/Runtime/scripts"
cp "$kernel" "$resources/Runtime/build/guest/Image"
for script in $runtime_scripts; do
    cp "$root/scripts/$script" "$resources/Runtime/scripts/$script"
done
if [ "$download_press_kit" = yes ]; then
    sed 's/fill:#FFFFFF/fill:#000000/' "$steam_logo" > "$resources/SteamLogo.svg"
fi
if [ -n "$icon" ]; then
    cp "$icon" "$resources/AppIcon.icns"
    plutil -insert CFBundleIconFile -string AppIcon.icns "$plist"
fi
if [ -n "$composer_icon" ]; then
    cp "$icon_dir/Assets.car" "$resources/Assets.car"
    plutil -insert CFBundleIconName -string "$icon_name" "$plist"
fi
splash_dir="$resources/SplashArtwork"
if [ -n "$splash_art" ]; then
    mkdir -p "$splash_dir"
    cp "$splash_art/Landscape_CoverArt_Blue.png" "$splash_dir/cover-art.png"
    cp "$splash_art/VRC_Campfire_1440.png" "$splash_dir/campfire.png"
    cp "$splash_art/VRC_Treehouse_5_1440.png" "$splash_dir/treehouse.png"
fi
# Install Info.plist before signing so codesign identifies the main executable.
# Sign before anything runs from the bundle. macOS held direct execution of the bundled scripts
# in an unsigned .app, and kept holding it for that bundle after signing.
for library in "$frameworks"/*.dylib; do
    codesign --force --sign - "$library"
done
codesign --force --sign - "$macos/VRChat"
codesign --force --sign - --entitlements "$root/vmm/vfm-vmm.entitlements" "$macos/vfm-vmm"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if [ -e "$output_app" ]; then
    mv "$output_app" "$publish_temp/previous.app"
fi
mv "$app" "$output_app"
printf '%s\n' "$output_app"
