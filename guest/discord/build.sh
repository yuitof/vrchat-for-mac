#!/bin/sh
# Build the Discord Rich Presence pieces for an existing development guest:
# the aarch64 relay (vfm-discord) and the x86-64 Windows pipe bridge
# (vfm-discord-bridge.exe). scripts/build-rootfs.sh builds the same for images.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
out="$root/build/guest"
mkdir -p "$out"
image=${ROOTFS_BUILDER_IMAGE:-fedora:45}
docker run --rm --platform linux/arm64 \
  -v "$root/guest/discord:/in:ro" -v "$out:/out" "$image" sh -euc '
    dnf -q -y install gcc glibc-devel ucrt64-gcc >/dev/null
    gcc -std=gnu11 -O2 -Wall -Wextra -pthread /in/vfm-discord.c -o /out/vfm-discord.new
    x86_64-w64-mingw32ucrt-gcc -std=gnu11 -O2 -Wall -Wextra -mwindows -s \
      /in/vfm-discord-bridge.c -o /out/vfm-discord-bridge.exe.new -lws2_32
    mv /out/vfm-discord.new /out/vfm-discord
    mv /out/vfm-discord-bridge.exe.new /out/vfm-discord-bridge.exe
  '
