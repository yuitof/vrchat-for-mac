#!/bin/sh
# Build the Wine modules used by proton-dxmt for device forwarding.
# With --camera, build the Windows DirectShow capture filter instead of audio.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/fetch-deps.sh" wine >/dev/null
case "${1:-}" in
  "") out="$root/build/wine-audio"; camera=no ;;
  --camera) out="$root/build/wine-camera"; camera=yes ;;
  *) echo "usage: $0 [--camera]" >&2; exit 2 ;;
esac
mkdir -p "$out"
pin=957ac7cfa4f533fe995b3cccdddf9646b25f16f0
# Match the glibc generation of Steam Linux Runtime 4.
image=${WINE_AUDIO_BUILDER_IMAGE:-debian:trixie}
docker run --rm --platform linux/amd64 \
  -v "$root/external/archives/$pin.tar.gz:/in/wine.tar.gz:ro" \
  -v "$root/patches/wine:/in/patches:ro" \
  -v "$out:/out" -e CAMERA="$camera" -e JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN)}" "$image" sh -euc '
    export DEBIAN_FRONTEND=noninteractive
    apt-get -qq update
    apt-get install -y -qq --no-install-recommends build-essential autoconf automake \
      flex bison gcc-mingw-w64-x86-64 libpulse-dev pkg-config patch python3 >/dev/null
    mkdir -p /work/src /work/build
    tar -xzf /in/wine.tar.gz -C /work/src --strip-components=1
    cd /work/src
    if [ "$CAMERA" = yes ]; then
      patch -p1 < /in/patches/0002-qcap-smart-tee-preview.patch
    else
      patch -p1 < /in/patches/0003-valve-audio-20261221.patch
      patch -p1 < /in/patches/0001-vfm-audio-hotplug.patch
    fi
    XDG_CACHE_HOME=/work dlls/winevulkan/make_vulkan -x vk.xml -X video.xml
    tools/make_requests
    tools/make_specfiles || true
    autoreconf -f
    cd /work/build
    /work/src/configure --enable-win64 --enable-archs=x86_64 --without-x --without-freetype \
      --without-gstreamer --without-vulkan --without-wayland --without-dbus --without-gnutls \
      --without-cups --without-sane --without-pcap --without-usb --without-v4l2 --without-alsa \
      --without-oss --without-opencl --without-krb5 --without-netapi --without-ffmpeg >/dev/null
    if [ "$CAMERA" = yes ]; then
      make -s -j"$JOBS" dlls/qcap/x86_64-windows/qcap.dll
      install -m 644 dlls/qcap/x86_64-windows/qcap.dll /out/qcap.dll
    else
      make -s -j"$JOBS" dlls/mmdevapi/x86_64-windows/mmdevapi.dll dlls/winepulse.drv/winepulse.so
      install -m 644 dlls/mmdevapi/x86_64-windows/mmdevapi.dll /out/mmdevapi.dll
      install -m 644 dlls/winepulse.drv/winepulse.so /out/winepulse.so
    fi
  '
printf '%s\n' '1796831738 experimental-11.0-20261209-x86_64' > "$out/proton-version"
