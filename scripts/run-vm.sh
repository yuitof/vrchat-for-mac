#!/bin/sh
# Boot the guest interactively: root shell on this terminal (development baseline).
#
#   scripts/run-vm.sh [vfm-vmm args, e.g. --cpus 4 --ram-mib 8192]
#
# Power off from inside the guest with `poweroff`.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
g="$root/build/guest"
for f in "$root/build/bin/vfm-vmm" "$g/Image" "$g/system.img"; do
  [ -e "$f" ] || { echo "missing $f; run scripts/build-vmm.sh, build-kernel.sh, build-rootfs.sh" >&2; exit 1; }
done
exec "$root/build/bin/vfm-vmm" --kernel "$g/Image" --disk "$g/system.img" "$@"
