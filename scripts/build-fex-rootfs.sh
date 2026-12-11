#!/bin/sh
# Build the x86-64 sysroot that Steam's FEX compatibility tool and Steam Linux
# Runtime use as "graphics provider" on ARM64 (SteamOS path
# /usr/share/guestos/fex-mesa): glibc, ldconfig, ld.so.cache and Mesa for
# x86-64, plus graphics_provider.json (steam-runtime-tools format v0,
# external/steam-runtime-tools/docs/steam-runtime-graphics-provider.json.5.md).
#
#   scripts/build-fex-rootfs.sh   -> build/guest/fex-mesa.tar
#
# Mesa here is software rendering only (llvmpipe, diagnostic). The product
# graphics path is vfm-gpu, which does not use this Mesa.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$root/build/guest"
mkdir -p "$out"
# fedora:45 manifest list (same pin as the arm64 builder), amd64 variant
image=${FEX_ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}

docker run --rm --platform linux/amd64 -v "$out:/out" "$image" sh -euc '
  R=/sysroot
  dnf -q -y --installroot=$R --releasever=45 --use-host-config \
    --setopt=install_weak_deps=False install \
    glibc glibc-langpack-en libstdc++ libgcc zlib bzip2-libs xz-libs \
    mesa-dri-drivers mesa-libGL mesa-libEGL mesa-libgbm libglvnd libglvnd-glx libglvnd-egl \
    libdrm libX11 libXext libxcb libxshmfence libwayland-client expat \
    >/dev/null
  dnf -q --installroot=$R clean all >/dev/null
  rm -rf $R/var/cache/* $R/var/log/* $R/usr/share/doc $R/usr/share/man
  chroot $R /usr/sbin/ldconfig
  cat > $R/graphics_provider.json <<JSON
{
  "graphics_provider_v0": {
    "architectures": {
      "x86_64-linux-gnu": { "dri": "/usr/lib64/dri", "gbm": "/usr/lib64/gbm" }
    },
    "va_api": false,
    "vdpau": false
  }
}
JSON
  tar -C $R -cf /out/fex-mesa.tar.part .
  mv /out/fex-mesa.tar.part /out/fex-mesa.tar
  du -sh $R | cut -f1
'
echo "fex rootfs: $out/fex-mesa.tar"
