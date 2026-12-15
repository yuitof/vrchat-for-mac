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
if [ "$download_press_kit" = yes ] || [ -n "$composer_icon" ] || [ -n "$press_kit" ]; then
    if [ -z "${DEVELOPER_DIR:-}" ] && ! xcrun --find actool >/dev/null 2>&1 &&
       [ -d /Applications/Xcode.app/Contents/Developer ]; then
        DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
        export DEVELOPER_DIR
    fi
    build_temp=$(mktemp -d "${TMPDIR:-/tmp}/vfm-app-build.XXXXXX")
    trap 'rm -rf -- "$build_temp"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
fi
if [ "$download_press_kit" = yes ]; then
    press_kit="$build_temp/Press Kit"
    sh "$root/scripts/fetch-press-kit.sh" "$press_kit"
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
mkdir -p "$app/Contents/MacOS"
swiftc -O -target arm64-apple-macos15.0 -parse-as-library \
    -import-objc-header "$root/app/Notifications.h" \
    "$root/app/VRChatForMac.swift" "$root/app/CameraPermission.swift" \
    "$root/app/SteamDesktopConnection.swift" "$root/app/SteamDesktopZRLE.swift" "$root/app/SteamDesktopWindow.swift" \
    "$root/app/SteamSignInWindow.swift" \
    -o "$app/Contents/MacOS/VRChatForMac"
plist="$app/Contents/Info.plist"
cp "$root/app/Info.plist" "$plist"
resources="$app/Contents/Resources"
if [ -n "$icon" ]; then
    mkdir -p "$resources"
    cp "$icon" "$resources/AppIcon.icns"
    plutil -insert CFBundleIconFile -string AppIcon.icns "$plist"
    plutil -insert VFMDefaultWorkspace -string "$root" "$plist"
fi
if [ -n "$composer_icon" ]; then
    cp "$icon_dir/Assets.car" "$resources/Assets.car"
    plutil -insert CFBundleIconName -string "$icon_name" "$plist"
elif [ -f "$resources/Assets.car" ]; then
    rm -f "$resources/Assets.car"
fi
splash_dir="$resources/SplashArtwork"
if [ -n "$splash_art" ]; then
    mkdir -p "$splash_dir"
    cp "$splash_art/Landscape_CoverArt_Blue.png" "$splash_dir/cover-art.png"
    cp "$splash_art/VRC_Campfire_1440.png" "$splash_dir/campfire.png"
    cp "$splash_art/VRC_Treehouse_5_1440.png" "$splash_dir/treehouse.png"
elif [ -d "$splash_dir" ]; then
    rm -f "$splash_dir/cover-art.png" "$splash_dir/campfire.png" "$splash_dir/treehouse.png"
fi
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
