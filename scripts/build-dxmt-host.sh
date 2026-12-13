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
# Find the applied patches by undoing them newest first in a temporary index.
# This also recognizes earlier patches when a later patch changes the same hunk.
dxmt="$root/external/dxmt"
patch_state=$(mktemp -d)
trap 'rm -r "$patch_state"' EXIT
dxmt_index() { GIT_INDEX_FILE="$patch_state/index" git -C "$dxmt" "$@"; }
dxmt_index read-tree HEAD
dxmt_index add -A -- src
set --
for patch in "$root"/patches/dxmt/*.patch; do set -- "$patch" "$@"; done
for patch do
  if dxmt_index apply --cached --reverse "$patch" 2>/dev/null; then
    touch "$patch_state/$(basename "$patch")"
  fi
done
for patch in "$root"/patches/dxmt/*.patch; do
  [ ! -e "$patch_state/$(basename "$patch")" ] || continue
  if ! git -C "$dxmt" apply "$patch"; then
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
