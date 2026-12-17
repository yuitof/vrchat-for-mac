#!/bin/sh
# Build DXMT's x86-64 Windows side for the guest (Proton x86-64 under FEX):
# d3d11.dll, dxgi.dll and d3d10core.dll as native PE DLLs (Proton loads them in
# place of DXVK's, with native-only overrides) and winemetal.dll as a Wine
# builtin (it owns the unix library).
# DXMT's own unix side (a macOS winemetal.so) is not built: in the guest,
# winemetal.dll's unix calls go to our client (gpu/client/guest).
#
#   scripts/build-dxmt-pe.sh   -> build/dxmt-pe/x86_64-windows/{d3d11,dxgi,d3d10core,winemetal}.dll
#
# Cross-builds with mingw-w64 (UCRT) in an arm64 Linux container, the image of
# scripts/build-wine-pieces.sh, whose Wine pieces and winebuild it uses. The one
# Metal shader d3d11.dll embeds comes precompiled from a Mac
# (scripts/build-metal-shaders.sh; patches/dxmt/0009). No LLVM is needed.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/apply-dxmt-patches.sh"
shaders="$root/build/metal-shaders"
[ -f "$shaders/dxmt_command.h" ] || "$root/scripts/build-metal-shaders.sh" >/dev/null
wine="$root/build/wine"
# Earlier checkouts built winebuild for macOS. This build runs the one from the Linux build.
if [ ! -f "$wine/tree/dlls/ntdll/x86_64-windows/libntdll.a" ] ||
   [ "$(head -c 4 "$wine/tree/tools/winebuild/winebuild" 2>/dev/null)" != "$(printf '\177ELF')" ]; then
  "$root/scripts/build-wine-pieces.sh"
fi
out="$root/build/dxmt-pe"
mkdir -p "$out"
# Keep the image in step with build-wine-pieces.sh, which built winebuild.
image=${WINE_BUILDER_IMAGE:-fedora:45}
docker run --rm --platform linux/arm64 \
  -v "$root/external/dxmt:/dxmt:ro" -v "$wine/tree:/wine:ro" -v "$shaders:/shaders:ro" -v "$out:/out" \
  -v "$root/scripts/dxmt-cross-win64-ucrt.txt:/cross.txt:ro" -e JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN)}" -e OWNER="$(id -u):$(id -g)" "$image" sh -euc '
  dnf -q -y install gcc gcc-c++ ucrt64-gcc ucrt64-gcc-c++ meson ninja-build git >/dev/null
  # DXMT stamps its version with git describe.
  git config --global --add safe.directory /dxmt
  if [ ! -f /out/meson/build.ninja ]; then
    rm -rf /out/meson
    meson setup /out/meson /dxmt --cross-file /cross.txt -Dwine_build_path=/wine \
      -Dwine_builtin_dll=false -Dnative_airconv=false -Dmetal_shader_headers=/shaders \
      --buildtype release >/dev/null
  fi
  ninja -C /out/meson -j "$JOBS" src/winemetal/winemetal.dll.postproc src/d3d11/d3d11.dll \
    src/dxgi/dxgi.dll src/d3d10/d3d10core.dll
  mkdir -p /out/x86_64-windows
  for f in winemetal/winemetal d3d11/d3d11 dxgi/dxgi d3d10/d3d10core; do
    x86_64-w64-mingw32ucrt-strip -o "/out/x86_64-windows/${f#*/}.dll" "/out/meson/src/$f.dll"
  done
  chown -R "$OWNER" /out
  ls -la /out/x86_64-windows'
