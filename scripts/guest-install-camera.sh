#!/bin/sh
# Install the camera's relay, the Windows camera and what starts them in a running guest over dev SSH.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$root/build/guest"
overlay="$root/guest/rootfs/overlay"
for source in "$root"/guest/camera/*; do
    if [ ! -x "$out/vfm-camera" ] || [ ! -f "$out/vfm-webcam.dll" ] ||
       [ "$source" -nt "$out/vfm-camera" ] || [ "$source" -nt "$out/vfm-webcam.dll" ]; then
        "$root/guest/camera/build.sh"
        break
    fi
done
COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C "$out" vfm-camera vfm-webcam.dll \
    -C "$overlay/etc/systemd/system" vfm-camera.service \
    -C "$overlay/usr/libexec/vfm" install-proton-dxmt vfm-proton |
"$root/scripts/guest-ssh.sh" "sh -eu -c '
    stage=\$(mktemp -d /tmp/vfm-camera.XXXXXX)
    trap \"rm -rf -- \\\"\$stage\\\"\" EXIT
    tar -xf - -C \"\$stage\"
    cd \"\$stage\"
    sudo -n systemctl stop vfm-camera.service
    sudo -n install -m644 vfm-camera.service /etc/systemd/system/
    sudo -n install -m755 vfm-camera install-proton-dxmt vfm-proton /usr/libexec/vfm/
    sudo -n install -Dm644 vfm-webcam.dll /usr/share/vfm/camera/vfm-webcam.dll
    sudo -n systemctl daemon-reload
    sudo -n systemctl enable vfm-camera.service
    sudo -n systemctl start vfm-camera.service
    if /usr/libexec/vfm/steam-startup proton-installed; then /usr/libexec/vfm/install-proton-dxmt; fi
    # The kernel cannot unload the driver of earlier versions, and Wine lists its cameras as well.
    ! grep -qs ^v4l2loopback /proc/modules || echo \"Restart the virtual machine to remove the earlier cameras.\"
'"
