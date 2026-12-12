#!/bin/sh
# Development: copy DXMT's PE DLLs and the guest winemetal.so into the running
# VM (over the dev SSH forward) and (re)create the proton-dxmt compatibility
# tool. Images built by build-rootfs.sh carry the same files in /usr/share/vfm/dxmt.
#
#   scripts/guest-install-dxmt.sh
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ssh="$root/scripts/guest-ssh.sh"
pe="$root/build/dxmt-pe/x86_64-windows"
so="$root/build/guest-client/x86_64/winemetal.so"
[ -f "$pe/d3d11.dll" ] || "$root/scripts/build-dxmt-pe.sh"
[ -f "$so" ] || "$root/gpu/client/guest/build.sh"
"$ssh" 'mkdir -p ~/.local/share/vfm/dxmt'
for f in "$pe/d3d11.dll" "$pe/dxgi.dll" "$pe/d3d10core.dll" "$pe/winemetal.dll" "$so"; do
  "$ssh" "cat > ~/.local/share/vfm/dxmt/$(basename "$f")" < "$f"
done
f="$root/guest/rootfs/overlay/usr/libexec/vfm/install-proton-dxmt"
"$ssh" 'cat > /tmp/install-proton-dxmt && sudo -n install -m 755 /tmp/install-proton-dxmt /usr/libexec/vfm/install-proton-dxmt' < "$f"
"$ssh" '/usr/libexec/vfm/install-proton-dxmt ~/.local/share/vfm/dxmt'
