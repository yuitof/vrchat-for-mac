#!/bin/sh
# Build the camera's relay and the DirectShow camera for an existing development guest.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
out="$root/build/guest"
mkdir -p "$out"
image=${ROOTFS_BUILDER_IMAGE:-fedora:45}
docker run --rm --platform linux/arm64 -v "$root/guest/camera:/in:ro" -v "$out:/out" "$image" sh -euc '
  dnf -q -y install gcc glibc-devel ucrt64-gcc >/dev/null
  gcc -std=gnu11 -O2 -Wall -Wextra -Werror /in/vfm-camera.c -o /out/vfm-camera.new
  x86_64-w64-mingw32ucrt-gcc -std=gnu11 -O2 -Wall -Wextra -shared -s /in/vfm-webcam.c /in/vfm-webcam.def \
    -o /out/vfm-webcam.dll.new -lstrmiids -luuid -lole32 -loleaut32 -ladvapi32 -lws2_32
  mv /out/vfm-camera.new /out/vfm-camera
  mv /out/vfm-webcam.dll.new /out/vfm-webcam.dll'
