#!/bin/sh
# Build DXMT natively for macOS arm64 (no Wine).
#
#   scripts/build-dxmt-host.sh          -> build/dxmt-host/src/nativemetal/winemetal_noairconv.dylib
#       DXMT's unix-side Metal functions without the shader compiler (patches/dxmt/0003), the
#       library the vfm-gpu executor loads and the app ships. Needs no LLVM (patches/dxmt/0009).
#   scripts/build-dxmt-host.sh --full   -> also build/dxmt-host/src/{nativemetal,d3d11,dxgi,d3d10}/*.dylib
#       with airconv: winemetal.dylib and the native d3d11/dxgi/d3d10core dylibs for host-side
#       reference runs and the macOS test helper (guest/airconv-helper/build.sh --macos). Links
#       LLVM 15.0.7 from the official macOS arm64 release binaries (deps/sources.lock llvm-macos).
#
# Needs Xcode's Metal toolchain (xcodebuild -downloadComponent MetalToolchain).
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
case "${1:-}" in
  '') full=no ;;
  --full) full=yes ;;
  *) echo "usage: $0 [--full]" >&2; exit 2 ;;
esac
DEVELOPER_DIR=$("$root/scripts/find-xcode.sh" --metal) || {
  echo "build-dxmt-host: needs Xcode with its Metal toolchain (xcodebuild -downloadComponent MetalToolchain)" >&2
  exit 1
}
export DEVELOPER_DIR
"$root/scripts/apply-dxmt-patches.sh"
build="$root/build/dxmt-host"
llvm="$root/build/llvm15-macos"
if [ "$full" = yes ]; then
  "$root/scripts/fetch-deps.sh" llvm-macos >/dev/null
  if [ ! -f "$llvm/.unpacked" ]; then
    rm -rf "$llvm"
    mkdir -p "$llvm"
    # Headers and static libraries only; the release also carries clang and the tools.
    tar -xJf "$root/external/archives/clang%2Bllvm-15.0.7-arm64-apple-darwin22.0.tar.xz" -C "$llvm" \
      --strip-components=1 '*/include' '*/lib/libLLVM*.a'
    touch "$llvm/.unpacked"
  fi
fi
if [ ! -f "$build/build.ninja" ]; then
  meson setup "$build" "$root/external/dxmt" -Dnative_airconv="$( [ "$full" = yes ] && echo true || echo false)" \
    -Dnative_llvm_path="$llvm" --buildtype release >/dev/null
elif [ "$full" = yes ]; then
  meson configure "$build" -Dnative_airconv=true -Dnative_llvm_path="$llvm" >/dev/null
fi
if [ "$full" = yes ]; then
  meson compile -C "$build"
  ls -la "$build"/src/*/*.dylib
else
  meson compile -C "$build" winemetal_noairconv
  ls -la "$build/src/nativemetal/winemetal_noairconv.dylib"
fi
