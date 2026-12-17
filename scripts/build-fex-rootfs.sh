#!/bin/sh
# Build the x86-64 sysroot that Steam's FEX compatibility tool and Steam Linux
# Runtime use as "graphics provider" on ARM64 (SteamOS path
# /usr/share/guestos/fex-mesa): glibc, ldconfig, ld.so.cache and Mesa for
# x86-64, plus graphics_provider.json (steam-runtime-tools format v0,
# external/steam-runtime-tools/docs/steam-runtime-graphics-provider.json.5.md).
#
#   scripts/build-fex-rootfs.sh   -> build/guest/fex-mesa.tar, build/guest/fex-mesa-packages.tsv
#
# Mesa here is software rendering only (llvmpipe, diagnostic). The product
# graphics path is vfm-gpu, which does not use this Mesa.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$root/build/guest"
mkdir -p "$out"
# Use the same release as the arm64 guest for the amd64 sysroot.
image=${FEX_ROOTFS_BUILDER_IMAGE:-fedora:45}

docker run --rm --platform linux/amd64 -v "$out:/out" "$image" sh -euc '
  R=/sysroot
  dnf -q -y --installroot=$R --releasever=45 --use-host-config \
    --setopt=install_weak_deps=False install \
    glibc glibc-langpack-en libstdc++ libgcc zlib bzip2-libs xz-libs \
    mesa-dri-drivers mesa-libGL mesa-libEGL mesa-libgbm libglvnd libglvnd-glx libglvnd-egl \
    libdrm libX11 libXext libxcb libxshmfence libwayland-client expat \
    >/dev/null
  # Name, version, license and source RPM of each package, for the release license manifest.
  rpm --root $R -qa --qf "%{NAME}\t%{VERSION}-%{RELEASE}.%{ARCH}\t%{LICENSE}\t%{SOURCERPM}\n" | sort > /out/fex-mesa-packages.tsv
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
