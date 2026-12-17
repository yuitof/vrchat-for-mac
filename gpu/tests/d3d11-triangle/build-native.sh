#!/bin/sh
# Build and run the D3D11 reference triangle against DXMT's native build
# (scripts/build-dxmt-host.sh --full): the baseline for the remoted runs.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
D="$root/build/dxmt-host/src"
[ -f "$D/d3d11/d3d11.dylib" ] || "$root/scripts/build-dxmt-host.sh" --full >/dev/null
X="$root/external/dxmt/include"
[ -f "$root/build/d3d11-triangle/vs.dxbc" ] || "$root/gpu/tests/d3d11-triangle/gen-dxbc.sh"
clang++ -std=c++20 -O1 -DNOMINMAX -Wno-extern-c-compat -I "$X/native/windows" -I "$X/native/directx" -I "$X" \
  -o "$root/build/bin/d3d11-triangle-native" "$root/gpu/tests/d3d11-triangle/d3d11_triangle.cpp" \
  "$D/d3d11/d3d11.dylib" -Wl,-rpath,"$D/d3d11" -Wl,-rpath,"$D/dxgi" -Wl,-rpath,"$D/nativemetal"
"$root/build/bin/d3d11-triangle-native" "$root/build/d3d11-triangle/vs.dxbc" "$root/build/d3d11-triangle/ps.dxbc"
