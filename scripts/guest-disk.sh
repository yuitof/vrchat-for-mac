#!/bin/sh
# Print where an instance's guest disk or SSH key is.
#
#   scripts/guest-disk.sh [--require | --new | --ssh-key]
#
# --require fails without a disk there, and --new fails with one.
# SPDX-License-Identifier: MIT
set -eu
support="$HOME/Library/Application Support/VRChat for Mac"
# VFM_INSTANCE selects another instance, e.g. a disposable first-run guest.
# The launcher sets it to the guest disk chosen in Settings.
name=${VFM_INSTANCE:-default}
case "$name" in
  ''|*[!a-z0-9-]*) printf 'Invalid VFM_INSTANCE: %s\n' "$name" >&2; exit 2 ;;
esac
instance="$support/Instances/$name"
disk="$instance/system.img"
key="$instance/ssh/id_ed25519"

case "${1:-}" in
  '') ;;
  --ssh-key) printf '%s\n' "$key"; exit ;;
  --require)
    if [ ! -f "$disk" ]; then
      printf 'Missing %s. Create it with scripts/build-rootfs.sh.\n' "$disk" >&2
      exit 1
    fi
    ;;
  --new)
    if [ -e "$disk" ] || [ -L "$disk" ]; then
      printf 'Guest disk already exists at %s.\n' "$disk" >&2
      exit 1
    fi
    ;;
  *) printf 'Usage: %s [--require | --new | --ssh-key]\n' "$0" >&2; exit 2 ;;
esac
printf '%s\n' "$disk"
