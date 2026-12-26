#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
usage() {
    printf 'Usage: %s [--press-kit DIR | --no-artwork] [output.app]\n' "$0" >&2
    exit 1
}
# The app ships without VRChat and Steam artwork. By default the build adds it like the installer
# does (scripts/install-artwork.sh): downloaded, or from local Press Kit copies with --press-kit.
artwork=download
press_kit=
case "${1:-}" in
    --press-kit)
        [ "$#" -ge 2 ] || usage
        artwork=press-kit
        press_kit=$2
        shift 2 ;;
    --no-artwork)
        artwork=none
        shift ;;
esac
case "$#" in
    0) app="/Applications/VRChat.app" ;;
    1) app=$1 ;;
    *) usage ;;
esac
if [ -n "$press_kit" ] && [ ! -d "$press_kit" ]; then
    printf 'Press Kit directory not found: %s\n' "$press_kit" >&2
    exit 1
fi
if developer=$("$root/scripts/find-xcode.sh" --first); then
    DEVELOPER_DIR=$developer
    export DEVELOPER_DIR
fi
# The app carries the guest kernel and the helper scripts it runs, so it works without the checkout.
# install-artwork.sh and find-xcode.sh are for the installer, which runs them from the app.
# install.sh itself is for the Homebrew cask, which runs it with --in-place after installing the app.
kernel="$root/build/guest/Image"
runtime_scripts="guest-disk.sh guest-ssh.sh guest-poweroff.sh guest-launch-vrchat.sh guest-quit-vrchat.sh
    guest-steam-sign-out.sh guest-mount-screenshots.sh guest-export-screenshots.py guest-set-capacity.sh guest-free-space.sh install-artwork.sh
    find-xcode.sh"
if [ ! -f "$kernel" ]; then
    printf 'Guest kernel not found: %s. Run scripts/build-kernel.sh.\n' "$kernel" >&2
    exit 1
fi
publish_temp=
output_app=
cleanup() {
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
swiftc -O -target arm64-apple-macos26.0 -parse-as-library \
    -import-objc-header "$root/app/Notifications.h" \
    "$root/app/VRChatForMac.swift" "$root/app/Updater.swift" "$root/app/HostResources.swift" \
    "$root/app/Installer.swift" "$root/app/GuestDisks.swift" \
    "$root/app/SettingsForm.swift" "$root/app/SettingsLink.swift" "$root/app/SettingsServer.swift" \
    "$root/app/CameraPermission.swift" "$root/app/AudioSettings.swift" "$root/app/AudioLevels.swift" \
    "$root/app/SoundControls.swift" "$root/app/MissionControlObserver.swift" \
    "$root/app/SteamDesktopConnection.swift" "$root/app/SteamDesktopZRLE.swift" "$root/app/SteamDesktopWindow.swift" \
    "$root/app/SteamSignInWindow.swift" "$root/app/SteamAgreementWindow.swift" \
    "$root/app/WidgetData.swift" "$root/app/WidgetExport.swift" \
    -o "$macos/VRChatForMac"
swiftc -O -target arm64-apple-macos26.0 "$root/app/IconTool.swift" -o "$macos/vfm-icon"
# The game window's Settings sidebar (ADR-0048), which the executor loads.
swiftc -O -target arm64-apple-macos26.0 -parse-as-library -emit-library -module-name VfmSidebar \
    -import-objc-header "$root/app/GameSidebar.h" \
    "$root/app/GameSidebar.swift" "$root/app/SettingsForm.swift" "$root/app/SettingsLink.swift" \
    "$root/app/AudioSettings.swift" "$root/app/AudioLevels.swift" "$root/app/SoundControls.swift" \
    "$root/app/SoundField.swift" "$root/app/Counter.swift" "$root/app/GlassDrops.swift" "$root/app/GlassLens.swift" "$root/app/HostResources.swift" \
    -Xlinker -install_name -Xlinker @rpath/libvfm_sidebar.dylib \
    -o "$frameworks/libvfm_sidebar.dylib"
# The desktop and Notification Center widgets (ADR-0060), which macOS runs in their own sandbox.
widgets="$app/Contents/PlugIns/VRChatWidgets.appex"
mkdir -p "$widgets/Contents/MacOS"
intents="$publish_temp/intents"
mkdir "$intents"
printf '%s\n' "$root/app/WidgetData.swift" "$root/app/widgets/Widgets.swift" > "$intents/sources"
printf '%s\n' "$intents/values" > "$intents/value-files"
printf '["AppIntent", "AppEnum"]\n' > "$intents/protocols.json"
swiftc -O -wmo -target arm64-apple-macos26.0 -parse-as-library -application-extension -module-name VRChatWidgets \
    -emit-const-values-path "$intents/values" \
    -Xfrontend -const-gather-protocols-file -Xfrontend "$intents/protocols.json" \
    "$root/app/WidgetData.swift" "$root/app/widgets/Widgets.swift" \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -o "$widgets/Contents/MacOS/VRChatWidgets"
cp "$root/app/widgets/Info.plist" "$widgets/Contents/Info.plist"
mkdir -p "$widgets/Contents/Resources"
cp -R "$root/app/widgets/Artworks" "$widgets/Contents/Resources/"
# macOS reads the widget's setting from this file, which Xcode makes for its projects.
sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun appintentsmetadataprocessor --force --output "$widgets/Contents/Resources" --module-name VRChatWidgets \
    --toolchain-dir "$(dirname -- "$(dirname -- "$(dirname -- "$(xcrun --find swiftc)")")")" --sdk-root "$sdk" \
    --xcode-version "$(xcodebuild -version | sed -n 's/^Build version //p')" \
    --platform-family macOS --deployment-target 26.0 --target-triple arm64-apple-macos26.0 \
    --source-file-list "$intents/sources" --swift-const-vals-list "$intents/value-files" >&2
plist="$app/Contents/Info.plist"
cp "$root/app/Info.plist" "$plist"
# Release builds carry the release's version (VFM_VERSION, e.g. 0.2.0).
if [ -n "${VFM_VERSION:-}" ]; then
    plutil -replace CFBundleShortVersionString -string "$VFM_VERSION" "$plist"
    plutil -replace CFBundleShortVersionString -string "$VFM_VERSION" "$widgets/Contents/Info.plist"
fi
# Settings shows which build this is: a release's version and commit, or for a build from a
# checkout the last release, the commits since then and the commit.
build_version=${VFM_VERSION:-}
if [ -e "$root/.git" ] && commit=$(git -C "$root" rev-parse --short HEAD 2>/dev/null); then
    if [ -n "$build_version" ]; then
        build_version="$build_version ($commit)"
    elif description=$(git -C "$root" describe --tags --match 'v*' --dirty 2>/dev/null); then
        build_version=${description#v}
    else
        build_version="$(plutil -extract CFBundleShortVersionString raw -o - "$plist") ($commit)"
    fi
fi
if [ -n "$build_version" ]; then
    plutil -insert VFMBuildVersion -string "$build_version" "$plist"
fi
# The release whose Linux system Settings gives new guest disks (ADR-0049): this one, or the last
# one before a checkout's commit. Without it, for example in a shallow clone, it is the latest.
if [ -n "${VFM_VERSION:-}" ]; then
    system_release=v$VFM_VERSION
else
    system_release=$(git -C "$root" describe --tags --match 'v*' --abbrev=0 2>/dev/null) || system_release=
fi
if [ -n "$system_release" ]; then
    plutil -insert VFMSystemRelease -string "$system_release" "$plist"
fi
# Release builds also name the repository whose releases update them at launch
# (VFM_UPDATE_REPOSITORY, owner/name; ADR-0033). Builds without it never update themselves.
if [ -n "${VFM_UPDATE_REPOSITORY:-}" ]; then
    plutil -insert VFMUpdateRepository -string "$VFM_UPDATE_REPOSITORY" "$plist"
fi
resources="$app/Contents/Resources"
mkdir -p "$resources/Runtime/build/guest" "$resources/Runtime/scripts"
cp "$kernel" "$resources/Runtime/build/guest/Image"
for script in $runtime_scripts; do
    cp "$root/scripts/$script" "$resources/Runtime/scripts/$script"
done
cp "$root/install.sh" "$resources/Runtime/install.sh"
# The lens of the sidebar's controls. Without Metal's compiler they work, but bend nothing.
# The compiler records the path of its source, so it gets a copy in a neutral folder.
if metal_developer=$("$root/scripts/find-xcode.sh" --metal); then
    lens=$(mktemp -d /tmp/vfm-metal.XXXXXX)
    cp "$root/app/GlassLens.metal" "$lens/"
    (cd "$lens" && export DEVELOPER_DIR="$metal_developer" &&
        xcrun -sdk macosx metal -mmacosx-version-min=26.0 -c GlassLens.metal -o GlassLens.air &&
        xcrun -sdk macosx metallib GlassLens.air -o GlassLens.metallib)
    cp "$lens/GlassLens.metallib" "$resources/"
    rm -rf -- "$lens"
else
    printf 'No Metal compiler found: the sidebar is built without its lens.\n' >&2
fi
# Install Info.plist before signing so codesign identifies the main executable.
# Sign before anything runs from the bundle. macOS held direct execution of the bundled scripts
# in an unsigned .app, and kept holding it for that bundle after signing.
for library in "$frameworks"/*.dylib; do
    codesign --force --sign - "$library"
done
codesign --force --sign - "$macos/VRChat" "$macos/vfm-icon"
codesign --force --sign - --entitlements "$root/vmm/vfm-vmm.entitlements" "$macos/vfm-vmm"
codesign --force --sign - --entitlements "$root/app/widgets/Widgets.entitlements" "$widgets"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
case $artwork in
    download) sh "$resources/Runtime/scripts/install-artwork.sh" "$app" ;;
    press-kit) sh "$resources/Runtime/scripts/install-artwork.sh" --press-kit "$press_kit" "$app" ;;
esac
if [ -e "$output_app" ]; then
    mv "$output_app" "$publish_temp/previous.app"
fi
mv "$app" "$output_app"
printf '%s\n' "$output_app"
