#!/bin/sh
# Compile DXMT's Metal shaders on a Mac into the C headers that the Linux builds embed.
# Only Apple's Metal compiler can make them, and it does not run on Linux. The commands
# are the ones DXMT's meson generators run (external/dxmt/meson.build and the shader
# lists in src/dxmt/meson.build and src/airconv/meson.build).
#
#   scripts/build-metal-shaders.sh   -> build/metal-shaders/dxmt_command.h
#                                         (d3d11.dll, via -Dmetal_shader_headers)
#                                       build/metal-shaders/air_{msad,samplepos,tessellation}.h
#                                         (vfm-airconv, guest/airconv-helper/build.sh)
#
# Needs Xcode's Metal toolchain (xcodebuild -downloadComponent MetalToolchain).
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DEVELOPER_DIR=$("$root/scripts/find-xcode.sh" --metal) || {
  echo "build-metal-shaders: needs Xcode with its Metal toolchain (xcodebuild -downloadComponent MetalToolchain)" >&2
  exit 1
}
export DEVELOPER_DIR
"$root/scripts/apply-dxmt-patches.sh"
dxmt="$root/external/dxmt"
out="$root/build/metal-shaders"
# AIR records the absolute path of each shader source. Compile copies in a neutral folder so the
# shipped output does not reveal where it was built.
work=$(mktemp -d /tmp/vfm-metal.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$out"
cp "$dxmt/src/dxmt/dxmt_command.metal" "$dxmt/src/dxmt/dxmt_command_constants.hpp" \
  "$dxmt"/src/airconv/shaders/air_*.metal "$work/"
cd "$work"
xcrun -sdk macosx metal -o dxmt_command.air -c dxmt_command.metal
xcrun -sdk macosx metallib -o dxmt_command.metallib dxmt_command.air
xxd -n dxmt_command -i dxmt_command.metallib dxmt_command.h
for name in air_msad air_samplepos air_tessellation; do
  xcrun -sdk macosx metal -o "$name.air" -c "$name.metal" -std=metal3.1 --target=air64-apple-macos14.0
  xxd -n "$name" -i "$name.air" "$name.h"
done
mv "$work"/*.h "$out/"
ls "$out"
