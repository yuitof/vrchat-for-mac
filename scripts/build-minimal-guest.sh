#!/bin/sh
# M16: build a separate Buildroot boot probe alongside the Fedora development guest.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/fetch-deps.sh" buildroot
archive=$(awk '$1 == "buildroot" { sub(/^.*\//, "", $3); print $3 }' "$root/deps/sources.lock")
image=${ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}
out="$root/build/buildroot"
mkdir -p "$out"
docker run --rm --platform linux/arm64 \
    -v "$root/external/archives/$archive:/buildroot.tar.gz:ro" \
    -v "$root/guest/buildroot:/vfm:ro" -v "$out:/out" \
    -v vfm-buildroot-arm64:/work "$image" sh -euc '
    dnf -q -y install gcc gcc-c++ binutils make patch bc rsync wget tar unzip gzip bzip2 \
        perl file cpio findutils diffutils which sed git python3 xz >/dev/null
    if [ ! -f /work/"$1"/Makefile ]; then tar -xzf /buildroot.tar.gz -C /work; fi
    src=/work/"$1"
    obj=/work/"$1"-obj
    export FORCE_UNSAFE_CONFIGURE=1
    make -C "$src" O="$obj" BR2_DEFCONFIG=/vfm/vfm_minimal_defconfig defconfig
    make -C "$src" O="$obj"
    cp --sparse=always "$obj/images/rootfs.ext4" /out/minimal.img.part
    chown "$2:$3" /out/minimal.img.part
    mv /out/minimal.img.part /out/minimal.img
' sh "${archive%.tar.gz}" "$(id -u)" "$(id -g)"
du -h "$out/minimal.img"
