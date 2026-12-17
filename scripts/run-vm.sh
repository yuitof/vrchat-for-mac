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
disk=$("$root/scripts/guest-disk.sh" --require)
for f in "$root/build/bin/vfm-vmm" "$g/Image"; do
  [ -e "$f" ] || { echo "missing $f; run scripts/build-vmm.sh and build-kernel.sh" >&2; exit 1; }
done
# Prebuilt disks carry no SSH key; the guest authorizes the instance key at boot.
exec "$root/build/bin/vfm-vmm" --kernel "$g/Image" --disk "$disk" \
  --ssh-authorized-key "$("$root/scripts/guest-disk.sh" --ssh-key).pub" "$@"
