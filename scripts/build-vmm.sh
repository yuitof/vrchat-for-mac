#!/bin/sh
# Build libkrun (pinned) and vfm-vmm, then sign vfm-vmm for Hypervisor.framework.
#
#   scripts/build-vmm.sh       -> build/bin/vfm-vmm, build/bin/libkrun.2.dylib
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/fetch-deps.sh" libkrun >/dev/null
krun="$root/external/libkrun"
# Apply our patch set (patches/libkrun) once; a fresh checkout gets it, a patched
# tree is left alone, anything else stops the build.
for patch in "$root"/patches/libkrun/*.patch; do
  if git -C "$krun" apply --check "$patch" 2>/dev/null; then
    git -C "$krun" apply "$patch"
  elif ! git -C "$krun" apply --reverse --check "$patch" 2>/dev/null; then
    echo "libkrun: $(basename "$patch") neither applies nor is applied" >&2
    exit 1
  fi
done
# libkrun itself only (its krun-init-blob needs a musl target we do not use:
# our guest boots its own kernel and init).
(cd "$krun" && cargo build --release -p libkrun --no-default-features \
  --features blk,net,gpu,input,ffi)
LIBKRUN_LIB_DIR="$krun/target/release" cargo build --release -p vfm-vmm -p vfm-gpu-provider --manifest-path "$root/Cargo.toml"
bin="$root/build/bin"
mkdir -p "$bin"
cp "$krun/target/release/libkrun.dylib" "$bin/libkrun.2.dylib"
install_name_tool -id @rpath/libkrun.2.dylib "$bin/libkrun.2.dylib"
cp "$root/target/release/vfm-vmm" "$bin/vfm-vmm"
install_name_tool -change libkrun.2.dylib @rpath/libkrun.2.dylib "$bin/vfm-vmm"
install_name_tool -add_rpath @executable_path "$bin/vfm-vmm" 2>/dev/null || true
cp "$root/target/release/libvfm_gpu_provider.dylib" "$bin/libvfm_gpu_provider.dylib"
codesign -f -s - "$bin/libvfm_gpu_provider.dylib"
# DXMT's unix side for protocol v1 (optional: without it the provider serves the PoC only)
if [ -f "$root/build/dxmt-host/src/nativemetal/winemetal.dylib" ]; then
  cp "$root/build/dxmt-host/src/nativemetal/winemetal.dylib" "$bin/winemetal.dylib"
  codesign -f -s - "$bin/winemetal.dylib"
fi
codesign -f -s - "$bin/libkrun.2.dylib"
codesign -f -s - --entitlements "$root/vmm/vfm-vmm.entitlements" "$bin/vfm-vmm"
echo "vmm: $bin/vfm-vmm"
