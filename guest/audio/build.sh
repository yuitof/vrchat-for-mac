#!/bin/sh
# Build the native aarch64 PipeWire client and the PulseAudio filter for an existing development guest.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
out="$root/build/guest"
mkdir -p "$out"
image=${ROOTFS_BUILDER_IMAGE:-fedora:45}
docker run --rm --platform linux/arm64 \
  -v "$root/guest/audio:/in:ro" -v "$out:/out" "$image" sh -euc '
    dnf -q -y install gcc glibc-devel pkgconf-pkg-config pipewire-devel >/dev/null
    gcc -std=gnu11 -O2 -Wall -Wextra /in/vfm-audio.c -o /out/vfm-audio.new \
      $(pkg-config --cflags --libs libpipewire-0.3)
    gcc -std=gnu11 -O2 -Wall -Wextra /in/vfm-pulse-filter.c -o /out/vfm-pulse-filter.new
    mv /out/vfm-audio.new /out/vfm-audio
    mv /out/vfm-pulse-filter.new /out/vfm-pulse-filter
  '
