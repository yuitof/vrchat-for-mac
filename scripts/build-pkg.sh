#!/bin/sh
# Build the installer package that the website links to (ADR-0047) from a release's files:
#
#   scripts/build-pkg.sh VRChat.app.zip system.img.tar.xz VRChat-for-Mac.pkg
#
# The package has no payload of its own. It carries both files with install.sh, and its
# postinstall script (installer/postinstall) installs from them. The version is the app's. The
# package is not signed, so macOS asks the user to allow it in System Settings.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
[ "$#" -eq 3 ] || { printf 'Usage: %s VRChat.app.zip system.img.tar.xz OUTPUT.pkg\n' "$0" >&2; exit 2; }
app_zip=$1
system=$2
output=$3
case $output in
    *.pkg) ;;
    *) printf 'The output must end in .pkg: %s\n' "$output" >&2; exit 2 ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/vfm-pkg.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

version=$(unzip -p "$app_zip" VRChat.app/Contents/Info.plist | plutil -extract CFBundleShortVersionString raw -o - -)
case $version in
    ''|*[!0-9.]*) printf 'Unexpected app version: %s\n' "$version" >&2; exit 1 ;;
esac

# install.sh finds the files by their release names and checks them against SHA256SUMS.
files="$work/files"
mkdir -p "$files" "$work/resources"
cp -- "$app_zip" "$files/VRChat.app.zip"
cp -- "$system" "$files/system.img.tar.xz"
(cd "$files" && shasum -a 256 VRChat.app.zip system.img.tar.xz > SHA256SUMS)
cp -- "$root/install.sh" "$root/installer/postinstall" "$files/"
chmod 755 "$files/postinstall"
pkgbuild --nopayload --scripts "$files" --identifier org.vfm.installer --version "$version" \
    "$work/VRChat-for-Mac-files.pkg"

cp -- "$root/installer/welcome.html" "$root/installer/conclusion.html" "$work/resources/"
sed "s/@VERSION@/$version/g" "$root/installer/distribution.xml" > "$work/distribution.xml"
productbuild --distribution "$work/distribution.xml" --resources "$work/resources" \
    --package-path "$work" "$output"
ls -l "$output"
