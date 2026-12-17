#!/bin/sh
# Build the ARM64 guest kernel (raw Image) for libkrun.
#
#   scripts/build-kernel.sh -> build/guest/Image, kernel.config, kernel.release, webcam module
#
# Source: the pinned "linux" file in deps/sources.lock (libkrun's kernel fork).
# Base config: external/libkrunfw/config-libkrunfw_aarch64; our fragment:
# guest/kernel/vfm.config. The build runs in an arm64 Linux container and keeps
# the source tree in a Docker volume, because kernel file names collide on the
# case-insensitive macOS file system.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/fetch-deps.sh" linux libkrunfw v4l2loopback >/dev/null
rev=$(awk '$1=="linux"{print $3}' "$root/deps/sources.lock" | sed 's#.*/##; s#\.tar\.gz##')
tarball="$root/external/archives/$rev.tar.gz"
out="$root/build/guest"
mkdir -p "$out"
image=${KERNEL_BUILDER_IMAGE:-debian:trixie}

docker run --rm --platform linux/arm64 \
  -v vfm-kernel-build:/work \
  -v "$tarball:/in/linux.tar.gz:ro" \
  -v "$root/external/libkrunfw/config-libkrunfw_aarch64:/in/base.config:ro" \
  -v "$root/guest/kernel/vfm.config:/in/vfm.config:ro" \
  -v "$root/external/v4l2loopback:/in/v4l2loopback:ro" \
  -v "$out:/out" \
  -e REV="$rev" -e JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN)}" \
  "$image" sh -euc '
    export DEBIAN_FRONTEND=noninteractive
    apt-get -qq update >/dev/null
    apt-get -qq install -y --no-install-recommends build-essential bc bison flex libssl-dev \
      libelf-dev cpio perl python3 kmod ca-certificates >/dev/null
    src=/work/linux-$REV
    if [ ! -f "$src/.unpacked" ]; then
      rm -rf "$src"; mkdir -p "$src"
      tar -xzf /in/linux.tar.gz -C "$src" --strip-components=1
      touch "$src/.unpacked"
    fi
    cd "$src"
    cp /in/base.config .config
    scripts/kconfig/merge_config.sh -m .config /in/vfm.config >/dev/null
    make -s ARCH=arm64 olddefconfig
    # every option of the fragment must survive olddefconfig
    grep -v "^#" /in/vfm.config | sed "/^$/d" | while read -r line; do
      grep -qx "$line" .config || { echo "config option lost: $line" >&2; exit 1; }
    done
    make -s ARCH=arm64 -j"$JOBS" Image modules
    camera=$(mktemp -d)
    trap "rm -rf \"$camera\"" EXIT
    cp /in/v4l2loopback/Kbuild /in/v4l2loopback/v4l2loopback.c \
      /in/v4l2loopback/v4l2loopback.h /in/v4l2loopback/v4l2loopback_formats.h "$camera/"
    make -s ARCH=arm64 -j"$JOBS" M="$camera" modules
    mkdir -p /out/camera-modules
    cp "$camera/v4l2loopback.ko" modules.builtin modules.builtin.modinfo /out/camera-modules/
    printf "%s\n" "extra/v4l2loopback.ko" > /out/camera-modules/modules.order
    cp arch/arm64/boot/Image /out/Image
    cp .config /out/kernel.config
    make -s ARCH=arm64 kernelrelease > /out/kernel.release
  '
echo "kernel: $out/Image ($(cat "$out/kernel.release"))"
