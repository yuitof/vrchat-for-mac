#!/bin/sh
# Resolve the per-user guest disk or migrate it from an older checkout.
# SPDX-License-Identifier: MIT
set -eu
disk="$HOME/Library/Application Support/VRChat for Mac/system.img"
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
legacy="$root/build/guest/system.img"

case "${1:-}" in
  '') ;;
  --require)
    if [ ! -f "$disk" ]; then
      if [ -f "$legacy" ]; then
        printf 'Move the existing guest disk with scripts/guest-disk.sh --migrate.\n' >&2
      else
        printf 'Missing %s. Create it with scripts/build-rootfs.sh.\n' "$disk" >&2
      fi
      exit 1
    fi
    ;;
  --migrate)
    python3 - "$legacy" "$disk" <<'PY'
import fcntl
import os
from pathlib import Path
import sys

legacy, disk = map(Path, sys.argv[1:])
try:
    if legacy.is_symlink():
        sys.exit(f"The legacy disk is a symbolic link: {legacy}")
    if not legacy.is_file():
        if disk.is_file():
            sys.exit(0)
        sys.exit(f"No guest disk found at {legacy}")
    disk.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with legacy.open("rb") as image:
        try:
            fcntl.flock(image, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit("The guest disk is in use. Shut down the VM before moving it.")
        # Link first to preserve the sparse file and prevent overwriting an existing disk.
        # If interrupted between these operations, a retry recognizes the same inode.
        try:
            os.link(legacy, disk)
        except FileExistsError:
            if disk.is_symlink() or not disk.samefile(legacy):
                sys.exit(f"A different file already exists at {disk}. Both files were kept.")
        legacy.unlink()
except OSError as error:
    sys.exit(f"Could not migrate the guest disk: {error}")
PY
    ;;
  *) printf 'Usage: %s [--require | --migrate]\n' "$0" >&2; exit 2 ;;
esac
printf '%s\n' "$disk"
