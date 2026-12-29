#!/bin/sh
# SPDX-License-Identifier: MIT
# Captures the launcher windows shown in the website's install guide into site/guide/.
# Compiles copies of app/*.swift with Driver.swift, which opens each window with sample data.
# Windows appear behind the others for a few seconds. The terminal needs Screen Recording
# permission (System Settings → Privacy & Security). Needs cwebp (brew install webp).
#
#   tools/guide-screenshots/capture.sh [VERSION]   VERSION is the one Settings shows, for pictures
#                                                  before a release. The latest release's without it.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
output="$root/site/guide"
command -v cwebp >/dev/null || { printf 'cwebp not found. Run: brew install webp\n' >&2; exit 1; }
if developer=$("$root/scripts/find-xcode.sh" --first); then
    DEVELOPER_DIR=$developer
    export DEVELOPER_DIR
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/vfm-guide.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
app="$work/Guide Screenshots.app"
mkdir -p "$work/src" "$app/Contents/MacOS" "$work/png"

# The launcher's sources, as scripts/build-app.sh compiles them. IconTool.swift is a separate tool.
for source in "$root"/app/*.swift; do
    case "$(basename -- "$source")" in
        IconTool.swift) ;;
        *) cp "$source" "$work/src/" ;;
    esac
done
# The driver brings its own entry point and sets the state the launcher reaches by itself.
sed -i '' -e 's/^@main$//' -e 's/@Published private(set) var /@Published var /' "$work/src/VRChatForMac.swift"
grep -q '^@main' "$work/src/VRChatForMac.swift" && { printf 'Could not remove @main.\n' >&2; exit 1; }

cp "$root/app/Info.plist" "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string org.vfm.guide-screenshots "$app/Contents/Info.plist"
plutil -replace CFBundleExecutable -string GuideScreenshots "$app/Contents/Info.plist"
# Settings shows the version: the latest release's, as readers have it.
version=${1:-$(git -C "$root" describe --tags --abbrev=0 --match 'v*' 2>/dev/null)} && [ -n "$version" ] &&
    plutil -replace CFBundleShortVersionString -string "${version#v}" "$app/Contents/Info.plist"
swiftc -O -target arm64-apple-macos26.0 -parse-as-library \
    -import-objc-header "$root/app/Notifications.h" \
    "$work/src"/*.swift "$root/tools/guide-screenshots/Driver.swift" \
    -o "$app/Contents/MacOS/GuideScreenshots"
codesign --force --sign - "$app" 2>/dev/null

# Settings shows the guest disk of a new installation, not this Mac's own.
instance="$work/home/Library/Application Support/VRChat for Mac/Instances/default"
mkdir -p "$instance"
truncate -s 61036M "$instance/system.img"
HOME="$work/home" CFFIXED_USER_HOME="$work/home" GUIDE_OUTPUT="$work/png" "$app/Contents/MacOS/GuideScreenshots"

mkdir -p "$output"
# The other pictures show macOS and Installer windows and are made by hand (ADR-0037, ADR-0047).
count=0
for png in "$work/png"/*.png; do
    [ -f "$png" ] || continue
    name=$(basename -- "$png" .png)
    # Lossless keeps text and the QR code's modules sharp.
    cwebp -quiet -lossless -z 9 "$png" -o "$output/$name.webp"
    count=$((count + 1))
done
[ "$count" -eq 2 ] || { printf 'Expected 2 screenshots, got %s.\n' "$count" >&2; exit 1; }
printf 'Wrote %s screenshots to %s\n' "$count" "$output"
