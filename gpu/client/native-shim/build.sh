#!/bin/sh
# Native host test loop: DXMT's native d3d11/dxgi with a winemetal.dylib whose
# unix calls go through the vfm-gpu client to a vfm-gpu-executor process.
#
#   gpu/client/native-shim/build.sh   -> build/dxmt-remote/{d3d11,dxgi,nativemetal}/
#
# Run a native D3D11 program linked against build/dxmt-remote/d3d11/d3d11.dylib
# with VFMG_EXECUTOR=target/release/vfm-gpu-executor and
# VFMG_DXMT_LIB=build/dxmt-host/src/nativemetal/winemetal_noairconv.dylib.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
out="$root/build/dxmt-remote"
dx="$root/external/dxmt"
mkdir -p "$out/d3d11" "$out/dxgi" "$out/nativemetal" "$out/src"
# DXMT's thunk sources include "wineunixlib.h" with quotes, which searches their own
# directory first: compile copies next to our header instead.
cp "$dx/src/winemetal/winemetal_thunks.c" "$dx/src/winemetal/airconv_thunks.c" "$root/gpu/client/native-shim/wineunixlib.h" "$out/src/"
[ -f "$root/build/dxmt-host/src/d3d11/d3d11.dylib" ] || "$root/scripts/build-dxmt-host.sh" --full >/dev/null
cp "$root/build/dxmt-host/src/d3d11/d3d11.dylib" "$out/d3d11/"
cp "$root/build/dxmt-host/src/dxgi/dxgi.dylib" "$out/dxgi/"
clang -std=gnu11 -O2 -g -Wall -Wno-unused-function -Wno-ignored-attributes -dynamiclib \
  -install_name @rpath/winemetal.dylib \
  -I "$root/gpu/client/native-shim" -I "$root/gpu/client" -I "$root/gpu/proto" \
  -I "$dx/src/winemetal" -I "$dx/src/airconv" -I "$dx/include" \
  -o "$out/nativemetal/winemetal.dylib" \
  "$out/src/winemetal_thunks.c" "$out/src/airconv_thunks.c" \
  "$root/gpu/client/vfmg_client.c" "$root/gpu/client/native-shim/transport_shm.c"
# the shader compiler helper runs next to the client (ADR-0014)
helper="$root/build/airconv-helper/macos-arm64/vfm-airconv"
[ -x "$helper" ] || "$root/guest/airconv-helper/build.sh" --macos
# a new file, renamed into place: overwriting a signed binary in place gets it killed
# at its next launch (the kernel caches the old signature for that file)
if ! cmp -s "$helper" "$out/nativemetal/vfm-airconv"; then
  cp "$helper" "$out/nativemetal/.vfm-airconv.new" && mv -f "$out/nativemetal/.vfm-airconv.new" "$out/nativemetal/vfm-airconv"
fi
codesign -f -s - "$out/nativemetal/winemetal.dylib" "$out/d3d11/d3d11.dylib" "$out/dxgi/dxgi.dylib" 2>/dev/null
echo "dxmt-remote: $out"
