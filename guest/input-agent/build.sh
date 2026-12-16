#!/bin/sh
# Build the guest input agent (aarch64; runs natively in the VM).
#   guest/input-agent/build.sh -> build/guest/vfm-input-agent
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
image=${ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}
mkdir -p "$root/build/guest"
docker run --rm --platform linux/arm64 -v "$root/guest/input-agent:/src:ro" -v "$root/build/guest:/out" "$image" sh -euc '
  dnf -y -q install gcc libX11-devel libXfixes-devel libXtst-devel libXrandr-devel openssl-devel >/dev/null
  gcc -std=gnu11 -O2 -Wall -o /out/vfm-input-agent /src/vfm-input-agent.c /src/vnc-layout.c /src/x11-clipboard.c \
    -lX11 -lXfixes -lXtst -lXrandr -lcrypto
  chown '"$(id -u):$(id -g)"' /out/vfm-input-agent'
file "$root/build/guest/vfm-input-agent"
