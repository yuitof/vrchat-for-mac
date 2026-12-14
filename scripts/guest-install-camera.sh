#!/bin/sh
# Install the optional webcam service over dev SSH using the matching kernel build.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$root/build/guest"
overlay="$root/guest/rootfs/overlay"
ssh="$root/scripts/guest-ssh.sh"
if [ ! -s "$out/camera-modules/v4l2loopback.ko" ] || [ ! -s "$out/kernel.release" ]; then
    echo "Build the webcam kernel and module with scripts/build-kernel.sh first." >&2
    exit 1
fi
if [ ! -x "$out/vfm-camera" ] || [ "$root/guest/camera/vfm-camera.c" -nt "$out/vfm-camera" ]; then
    "$root/guest/camera/build.sh"
fi
wine="$root/build/wine-camera"
if [ ! -s "$wine/qcap.dll" ] || [ ! -s "$wine/proton-version" ] ||
   [ "$root/patches/wine/0002-qcap-smart-tee-preview.patch" -nt "$wine/proton-version" ]; then
    "$root/scripts/build-wine-audio.sh" --camera
fi
release=$(cat "$out/kernel.release")
case "$release" in
    ''|*[!a-zA-Z0-9._+-]*) echo "Invalid kernel release: $release" >&2; exit 1 ;;
esac
COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C "$out/camera-modules" v4l2loopback.ko modules.builtin modules.builtin.modinfo modules.order \
    -C "$wine" qcap.dll proton-version \
    -C "$out" vfm-camera -C "$overlay" etc/udev/rules.d/70-vfm-camera.rules \
    etc/systemd/system/vfm-camera.service usr/libexec/vfm/install-proton-dxmt |
"$ssh" "sh -eu -c '
    stage=\$(mktemp -d /tmp/vfm-camera.XXXXXX)
    trap \"rm -rf -- \\\"\$stage\\\"\" EXIT
    tar -xf - -C \"\$stage\"
    cd \"\$stage\"
    sudo -n install -Dm644 v4l2loopback.ko /lib/modules/$release/extra/v4l2loopback.ko
    sudo -n install -m644 modules.builtin modules.builtin.modinfo modules.order /lib/modules/$release/
    sudo -n install -Dm644 etc/udev/rules.d/70-vfm-camera.rules /etc/udev/rules.d/70-vfm-camera.rules
    sudo -n install -m644 etc/systemd/system/vfm-camera.service /etc/systemd/system/vfm-camera.service
    sudo -n install -m755 vfm-camera /usr/libexec/vfm/vfm-camera
    sudo -n install -m755 usr/libexec/vfm/install-proton-dxmt /usr/libexec/vfm/install-proton-dxmt
    sudo -n install -d /usr/share/vfm/wine-camera
    sudo -n install -m644 qcap.dll proton-version /usr/share/vfm/wine-camera/
    sudo -n depmod -a $release
    sudo -n udevadm control --reload
    sudo -n systemctl daemon-reload
    sudo -n systemctl enable vfm-camera.service
'"
