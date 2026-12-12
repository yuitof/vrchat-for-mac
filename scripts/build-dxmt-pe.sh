#!/bin/sh
# Build DXMT's x86-64 Windows side for the guest (Proton x86-64 under FEX):
# d3d11.dll, dxgi.dll and d3d10core.dll as native PE DLLs (Proton loads them in
# place of DXVK's, with native-only overrides) and winemetal.dll as a Wine
# builtin (it owns the unix library).
# The unix side DXMT builds alongside (a macOS winemetal.so) is not used: in
# the guest, winemetal.dll's unix calls go to our client (gpu/client/guest).
#
#   scripts/build-dxmt-pe.sh   -> build/dxmt-pe/x86_64-windows/{d3d11,dxgi,d3d10core,winemetal}.dll
#
# Needs mingw-w64 (Homebrew), Xcode's Metal toolchain (DXMT's built-in
# shaders are compiled with xcrun metal), LLVM 15 and the Wine pieces
# (scripts/build-wine-pieces.sh, plus a host winebuild built here).
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
"$root/scripts/build-dxmt-host.sh" >/dev/null   # fetches, patches, LLVM 15
wine="$root/build/wine"
[ -f "$wine/tree/dlls/ntdll/x86_64-windows/libntdll.a" ] || "$root/scripts/build-wine-pieces.sh"
# winebuild for the host: DXMT runs "winebuild --builtin" on winemetal.dll
if [ ! -x "$wine/tree/tools/winebuild/winebuild" ]; then
  mkdir -p "$wine/tree/tools/winebuild"
  cc -O1 -w -D__WINESRC__ -I "$wine/winebuild-src/include" -I "$wine/winebuild-src" -I "$wine/winebuild-src/winebuild" \
    -DINCLUDEDIR='"/usr/include"' -DLIBDIR='"/usr/lib"' -DDLLDIR='"/usr/lib/wine"' \
    -DBIN_TO_INCLUDEDIR='"../include"' -DBIN_TO_DLLDIR='"../lib/wine"' \
    -o "$wine/tree/tools/winebuild/winebuild" "$wine"/winebuild-src/winebuild/*.c
fi
out="$root/build/dxmt-pe"
if [ ! -f "$out/build.ninja" ]; then
  meson setup "$out" "$root/external/dxmt" --cross-file "$root/external/dxmt/build-win64.txt" \
    -Dwine_build_path="$wine/tree" -Dnative_llvm_path="$root/build/llvm15/install" -Dwine_builtin_dll=false \
    --buildtype release >/dev/null
fi
# Only the PE DLLs; DXMT's own unix side (a macOS winemetal.so linked against
# Wine's Mac driver) is not built.
ninja -C "$out" src/winemetal/winemetal.dll.postproc src/d3d11/d3d11.dll src/dxgi/dxgi.dll src/d3d10/d3d10core.dll
mkdir -p "$out/x86_64-windows"
for f in winemetal/winemetal d3d11/d3d11 dxgi/dxgi d3d10/d3d10core; do
  x86_64-w64-mingw32-strip -o "$out/x86_64-windows/${f#*/}.dll" "$out/src/$f.dll"
done
ls -la "$out/x86_64-windows"
