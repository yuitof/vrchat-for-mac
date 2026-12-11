#!/bin/sh
# Build the baseline guest root file system (Fedora aarch64, ADR-0006) as a
# sparse ext4 image.
#
#   scripts/build-rootfs.sh [size]     -> build/guest/system.img (default 64G, sparse)
#
# Runs in a pinned Fedora container. The tree is assembled inside the container
# (case-sensitive) and written into the image with mkfs.ext4 -d, so nothing is
# unpacked onto the case-insensitive macOS file system.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
size=${1:-64G}
out="$root/build/guest"
mkdir -p "$out"
# fedora:45 (aarch64), pinned by digest
image=${ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}

docker run --rm --platform linux/arm64 \
  -v "$root/guest/rootfs:/in:ro" \
  -v "$out:/out" \
  -e SIZE="$size" \
  "$image" sh -euc '
    dnf -q -y install e2fsprogs gcc glibc-devel >/dev/null
    R=/rootfs
    dnf -q -y --installroot=$R --releasever=45 --use-host-config \
      --setopt=install_weak_deps=False install \
      fedora-release systemd systemd-udev util-linux procps-ng iproute \
      bash coreutils findutils grep sed gawk tar gzip xz less vim-minimal \
      ca-certificates curl python3 e2fsprogs dnf5 glibc-langpack-en kmod \
      >/dev/null
    cp -a /in/overlay/. $R/
    gcc -O2 -Wall -Wextra -pthread -o $R/usr/libexec/vfm/tso-litmus /in/tests/tso-litmus.c
    # empty root password is not used: console autologin only (development baseline)
    sed -i "s/^root:[^:]*:/root:*:/" $R/etc/shadow
    ln -sf ../usr/share/zoneinfo/UTC $R/etc/localtime
    chroot $R systemctl enable vfm-dns.service vfm-selftest.service >/dev/null 2>&1
    chroot $R systemctl mask systemd-firstboot.service >/dev/null 2>&1 || true
    dnf -q --installroot=$R clean all >/dev/null
    rm -f /out/system.img.part
    truncate -s "$SIZE" /out/system.img.part
    mkfs.ext4 -q -F -L vfm-root -d $R /out/system.img.part
    mv /out/system.img.part /out/system.img
    du -sh $R | cut -f1 > /out/rootfs.size
  '
echo "rootfs: $out/system.img (logical $(du -h -A "$out/system.img" 2>/dev/null | cut -f1 || echo "$size"), allocated $(du -h "$out/system.img" | cut -f1), tree $(cat "$out/rootfs.size"))"
