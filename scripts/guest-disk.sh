#!/bin/sh
# Resolve the default instance's disk and SSH key, or migrate an older layout.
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
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
legacy="$root/build/guest"

migration_needed() {
  printf 'Run scripts/guest-disk.sh --migrate to move the existing VM files.\n' >&2
  exit 1
}

case "${1:-}" in
  '') ;;
  --ssh-key) printf '%s\n' "$key"; exit ;;
  --require)
    if [ ! -f "$disk" ]; then
      if [ "$name" = default ] && { [ -f "$support/system.img" ] || [ -f "$legacy/system.img" ]; }; then
        migration_needed
      fi
      printf 'Missing %s. Create it with scripts/build-rootfs.sh.\n' "$disk" >&2
      exit 1
    fi
    ;;
  --new)
    if [ -e "$disk" ] || [ -L "$disk" ]; then
      printf 'Guest disk already exists at %s.\n' "$disk" >&2
      exit 1
    fi
    if [ "$name" = default ] && { [ -e "$support/system.img" ] || [ -L "$support/system.img" ] ||
       [ -e "$legacy/system.img" ] || [ -L "$legacy/system.img" ] ||
       [ -e "$legacy/dev_ssh_key" ] || [ -L "$legacy/dev_ssh_key" ] ||
       [ -e "$legacy/dev_ssh_key.pub" ] || [ -L "$legacy/dev_ssh_key.pub" ]; }; then
      migration_needed
    fi
    ;;
  --migrate)
    [ "$name" = default ] || { printf 'Only the default instance has older layouts.\n' >&2; exit 2; }
    python3 - "$support" "$legacy" "$disk" "$key" <<'PY'
from contextlib import nullcontext
import fcntl
import os
from pathlib import Path
import sys

support, legacy, disk, key = map(Path, sys.argv[1:])


def regular_file(path):
    if path.is_symlink() or (path.exists() and not path.is_file()):
        sys.exit(f"Expected a regular VM file at {path}")
    return path.is_file()


try:
    disk_sources = [p for p in (support / "system.img", legacy / "system.img") if regular_file(p)]
    moves = [
        (legacy / "dev_ssh_key", key),
        (legacy / "dev_ssh_key.pub", key.with_suffix(".pub")),
        *((source, disk) for source in disk_sources),
    ]
    moves = [(source, target) for source, target in moves if regular_file(source)]
    if not moves:
        if regular_file(disk) or regular_file(key):
            sys.exit(0)
        sys.exit("No existing VM files were found.")
    if len(disk_sources) == 2 and not disk_sources[0].samefile(disk_sources[1]):
        sys.exit("Found different disks in Application Support and the checkout. Choose which one to keep before migrating.")

    active_disk = disk_sources[0] if disk_sources else disk
    with (active_disk.open("rb") if regular_file(active_disk) else nullcontext()) as image:
        if image is not None:
            try:
                fcntl.flock(image, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                sys.exit("The guest disk is in use. Shut down the VM before moving it.")

        for source, target in moves:
            if regular_file(target) and not target.samefile(source):
                sys.exit(f"A different file already exists at {target}. The existing files were kept.")
            target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            if source.stat().st_dev != target.parent.stat().st_dev:
                sys.exit("Move the VM files from a checkout on the same volume as Application Support.")

        # Publish links before removing any old paths. A retry accepts links to the same inode.
        for source, target in moves:
            try:
                os.link(source, target)
            except FileExistsError:
                if not regular_file(target) or not target.samefile(source):
                    raise
        for source, _ in moves:
            source.unlink(missing_ok=True)
except OSError as error:
    sys.exit(f"Could not migrate the VM files: {error}")
PY
    ;;
  *) printf 'Usage: %s [--require | --new | --ssh-key | --migrate]\n' "$0" >&2; exit 2 ;;
esac
printf '%s\n' "$disk"
