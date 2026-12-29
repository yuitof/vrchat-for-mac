#!/bin/sh
# Build the baseline guest root file system (Fedora aarch64, ADR-0006) as a
# sparse ext4 image.
#
#   scripts/build-rootfs.sh [size]     -> Application Support guest disk (default 64 GB, sparse)
#   scripts/build-rootfs.sh --image FILE [size]
#                                      -> a prebuilt image for any Mac (default 4G): no SSH key
#                                         (vfm-ssh-key.service reads it from the kernel command
#                                         line), and the root file system grows at first boot
#
# Both write build/guest/packages.tsv (name, version, license and source RPM of each package).
#
# Runs in a Fedora 45 container. The tree is assembled inside the container
# (case-sensitive) and written into the image with mkfs.ext4 -d, so nothing is
# unpacked onto the case-insensitive macOS file system.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output=
if [ "${1:-}" = --image ]; then
  [ "$#" -ge 2 ] || { echo "usage: $0 [size] | --image FILE [size]" >&2; exit 2; }
  output=$2
  size=${3:-4G}
else
  # 64 GB as macOS counts them, like a disk from install.sh.
  size=${1:-61036M}
fi
out="$root/build/guest"
mkdir -p "$out"
dev_key=
if [ -n "$output" ]; then
  stage=$(mktemp -d "$root/build/.rootfs-build.XXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  trap 'exit 1' HUP INT TERM
else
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
  dev_key=$(cat "$key.pub")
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
   [ "$root/patches/wine/0001-vfm-audio-hotplug.patch" -nt "$wine_audio/proton-version" ] ||
   [ "$root/patches/wine/0003-valve-audio-20261221.patch" -nt "$wine_audio/proton-version" ]; then
  "$root/scripts/build-wine-audio.sh"
fi
# The Mac's cameras (docs/camera.md): the driver for the kernel that the app carries, and Wine's capture filter.
camera_modules="$out/camera-modules"
if [ ! -s "$camera_modules/v4l2loopback.ko" ] || [ ! -s "$out/kernel.release" ]; then
  echo "The webcam driver is missing. Run scripts/build-kernel.sh first." >&2
  exit 1
fi
kernel_release=$(cat "$out/kernel.release")
case "$kernel_release" in
  *[!a-zA-Z0-9._+-]*) echo "Invalid kernel release: $kernel_release" >&2; exit 1 ;;
esac
wine_camera="$root/build/wine-camera"
if [ ! -f "$wine_camera/proton-version" ] || [ ! -f "$wine_camera/qcap.dll" ] ||
   [ "$root/patches/wine/0002-qcap-smart-tee-preview.patch" -nt "$wine_camera/proton-version" ]; then
  "$root/scripts/build-wine-audio.sh" --camera
fi
"$root/scripts/fetch-deps.sh" v4l2loopback >/dev/null
# Keep the builder release aligned with --releasever below.
image=${ROOTFS_BUILDER_IMAGE:-fedora:45}

docker run --rm --platform linux/arm64 \
  -v "$root/guest:/in:ro" \
  -v "$out:/out:ro" -v "$stage/disk:/disk" -v "$wine_audio:/wine-audio:ro" \
  -v "$wine_camera:/wine-camera:ro" -v "$root/external/v4l2loopback:/v4l2loopback:ro" -e KERNEL_RELEASE="$kernel_release" \
  -e SIZE="$size" \
  -e DEV_KEY="$dev_key" -e OWNER="$(id -u):$(id -g)" \
  "$image" sh -euc '
    dnf -q -y install e2fsprogs gcc glibc-devel pkgconf-pkg-config pipewire-devel ucrt64-gcc >/dev/null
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
    gcc -std=gnu11 -O2 -Wall -Wextra /in/audio/vfm-pulse-filter.c -o $R/usr/libexec/vfm/vfm-pulse-filter
    install -d $R/usr/share/vfm/wine-audio
    install -m 644 /wine-audio/mmdevapi.dll /wine-audio/winepulse.so /wine-audio/proton-version $R/usr/share/vfm/wine-audio/
    # Discord Rich Presence (docs/discord.md): the guest relay and the pipe bridge that
    # install-proton-dxmt puts in the game'"'"'s compatibility tool
    gcc -std=gnu11 -O2 -Wall -Wextra -pthread /in/discord/vfm-discord.c -o $R/usr/libexec/vfm/vfm-discord
    install -d $R/usr/share/vfm/discord
    x86_64-w64-mingw32ucrt-gcc -std=gnu11 -O2 -Wall -Wextra -mwindows -s /in/discord/vfm-discord-bridge.c \
      -o $R/usr/share/vfm/discord/vfm-discord-bridge.exe -lws2_32
    # The cameras of the Mac (docs/camera.md): the receiver, its driver and the capture filter that
    # install-proton-dxmt puts in the compatibility tool
    gcc -std=gnu11 -O2 -Wall -Wextra -Werror -I/v4l2loopback /in/camera/vfm-camera.c -o $R/usr/libexec/vfm/vfm-camera
    modules=$R/usr/lib/modules/$KERNEL_RELEASE
    install -Dm 644 /out/camera-modules/v4l2loopback.ko $modules/extra/v4l2loopback.ko
    install -m 644 /out/camera-modules/modules.builtin /out/camera-modules/modules.builtin.modinfo \
      /out/camera-modules/modules.order $modules/
    chroot $R depmod -a $KERNEL_RELEASE
    chroot $R modinfo -k $KERNEL_RELEASE v4l2loopback >/dev/null
    install -d $R/usr/share/vfm/wine-camera
    install -m 644 /wine-camera/qcap.dll /wine-camera/proton-version $R/usr/share/vfm/wine-camera/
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
    fi
    units="systemd-networkd.service sshd.service vfm-ssh-key.service vfm-dns.service vfm-selftest.service vfm-desktop.service vfm-zram.service vfm-cache-trim.service vfm-camera.service"
    chroot $R systemctl enable $units >/dev/null 2>&1
    # A prebuilt image boots first with an uninitialized machine ID, and systemd then applies the
    # preset policy to every unit. The Fedora presets would disable these, the network included.
    install -d $R/etc/systemd/system-preset
    { echo "# VRChat for Mac services (scripts/build-rootfs.sh)"
      for unit in $units systemd-networkd.socket; do echo "enable $unit"; done
    } > $R/etc/systemd/system-preset/10-vfm.preset
    chroot $R systemctl mask systemd-firstboot.service >/dev/null 2>&1 || true
    dnf -q --installroot=$R clean all >/dev/null
    # Steam installs Steam, VRChat and EAC on the user'"'"'s disk. None may ship in an image.
    proprietary=$(find $R \( -ipath "*steamapps*" -o -iname "*easyanticheat*" -o -iname "vrchat*.exe" -o -iname "steam.sh" \) -print | head -5)
    if [ -n "$proprietary" ]; then echo "proprietary files in the image: $proprietary" >&2; exit 1; fi
    chown -R 1000:1000 $R/home/vfm
    # Nothing that must differ between machines: systemd creates the machine ID, sshd-keygen
    # the host keys and systemd-random-seed the seed at first boot.
    printf "uninitialized\n" > $R/etc/machine-id
    rm -f $R/etc/ssh/ssh_host_* $R/var/lib/systemd/random-seed $R/var/log/dnf5.log*
    # What update-system copies to an existing disk (the overlay and our directories) and the
    # services it enables.
    install -d $R/usr/share/vfm
    rpm --root $R -qa --qf "%{NAME}\n" | grep -v "^gpg-pubkey$" | sort -u > $R/usr/share/vfm/packages
    { (cd /in/rootfs/overlay && find . \( -type f -o -type l \) | sed "s|^\./||")
      (cd $R && find usr/share/vfm usr/libexec/vfm usr/share/guestos usr/lib/modules/$KERNEL_RELEASE \( -type f -o -type l \) 2>/dev/null)
      echo usr/share/vfm/system-files; echo usr/share/vfm/enabled-units
    } | sort -u > $R/usr/share/vfm/system-files
    echo $units > $R/usr/share/vfm/enabled-units
    rpm --root $R -qa --qf "%{NAME}\t%{VERSION}-%{RELEASE}.%{ARCH}\t%{LICENSE}\t%{SOURCERPM}\n" | sort > /disk/packages.tsv
    umask 077
    truncate -s "$SIZE" /disk/system.img
    mkfs.ext4 -q -F -L vfm-root -d $R /disk/system.img
    du -sh $R | cut -f1 > /disk/rootfs.size
    chown "$OWNER" /disk/system.img /disk/packages.tsv /disk/rootfs.size
  '
mv "$stage/disk/rootfs.size" "$out/rootfs.size"
mv "$stage/disk/packages.tsv" "$out/packages.tsv"
if [ -n "$output" ]; then
  mv "$stage/disk/system.img" "$output"
  echo "rootfs: $output ($size, tree $(cat "$out/rootfs.size"))"
  exit 0
fi
# Publish the finished image without replacing a disk created by another invocation.
# Docker Desktop's file sharing can keep the file it wrote open, and the launcher
# refuses a disk that any process has open, so publish an APFS clone (a new file
# with the same blocks) instead of the written file itself.
cp -c "$stage/disk/system.img" "$stage/system.img"
ln -h "$stage/system.img" "$disk_dir/"
echo "rootfs: $disk (logical $(du -h -A "$disk" 2>/dev/null | cut -f1 || echo "$size"), allocated $(du -h "$disk" | cut -f1), tree $(cat "$out/rootfs.size"))"
