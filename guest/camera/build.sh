#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
mkdir -p "$root/build/guest"
"$root/scripts/fetch-deps.sh" v4l2loopback >/dev/null
docker run --rm --platform linux/arm64 \
    -v "$root/guest/camera:/src:ro" -v "$root/build/guest:/out" \
    -v "$root/external/v4l2loopback:/v4l2loopback:ro" debian:trixie sh -euc '
    export DEBIAN_FRONTEND=noninteractive
    apt-get -qq update >/dev/null
    apt-get -qq install -y --no-install-recommends gcc libc6-dev linux-libc-dev >/dev/null
    cc -std=gnu11 -O2 -Wall -Wextra -Werror -I/v4l2loopback /src/vfm-camera.c -o /out/vfm-camera.new
    mv /out/vfm-camera.new /out/vfm-camera'
