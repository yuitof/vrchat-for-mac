#!/bin/sh
# Build the guest winemetal.so (vfm-gpu client over virtio-gpu) for
# x86_64-linux-gnu (Proton x86-64 under FEX) and aarch64-linux-gnu.
#
#   gpu/client/guest/build.sh  -> build/guest-client/{x86_64,aarch64}/winemetal.so
#
# Compiled in Fedora containers (the guest's own distribution and glibc).
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
image=${ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}
"$root/scripts/fetch-deps.sh" dxmt >/dev/null
for arch in x86_64 aarch64; do
  platform=linux/amd64; [ $arch = aarch64 ] && platform=linux/arm64
  mkdir -p "$root/build/guest-client/$arch"
  docker run --rm --platform $platform \
    -v "$root/gpu:/gpu:ro" -v "$root/external/dxmt/src:/dxmt:ro" -v "$root/build/guest-client/$arch:/out" \
    -v vfm-dnf-cache-$arch:/var/cache/libdnf5 \
    "$image" sh -euc '
      command -v gcc >/dev/null || dnf -y -q --setopt=keepcache=1 install gcc >/dev/null
      gcc -std=gnu11 -O2 -g -Wall -Wno-unused-function -Wno-attributes -fPIC -shared -fvisibility=hidden \
        -I /gpu/client -I /gpu/proto -I /dxmt/winemetal -I /dxmt/airconv \
        -o /out/winemetal.so /gpu/client/guest/unixlib.c /gpu/client/guest/transport_virtgpu.c \
        /gpu/client/vfmg_client.c -lpthread -ldl
      chown '"$(id -u):$(id -g)"' /out/winemetal.so'
  file "$root/build/guest-client/$arch/winemetal.so"
done
