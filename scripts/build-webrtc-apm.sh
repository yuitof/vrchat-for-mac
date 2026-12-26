#!/bin/sh
# Build WebRTC audio processing (pinned, static) and the vfm-audio echo-canceller shim into
# one static library that vfm-audio links (ADR-0046).
#
#   scripts/build-webrtc-apm.sh   -> build/webrtc-apm/libvfm_aec3.a
#
# Abseil comes from the upstream's Meson wrap, which pins its archive by SHA-256.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/fetch-deps.sh" webrtc-apm >/dev/null
src="$root/external/webrtc-apm"
out="$root/build/webrtc-apm"
# Not above the macOS of the runner in release.yml, where Meson runs what it builds. The app itself needs a
# later one (app/Info.plist). The build directory is per target.
export MACOSX_DEPLOYMENT_TARGET=15.0
meson="$out/meson-$MACOSX_DEPLOYMENT_TARGET"
if [ ! -f "$meson/build.ninja" ]; then
  meson setup "$meson" "$src" --buildtype=release -Ddefault_library=static \
    --wrap-mode=forcefallback --prefix="$out/prefix"
fi
meson compile -C "$meson" >/dev/null
meson install -C "$meson" --quiet >/dev/null
# Flags from the installed webrtc-audio-processing-2.pc; Abseil installs beside it.
c++ -std=c++17 -O2 -fno-exceptions -DWEBRTC_LIBRARY_IMPL -DWEBRTC_POSIX -DWEBRTC_MAC \
  -I"$out/prefix/include/webrtc-audio-processing-2" -I"$out/prefix/include" \
  -c "$root/audio/src/aec3.cc" -o "$out/aec3.o"
# One archive with the shim, WebRTC and the Abseil pieces it uses.
find "$meson" -name '*.a' -print > "$out/archives"
rm -f "$out/libvfm_aec3.a.tmp"
# shellcheck disable=SC2046
libtool -static -no_warning_for_no_symbols -o "$out/libvfm_aec3.a.tmp" "$out/aec3.o" \
  $(cat "$out/archives")
mv -f "$out/libvfm_aec3.a.tmp" "$out/libvfm_aec3.a"
echo "webrtc-apm: $out/libvfm_aec3.a"
