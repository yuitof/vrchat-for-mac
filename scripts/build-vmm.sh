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
# libkrun itself only (its krun-init-blob needs a musl target we do not use:
# our guest boots its own kernel and init).
(cd "$krun" && cargo build --release -p libkrun --no-default-features \
  --features blk,net,gpu,input,ffi)
LIBKRUN_LIB_DIR="$krun/target/release" cargo build --release -p vfm-vmm --manifest-path "$root/Cargo.toml"
bin="$root/build/bin"
mkdir -p "$bin"
cp "$krun/target/release/libkrun.dylib" "$bin/libkrun.2.dylib"
install_name_tool -id @rpath/libkrun.2.dylib "$bin/libkrun.2.dylib"
cp "$root/target/release/vfm-vmm" "$bin/vfm-vmm"
install_name_tool -change libkrun.2.dylib @rpath/libkrun.2.dylib "$bin/vfm-vmm"
install_name_tool -add_rpath @executable_path "$bin/vfm-vmm" 2>/dev/null || true
codesign -f -s - "$bin/libkrun.2.dylib"
codesign -f -s - --entitlements "$root/vmm/vfm-vmm.entitlements" "$bin/vfm-vmm"
echo "vmm: $bin/vfm-vmm"
