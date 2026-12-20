#!/bin/sh
# Build libkrun (pinned) and vfm-vmm, then sign vfm-vmm for Hypervisor.framework.
#
#   scripts/build-vmm.sh       -> build/bin/ (including vfm-vmm and VRChat)
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/fetch-deps.sh" libkrun >/dev/null
krun="$root/external/libkrun"
# Apply our patch set (patches/libkrun) once; a fresh checkout gets it, a patched
# tree is left alone, anything else stops the build.
patches="$root/patches/libkrun"
configurable_qos="$patches/0005-macos-configurable-vcpu-qos.patch"
for patch in "$patches"/*.patch; do
  # 0005 rewrites the code added by 0004, so check the newer hunk on subsequent builds.
  if [ "$(basename "$patch")" = 0004-macos-vcpu-user-interactive-qos.patch ] &&
     git -C "$krun" apply --reverse --check "$configurable_qos" 2>/dev/null; then
    continue
  fi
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
LIBKRUN_LIB_DIR="$krun/target/release" cargo build --release -p vfm-vmm -p vfm-gpu-provider -p vfm-gpu-executor --manifest-path "$root/Cargo.toml"
bin="$root/build/bin"
mkdir -p "$bin"
# Each file is prepared under a temporary name and renamed into place, so a running
# VM keeps its (unlinked) files intact instead of having them rewritten under it.
stage="$bin/.stage"
rm -rf "$stage"; mkdir -p "$stage"
cp "$krun/target/release/libkrun.dylib" "$stage/libkrun.2.dylib"
install_name_tool -id @rpath/libkrun.2.dylib "$stage/libkrun.2.dylib"
cp "$root/target/release/vfm-vmm" "$stage/vfm-vmm"
install_name_tool -change libkrun.2.dylib @rpath/libkrun.2.dylib "$stage/vfm-vmm"
install_name_tool -add_rpath @executable_path "$stage/vfm-vmm" 2>/dev/null || true
cp "$root/target/release/libvfm_gpu_provider.dylib" "$stage/libvfm_gpu_provider.dylib"
codesign -f -s - "$stage/libvfm_gpu_provider.dylib"
# One executor process per guest GPU context (ADR-0015). macOS uses the
# installed executable's basename as the process name.
cp "$root/target/release/vfm-gpu-executor" "$stage/VRChat"
codesign -f -s - "$stage/VRChat"
# DXMT's unix side for protocol v1, without the shader compiler (it runs in the guest,
# ADR-0014; patches/dxmt/0003). Optional: without it the executor serves the PoC only.
rm -f "$bin/winemetal.dylib"   # the earlier build, with airconv and LLVM
if [ -f "$root/build/dxmt-host/src/nativemetal/winemetal_noairconv.dylib" ]; then
  cp "$root/build/dxmt-host/src/nativemetal/winemetal_noairconv.dylib" "$stage/winemetal_noairconv.dylib"
  codesign -f -s - "$stage/winemetal_noairconv.dylib"
fi
codesign -f -s - "$stage/libkrun.2.dylib"
codesign -f -s - --entitlements "$root/vmm/vfm-vmm.entitlements" "$stage/vfm-vmm"
# Publish the executor before the provider that launches it.
mv -f "$stage/VRChat" "$bin/"
for f in "$stage"/*; do mv -f "$f" "$bin/"; done
rmdir "$stage"
echo "vmm: $bin/vfm-vmm"
