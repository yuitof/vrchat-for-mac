#!/bin/sh
# Build DXMT natively for macOS arm64 (no Wine): winemetal_noairconv.dylib (DXMT's
# unix-side Metal functions without the shader compiler, patches/dxmt/0003) for the
# vfm-gpu executor; winemetal.dylib (with airconv, LLVM 15) and the native
# d3d11/dxgi/d3d10core dylibs for host-side reference runs and the macOS helper.
#
#   scripts/build-dxmt-host.sh     -> build/dxmt-host/src/{nativemetal,d3d11,dxgi,d3d10}/*.dylib
#
# Needs Xcode's Metal toolchain (xcodebuild -downloadComponent MetalToolchain)
# and LLVM 15 (scripts/build-llvm15.sh).
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
"$root/scripts/fetch-deps.sh" dxmt dxmt/include/native/directx >/dev/null
[ -x "$root/build/llvm15/install/bin/llvm-tblgen" ] || "$root/scripts/build-llvm15.sh"
# Local DXMT patch set (patches/dxmt, ADR-0011), applied once.
for patch in "$root"/patches/dxmt/*.patch; do
  if git -C "$root/external/dxmt" apply --check "$patch" 2>/dev/null; then
    git -C "$root/external/dxmt" apply "$patch"
  elif ! git -C "$root/external/dxmt" apply --reverse --check "$patch" 2>/dev/null; then
    echo "dxmt: $(basename "$patch") neither applies nor is applied" >&2
    exit 1
  fi
done
if [ ! -f "$root/build/dxmt-host/build.ninja" ]; then
  meson setup "$root/build/dxmt-host" "$root/external/dxmt" \
    -Dnative_llvm_path="$root/build/llvm15/install" --buildtype release >/dev/null
fi
meson compile -C "$root/build/dxmt-host"
ls -la "$root"/build/dxmt-host/src/*/*.dylib
