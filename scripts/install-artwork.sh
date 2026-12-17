#!/bin/sh
# Add the VRChat and Steam artwork to an installed VRChat.app on this Mac: the splash images,
# the Steam logo for the sign-in window and the app icon. The artwork never ships with the app
# (docs/licensing.md §5-6), so the installer runs this on each Mac. It downloads the files from
# VRChat's Press Kit and Valve's About page, checks their SHA-256 hashes, makes the icon and signs
# the app again. A file that cannot be downloaded is left out with a warning; the app then shows
# the plain splash or sign-in window. Running it again replaces what it can download and keeps
# the rest.
#
#   install-artwork.sh [--press-kit DIR] VRChat.app
#
# --press-kit DIR uses local copies of the four Press Kit files (README) and leaves out the
# Steam logo. With any Xcode installed, the icon is the Liquid Glass icon compiled by actool;
# without one, or if actool fails, vfm-icon draws a plain icon with the same design.
#
# SPDX-License-Identifier: MIT
set -eu

usage() {
    printf 'Usage: %s [--press-kit DIR] VRChat.app\n' "$0" >&2
    exit 2
}
press_kit=
case "${1:-}" in
    --press-kit)
        [ "$#" -eq 3 ] || usage
        press_kit=$2
        shift 2 ;;
esac
[ "$#" -eq 1 ] || usage
app=$1
contents="$app/Contents"
resources="$contents/Resources"
plist="$contents/Info.plist"
icon_tool="$contents/MacOS/vfm-icon"
if [ ! -f "$plist" ] || [ ! -x "$icon_tool" ]; then
    printf 'Not a VRChat for Mac app with vfm-icon: %s\n' "$app" >&2
    exit 1
fi
if [ -n "$press_kit" ] && [ ! -d "$press_kit" ]; then
    printf 'Press Kit folder not found: %s\n' "$press_kit" >&2
    exit 1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/vfm-artwork.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
missing=

# Downloads URL to FILE and checks its SHA-256. Leaves no FILE behind on failure. SVG files are
# checked with Unix line endings: Valve's CDN has served the same Steam logo with CRLF and LF.
download() {
    printf 'Downloading %s\n' "$1" >&2
    if ! curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 60 --retry 2 --output "$3.part" "$2"; then
        rm -f -- "$3.part"
        return 1
    fi
    case $3 in
        *.svg) tr -d '\r' < "$3.part" > "$3" && rm -f -- "$3.part" ;;
        *) mv -- "$3.part" "$3" ;;
    esac
    sum=$(shasum -a 256 < "$3")
    if [ "${sum%% *}" != "$4" ]; then
        printf 'Checksum mismatch for %s.\n' "$1" >&2
        rm -f -- "$3"
        return 1
    fi
}

# Press Kit file NAME with Google Drive file ID and SHA-256, from the official kit linked at
# https://hello.vrchat.com/press, or from --press-kit.
press_kit_file() {
    file="$work/$1"
    if [ -n "$press_kit" ]; then
        if [ ! -f "$press_kit/$1" ] || [ ! -r "$press_kit/$1" ]; then
            printf 'Press Kit file not found or unreadable: %s\n' "$press_kit/$1" >&2
            exit 1
        fi
        cp -- "$press_kit/$1" "$file"
    elif ! download "$1 from the VRChat Press Kit" \
        "https://drive.usercontent.google.com/download?id=$2&export=download&confirm=t" "$file" "$3"; then
        missing="$missing
  - $1"
    fi
}

press_kit_file 'VRChat Logo Black.svg' '1cFZ5AFkMBX_vwPk4MXPXNtOU1XDaS9Hm' \
    '126180f3db75a8c53cfff6f29cca9a003d976b67d166f2bfe4b9acac9eb1a198'
press_kit_file 'Landscape_CoverArt_Blue.png' '1fIF59RY6h_G-yzBrs3Cj-1YeAzMOmMbb' \
    'cc4f85c58b1cae2cbf8f128dcb8e59751cdc227d04e20736c51e1f7c4e82e61b'
press_kit_file 'VRC_Campfire_1440.png' '14fEtqFJOg5A9St62lnvLSdJHHfs_cqtQ' \
    '4a6a262fc40ba71531f80d441b77f9ef78e467b91083ed5f0a6f4e99f0eb487a'
press_kit_file 'VRC_Treehouse_5_1440.png' '1DN78zdSY9C6UZzlZHOPeeZAwJTqnReqM' \
    'af579fdc96777afcdc431e0843b0ff21f83c1338696d520d225c88a93729b07e'
if [ -z "$press_kit" ] && ! download 'the Steam logo' \
    'https://cdn.akamai.steamstatic.com/store/about/logo_steam.svg' "$work/steam.svg" \
    9720a2b19519e0d51f44f91d7dd0cd57ccee7347efe38f5815acc6d984f79a8b; then
    missing="$missing
  - the Steam logo"
fi

# Make the icon before touching the app.
icon_dir="$work/icon"
icon_name=
if [ -f "$work/VRChat Logo Black.svg" ]; then
    mkdir "$icon_dir"
    "$icon_tool" prepare "$work/VRChat Logo Black.svg" "$icon_dir/Blue Gradient.icon"
    # Any installed Xcode compiles the Liquid Glass icon (Xcode 26 or later reads .icon files):
    # first the one DEVELOPER_DIR or xcode-select names, then the others in /Applications and
    # wherever Spotlight finds them. The Command Line Tools have no actool.
    {
        [ -z "${DEVELOPER_DIR:-}" ] || printf '%s\n' "$DEVELOPER_DIR"
        xcode-select -p 2>/dev/null || true
        for xcode in /Applications/Xcode*.app; do
            [ -d "$xcode" ] && printf '%s\n' "$xcode/Contents/Developer"
        done
        mdfind "kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'" 2>/dev/null |
            sed 's|$|/Contents/Developer|'
    } | awk '!seen[$0]++' > "$work/xcodes"
    tried_xcode=no
    while IFS= read -r developer; do
        [ -x "$developer/usr/bin/actool" ] || continue
        tried_xcode=yes
        if DEVELOPER_DIR=$developer xcrun actool --compile "$icon_dir" --platform macosx \
            --minimum-deployment-target 15.0 --app-icon 'Blue Gradient' --target-device mac \
            --output-partial-info-plist "$icon_dir/IconInfo.plist" "$icon_dir/Blue Gradient.icon" \
            >/dev/null 2>"$work/actool.log" &&
            [ -s "$icon_dir/Assets.car" ] && [ -s "$icon_dir/Blue Gradient.icns" ]; then
            icon_name=$(plutil -extract CFBundleIconName raw "$icon_dir/IconInfo.plist")
            mv "$icon_dir/Blue Gradient.icns" "$icon_dir/AppIcon.icns"
            break
        fi
        rm -f -- "$icon_dir/Assets.car" "$icon_dir/Blue Gradient.icns" "$icon_dir/IconInfo.plist"
    done < "$work/xcodes"
    if [ "$tried_xcode" = yes ] && [ -z "$icon_name" ]; then
        printf 'Xcode could not compile the Liquid Glass icon. Using the plain icon.\n' >&2
        tail -n 5 "$work/actool.log" >&2 2>/dev/null || true
        if grep -qi license "$work/actool.log" 2>/dev/null; then
            printf 'Accept the Xcode license (sudo xcodebuild -license accept), then run the installer again.\n' >&2
        fi
    fi
    [ -n "$icon_name" ] || "$icon_tool" render "$icon_dir/Blue Gradient.icon" "$icon_dir/AppIcon.icns"
fi

# Replace each piece of an earlier run's artwork that has a new version, then sign the app again.
# --press-kit builds leave out the Steam logo.
for pair in Landscape_CoverArt_Blue.png:cover-art.png VRC_Campfire_1440.png:campfire.png \
    VRC_Treehouse_5_1440.png:treehouse.png; do
    [ -f "$work/${pair%%:*}" ] || continue
    mkdir -p "$resources/SplashArtwork"
    cp -- "$work/${pair%%:*}" "$resources/SplashArtwork/${pair#*:}"
done
if [ -f "$work/steam.svg" ]; then
    # Black on light backgrounds. The sign-in window tints it white in Dark Mode.
    sed 's/fill:#FFFFFF/fill:#000000/' "$work/steam.svg" > "$resources/SteamLogo.svg"
elif [ -n "$press_kit" ]; then
    rm -f -- "$resources/SteamLogo.svg"
fi
if [ -f "$icon_dir/AppIcon.icns" ]; then
    rm -f -- "$resources/Assets.car"
    plutil -remove CFBundleIconFile "$plist" 2>/dev/null || true
    plutil -remove CFBundleIconName "$plist" 2>/dev/null || true
    cp -- "$icon_dir/AppIcon.icns" "$resources/AppIcon.icns"
    plutil -insert CFBundleIconFile -string AppIcon.icns "$plist"
    if [ -n "$icon_name" ]; then
        cp -- "$icon_dir/Assets.car" "$resources/Assets.car"
        plutil -insert CFBundleIconName -string "$icon_name" "$plist"
    fi
fi
# The nested code keeps its signatures. Only the app's own seal covers the new resources.
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
# Finder and the Dock pick up the new icon when the bundle's date changes.
touch "$app"
if [ -n "$missing" ]; then
    printf 'Could not download:%s\nVRChat works without these files. Run the installer again later to add them.\n' "$missing" >&2
fi
