#!/bin/sh
# SPDX-License-Identifier: MIT
# Mount the explicit directory provided to vfm-vmm --share.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
exec "$root/scripts/guest-ssh.sh" '
  set -e
  path=/mnt/vfm-share
  if findmnt -n -M "$path" -t virtiofs -S vfm-share >/dev/null; then exit 0; fi
  sudo -n install -d -m 755 "$path"
  sudo -n mount -t virtiofs -o nodev,nosuid vfm-share "$path"
'
