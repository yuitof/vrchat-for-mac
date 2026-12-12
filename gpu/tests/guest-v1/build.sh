#!/bin/sh
# Build G3 (gpu/tests/guest-v1) for aarch64 and x86_64 Linux.
#   gpu/tests/guest-v1/build.sh -> build/guest-client/{x86_64,aarch64}/guest_v1
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
image=${ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}
for arch in x86_64 aarch64; do
  platform=linux/amd64; [ $arch = aarch64 ] && platform=linux/arm64
  mkdir -p "$root/build/guest-client/$arch"
  docker run --rm --platform $platform \
    -v "$root/gpu:/gpu:ro" -v "$root/external/dxmt/src:/dxmt:ro" -v "$root/build/guest-client/$arch:/out" \
    -v vfm-dnf-cache-$arch:/var/cache/libdnf5 \
    "$image" sh -euc '
      command -v gcc >/dev/null || dnf -y -q --setopt=keepcache=1 install gcc >/dev/null
      mkdir -p /tmp/s && cp /dxmt/winemetal/winemetal_thunks.c /gpu/client/native-shim/wineunixlib.h /tmp/s/
      gcc -std=gnu11 -O2 -g -w -I /tmp/s -I /dxmt/winemetal -I /dxmt/airconv -o /out/guest_v1 \
        /gpu/tests/guest-v1/guest_v1.c /tmp/s/winemetal_thunks.c -ldl
      chown '"$(id -u):$(id -g)"' /out/guest_v1'
done
ls -la "$root"/build/guest-client/*/guest_v1
