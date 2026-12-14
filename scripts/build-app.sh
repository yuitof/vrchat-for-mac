#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
app="$root/build/VRChat for Mac.app"
mkdir -p "$app/Contents/MacOS"
cp "$root/app/Info.plist" "$app/Contents/Info.plist"
swiftc -O -target arm64-apple-macos15.0 -parse-as-library \
    -import-objc-header "$root/app/Notifications.h" \
    "$root/app/VRChatForMac.swift" -o "$app/Contents/MacOS/VRChatForMac"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
