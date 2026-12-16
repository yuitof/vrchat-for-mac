#!/bin/sh
# Build the baseline guest root file system (Fedora aarch64, ADR-0006) as a
# sparse ext4 image.
#
#   scripts/build-rootfs.sh [size]     -> Application Support guest disk (default 64G, sparse)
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
disk=$("$root/scripts/guest-disk.sh" --new)
key=$("$root/scripts/guest-disk.sh" --ssh-key)
disk_dir=${disk%/*}
mkdir -p -m 700 "$disk_dir"
stage=$(mktemp -d "$disk_dir/.rootfs-build.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 1' HUP INT TERM
if [ ! -e "${key%/*}" ] && [ ! -L "${key%/*}" ]; then
  mkdir -m 700 "$stage/ssh"
  ssh-keygen -q -t ed25519 -N '' -f "$stage/ssh/id_ed25519"
  # Publish the key pair together before any builder reads the public key.
  mv -n "$stage/ssh" "$disk_dir/"
fi
if [ ! -f "$key" ] || [ ! -f "$key.pub" ]; then
  printf 'The default instance needs a matching SSH key pair at %s and %s.pub.\n' "$key" "$key" >&2
  exit 1
fi
mkdir "$stage/disk"
# Stage the GPU path for the image when it has been built (scripts/build-dxmt-pe.sh,
# gpu/client/guest/build.sh).
if [ -f "$root/build/dxmt-pe/x86_64-windows/d3d11.dll" ] && [ -f "$root/build/guest-client/x86_64/winemetal.so" ]; then
  mkdir -p "$out/dxmt"
  cp "$root"/build/dxmt-pe/x86_64-windows/*.dll "$root/build/guest-client/x86_64/winemetal.so" "$out/dxmt/"
  [ -f "$root/build/airconv-helper/linux-aarch64/vfm-airconv" ] || "$root/guest/airconv-helper/build.sh"
  cp "$root/build/airconv-helper/linux-aarch64/vfm-airconv" "$out/dxmt/"
fi
mkdir -p "$out"
wine_audio="$root/build/wine-audio"
if [ ! -f "$wine_audio/proton-version" ] || [ ! -f "$wine_audio/mmdevapi.dll" ] || [ ! -f "$wine_audio/winepulse.so" ] ||
   [ "$root/patches/wine/0001-vfm-audio-hotplug.patch" -nt "$wine_audio/proton-version" ]; then
  "$root/scripts/build-wine-audio.sh"
fi
# fedora:45 (aarch64), pinned by digest
image=${ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}

docker run --rm --platform linux/arm64 \
  -v "$root/guest:/in:ro" \
  -v "$out:/out:ro" -v "$stage/disk:/disk" -v "$wine_audio:/wine-audio:ro" \
  -e SIZE="$size" \
  -e DEV_KEY="$(cat "$key.pub")" \
  "$image" sh -euc '
    dnf -q -y install e2fsprogs gcc glibc-devel pkgconf-pkg-config pipewire-devel >/dev/null
    R=/rootfs
    dnf -q -y --installroot=$R --releasever=45 --use-host-config \
      --setopt=install_weak_deps=False install \
      fedora-release systemd systemd-udev util-linux procps-ng iproute \
      bash coreutils findutils grep sed gawk tar gzip xz less vim-minimal \
      ca-certificates curl python3 e2fsprogs dnf5 glibc-langpack-en kmod \
      passwd shadow-utils sudo which file unzip lsof strace dbus-daemon dbus-tools systemd-networkd \
      >/dev/null
    # Development desktop for the Steam spike (docs/research/steam-arm64.md):
    # X server with built-in VNC, a minimal window manager, software GL
    # (diagnostic only; the product path is vfm-gpu), and the libraries the
    # ARM64 Steam client and its web helper load.
    dnf -q -y --installroot=$R --releasever=45 --use-host-config \
      --setopt=install_weak_deps=False install \
      tigervnc-server-minimal openbox xterm xorg-x11-xauth xdpyinfo \
      mesa-dri-drivers mesa-libGL mesa-libEGL libglvnd-glx \
      gtk2 gtk3 libvpx SDL2 openal-soft alsa-lib pulseaudio-libs nss nspr libXScrnSaver \
      libXtst libXrandr libXfixes libXcomposite libXdamage libXi libxkbcommon libdrm \
      dejavu-sans-fonts liberation-sans-fonts xdg-utils zenity openssh-server ImageMagick xdotool alsa-utils pipewire pipewire-pulseaudio wireplumber ibus-libs NetworkManager-libnm libvdpau bzip2-libs \
      >/dev/null
    cp -a /in/rootfs/overlay/. $R/
    gcc -std=gnu11 -O2 -Wall -Wextra /in/audio/vfm-audio.c -o $R/usr/libexec/vfm/vfm-audio \
      $(pkg-config --cflags --libs libpipewire-0.3)
    install -d $R/usr/share/vfm/wine-audio
    install -m 644 /wine-audio/mmdevapi.dll /wine-audio/winepulse.so /wine-audio/proton-version $R/usr/share/vfm/wine-audio/
    # Steam FEX tool support (docs/research/steam-arm64.md): the x86-64 sysroot at the
    # SteamOS path, and the Linux-fidelity FEX build (ADR-0013), when built
    if [ -f /out/fex-mesa.tar ]; then
      mkdir -p $R/usr/share/guestos/fex-mesa
      tar -C $R/usr/share/guestos/fex-mesa -xf /out/fex-mesa.tar
    fi
    if [ -f /out/fex-eac.tar ]; then
      install -D -m 644 /out/fex-eac.tar $R/usr/share/vfm/fex-eac.tar
    fi
    # GPU path (M10-M12), when built: DXMT PE DLLs + guest winemetal.so (staged in
    # build/guest/dxmt by the host side of this script) and the input agent
    if [ -d /out/dxmt ]; then
      mkdir -p $R/usr/share/vfm/dxmt
      cp /out/dxmt/* $R/usr/share/vfm/dxmt/
    fi
    if [ -f /out/vfm-input-agent ]; then
      install -m 755 /out/vfm-input-agent $R/usr/libexec/vfm/vfm-input-agent
    fi
    gcc -O2 -Wall -Wextra -pthread -o $R/usr/libexec/vfm/tso-litmus /in/rootfs/tests/tso-litmus.c
    # empty root password is not used: console autologin only (development baseline)
    sed -i "s/^root:[^:]*:/root:*:/" $R/etc/shadow
    ln -sf ../usr/share/zoneinfo/UTC $R/etc/localtime
    # The bundled libavformat of Steam asks for the Debian soname of libbz2
    ln -sf libbz2.so.1 $R/usr/lib64/libbz2.so.1.0
    chroot $R useradd -m -u 1000 -G wheel,audio -s /bin/bash vfm
    chroot $R passwd -l vfm >/dev/null
    echo "vfm ALL=(ALL) NOPASSWD: ALL" > $R/etc/sudoers.d/vfm
    if [ -n "$DEV_KEY" ]; then   # only the instance public key goes into the guest
      install -d -m 700 -o 1000 -g 1000 $R/home/vfm/.ssh
      echo "$DEV_KEY" > $R/home/vfm/.ssh/authorized_keys
      chown 1000:1000 $R/home/vfm/.ssh/authorized_keys; chmod 600 $R/home/vfm/.ssh/authorized_keys
      chroot $R systemctl enable sshd.service >/dev/null 2>&1
    fi
    chroot $R systemctl enable systemd-networkd.service vfm-dns.service vfm-selftest.service vfm-desktop.service vfm-zram.service vfm-cache-trim.service >/dev/null 2>&1
    chroot $R systemctl mask systemd-firstboot.service >/dev/null 2>&1 || true
    dnf -q --installroot=$R clean all >/dev/null
    chown -R 1000:1000 $R/home/vfm
    umask 077
    truncate -s "$SIZE" /disk/system.img
    mkfs.ext4 -q -F -L vfm-root -d $R /disk/system.img
    du -sh $R | cut -f1 > /disk/rootfs.size
  '
# Publish the finished image without replacing a disk created by another invocation.
# Docker Desktop's file sharing can keep the file it wrote open, and the launcher
# refuses a disk that any process has open, so publish an APFS clone (a new file
# with the same blocks) instead of the written file itself.
cp -c "$stage/disk/system.img" "$stage/system.img"
ln -h "$stage/system.img" "$disk_dir/"
mv "$stage/disk/rootfs.size" "$out/rootfs.size"
echo "rootfs: $disk (logical $(du -h -A "$disk" 2>/dev/null | cut -f1 || echo "$size"), allocated $(du -h "$disk" | cut -f1), tree $(cat "$out/rootfs.size"))"
