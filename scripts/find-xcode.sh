#!/bin/sh
# Print the developer directories of the copies of Xcode on this Mac, best first: the one
# DEVELOPER_DIR names, the one xcode-select names, /Applications/Xcode.app, the other
# /Applications/Xcode*.app (such as Xcode-beta.app), then any other Xcode Spotlight finds.
# The Command Line Tools are not Xcode and are left out.
#
#   find-xcode.sh            every Xcode, one per line
#   find-xcode.sh --first    the first one
#   find-xcode.sh --metal    the first one whose Metal compiler works
#
# Exits 1 when it finds none. install-from-source.sh has its own copy of the search, because it
# runs before the checkout exists. The app carries this script for install-artwork.sh.
#
# SPDX-License-Identifier: MIT
set -eu
case "${1:-}" in
    '') mode=all ;;
    --first | --metal) mode=$1 ;;
    *) echo "usage: $0 [--first | --metal]" >&2; exit 2 ;;
esac
{
    [ -z "${DEVELOPER_DIR:-}" ] || printf '%s\n' "${DEVELOPER_DIR%/}"
    env -u DEVELOPER_DIR xcode-select -p 2>/dev/null || true
    printf '%s\n' /Applications/Xcode.app/Contents/Developer
    for xcode in /Applications/Xcode*.app; do
        printf '%s\n' "$xcode/Contents/Developer"
    done
    mdfind "kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'" 2>/dev/null | sed 's|$|/Contents/Developer|'
} | awk '!seen[$0]++' | while IFS= read -r developer; do
    [ -x "$developer/usr/bin/xcodebuild" ] || continue
    if [ "$mode" = --metal ] &&
        ! DEVELOPER_DIR=$developer xcrun -sdk macosx metal --version >/dev/null 2>&1; then
        continue
    fi
    printf '%s\n' "$developer"
    [ "$mode" = all ] || break
done | grep .
