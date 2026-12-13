#!/bin/sh
# M10 test "D1": the D3D11 reference triangle through protocol v1 on the host.
#
#   d3d11_triangle -> DXMT native d3d11/dxgi -> DXMT winemetal thunks
#     -> vfm-gpu client (gpu/client) -> shared-memory ring -> vfm-gpu-executor
#     -> DXMT's Unix functions (winemetal_noairconv.dylib) -> Metal
#
# Must print the same pixels as build-native.sh. VFMG_DEBUG=1 reports every
# rejected message; VFMG_TRACE=1 lists every forwarded call.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
R="$root/build/dxmt-remote"
X="$root/external/dxmt/include"
[ -f "$root/build/d3d11-triangle/vs.dxbc" ] || "$root/gpu/tests/d3d11-triangle/gen-dxbc.sh"
(cd "$root" && cargo build -q --release -p vfm-gpu-executor)
"$root/gpu/client/native-shim/build.sh" >/dev/null
clang++ -std=c++20 -O1 -DNOMINMAX -Wno-extern-c-compat -I "$X/native/windows" -I "$X/native/directx" -I "$X" \
  -o "$root/build/bin/d3d11-triangle-remote" "$root/gpu/tests/d3d11-triangle/d3d11_triangle.cpp" \
  "$R/d3d11/d3d11.dylib" -Wl,-rpath,"$R/d3d11" -Wl,-rpath,"$R/dxgi" -Wl,-rpath,"$R/nativemetal"
VFMG_EXECUTOR="$root/target/release/vfm-gpu-executor" \
VFMG_DXMT_LIB="$root/build/dxmt-host/src/nativemetal/winemetal_noairconv.dylib" \
DXMT_SHADER_CACHE=0 \
  "$root/build/bin/d3d11-triangle-remote" "$root/build/d3d11-triangle/vs.dxbc" "$root/build/d3d11-triangle/ps.dxbc"
