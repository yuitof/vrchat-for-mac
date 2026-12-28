#!/bin/sh
# SPDX-License-Identifier: MIT
# Captures the app's own windows shown in the website's guide into site/guide/. It compiles copies of the
# app's sources with a driver each, which opens the windows with sample data:
#   Driver.swift          first-run Settings and Steam sign-in
#   GameDriver.swift      the controls in the game window, over a plain gradient instead of the game
#   PicturesDriver.swift  VRChat Pictures and the widgets
# Windows appear on screen for about a minute. The terminal needs Screen Recording permission
# (System Settings → Privacy & Security). Needs Xcode 26 and cwebp (brew install webp).
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
here="$root/tools/guide-screenshots"
output="$root/site/guide"
command -v cwebp >/dev/null || { printf 'cwebp not found. Run: brew install webp\n' >&2; exit 1; }
if developer=$("$root/scripts/find-xcode.sh" --first); then
    DEVELOPER_DIR=$developer
    export DEVELOPER_DIR
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/vfm-guide.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/src" "$work/game" "$work/pictures" "$work/png"
# Settings shows the version: the latest release's, as readers have it.
version=$(git -C "$root" describe --tags --abbrev=0 --match 'v*' 2>/dev/null) || version=

# make_app NAME SOURCE-FOLDER SWIFTC-OPTIONS…: builds $work/NAME.app with its own bundle identifier.
make_app() {
    app="$work/$1.app"
    sources=$2
    program=$1
    shift 2
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$root/app/Info.plist" "$app/Contents/Info.plist"
    plutil -replace CFBundleIdentifier -string "org.vfm.guide-screenshots.$program" "$app/Contents/Info.plist"
    plutil -replace CFBundleExecutable -string "$program" "$app/Contents/Info.plist"
    [ -z "$version" ] || plutil -replace CFBundleShortVersionString -string "${version#v}" "$app/Contents/Info.plist"
    swiftc -O -target arm64-apple-macos26.0 -parse-as-library "$@" \
        "$sources"/*.swift "$here/Capture.swift" -o "$app/Contents/MacOS/$program"
}

# run_app NAME: with a home folder of its own, so that nothing of the user's is shown.
run_app() {
    codesign --force --sign - "$work/$1.app" 2>/dev/null
    HOME="$work/home" CFFIXED_USER_HOME="$work/home" GUIDE_OUTPUT="$work/png" \
        VFM_AUDIO_LEVELS="$work/levels" "$work/$1.app/Contents/MacOS/$1"
}

# The launcher's sources, as scripts/build-app.sh compiles them. IconTool.swift is a separate tool,
# and GameSidebar.swift belongs to the game window.
for source in "$root"/app/*.swift; do
    case "$(basename -- "$source")" in
        IconTool.swift|GameSidebar.swift) ;;
        *) cp "$source" "$work/src/" ;;
    esac
done
# The driver brings its own entry point and sets the state the launcher reaches by itself.
sed -i '' -e 's/^@main$//' -e 's/@Published private(set) var /@Published var /' "$work/src/VRChatForMac.swift"
cp "$here/Driver.swift" "$work/src/"
make_app Launcher "$work/src" -import-objc-header "$root/app/Notifications.h"

# The game window's controls. The driver is in the same file, for its private state.
for source in SettingsForm SettingsLink SettingsServer AudioSettings AudioLevels SoundControls SoundField \
        Counter GlassDrops GlassLens HostResources; do
    cp "$root/app/$source.swift" "$work/game/"
done
# GameSidebar.swift is inside #if … #endif.
{ sed '$d' "$root/app/GameSidebar.swift"; cat "$here/GameDriver.swift"; echo '#endif'; } > "$work/game/GameSidebar.swift"
make_app Game "$work/game" -import-objc-header "$root/app/GameSidebar.h"
(cd "$work" && cp "$root/app/GlassLens.metal" . &&
    xcrun -sdk macosx metal -mmacosx-version-min=26.0 -c GlassLens.metal -o GlassLens.air &&
    xcrun -sdk macosx metallib GlassLens.air -o Game.app/Contents/Resources/GlassLens.metallib)
truncate -s 192 "$work/levels"

# VRChat Pictures and the widgets, with the artworks of the repository.
for source in viewer/Viewer widgets/Widgets WidgetData Screenshots; do
    cp "$root/app/$source.swift" "$work/pictures/"
done
sed -i '' -e 's/^@main$//' -e 's/private let model = ViewerModel()/let model = ViewerModel()/' "$work/pictures/Viewer.swift"
# The widgets are drawn in a window here, which has no widget family and shows no container background.
sed -i '' -e 's/^@main$//' -e 's/private static var sample:/static var sample:/' \
    -e 's/@Environment(\\.widgetFamily) private var family/private let family = WidgetFamily.systemMedium/' "$work/pictures/Widgets.swift"
sed -i '' -e 's/let home = getpwuid.*/let home = NSHomeDirectory()/' "$work/pictures/WidgetData.swift"
cp "$here/PicturesDriver.swift" "$work/pictures/"
make_app Pictures "$work/pictures"
cp -R "$root/app/widgets/Artworks" "$work/Pictures.app/Contents/Resources/"

for source in src/VRChatForMac pictures/Viewer pictures/Widgets; do
    ! grep -q '^@main' "$work/$source.swift" || { printf 'Could not remove @main from %s.\n' "$source" >&2; exit 1; }
done

# Settings shows the guest disk of a new installation, not this Mac's own.
instance="$work/home/Library/Application Support/VRChat for Mac/Instances/default"
mkdir -p "$instance"
truncate -s 64G "$instance/system.img"
run_app Launcher
run_app Game
run_app Pictures

mkdir -p "$output"
# The other pictures show macOS and Installer windows and are made by hand (ADR-0037, ADR-0047).
count=0
for png in "$work/png"/*.png; do
    [ -f "$png" ] || continue
    name=$(basename -- "$png" .png)
    case $name in
        # Photos and gradients.
        game-*|pictures|widget-pictures) cwebp -quiet -q 88 -alpha_q 100 -m 6 "$png" -o "$output/$name.webp" ;;
        # Lossless keeps text and the QR code's modules sharp.
        *) cwebp -quiet -lossless -z 9 "$png" -o "$output/$name.webp" ;;
    esac
    count=$((count + 1))
done
[ "$count" -eq 9 ] || { printf 'Expected 9 screenshots, got %s.\n' "$count" >&2; exit 1; }
printf 'Wrote %s screenshots to %s\n' "$count" "$output"
