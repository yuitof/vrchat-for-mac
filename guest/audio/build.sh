#!/bin/sh
# Build the native aarch64 PipeWire client for an existing development guest.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
out="$root/build/guest"
mkdir -p "$out"
image=${ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}
docker run --rm --platform linux/arm64 \
  -v "$root/guest/audio:/in:ro" -v "$out:/out" "$image" sh -euc '
    dnf -q -y install gcc glibc-devel pkgconf-pkg-config pipewire-devel >/dev/null
    gcc -std=gnu11 -O2 -Wall -Wextra /in/vfm-audio.c -o /out/vfm-audio.new \
      $(pkg-config --cflags --libs libpipewire-0.3)
    mv /out/vfm-audio.new /out/vfm-audio
  '
