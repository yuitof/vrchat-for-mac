#!/bin/sh
# Let the guest's files take up to CAPACITY GiB of its disk. A larger disk (vfm-vmm
# --disk-capacity-gib) gets a larger file system. ext4 cannot shrink while it is mounted, so for a
# smaller capacity a file takes the rest: its blocks are reserved and never written, so they use no
# space on the Mac, and the file can give them back at any time. No data is moved.
#
#   guest-set-capacity.sh CAPACITY
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
case "${1:-}" in
  ''|0*|*[!0-9]*|???????*) printf 'Usage: %s CAPACITY_GIB\n' "$0" >&2; exit 2 ;;
esac
exec "$root/scripts/guest-ssh.sh" "sudo -n sh -s -- $1" <<'GUEST'
set -eu
wanted=$(($1 << 30))
# Linux and Steam need some space to run, whatever the capacity is.
least=$((2 << 30))
file=/var/lib/vfm/capacity-reserve
/usr/sbin/resize2fs "$(findmnt -n -o SOURCE /)"
reserved=0
[ ! -f "$file" ] || reserved=$(($(stat -c '%b * %B' "$file")))
set -- $(stat -f -c '%b %f %a %S' /)
used=$((($1 - $2) * $4 - reserved))
free=$(($3 * $4))
left=$((wanted - used))
[ "$left" -ge "$least" ] || left=$least
# What the file has to take so that LEFT stays free.
size=$(((reserved + free - left) >> 20 << 20))
change=$((size - reserved))
if [ "$size" -le 0 ]; then
  rm -f "$file"
elif [ "$change" -lt -$((64 << 20)) ]; then
  truncate -s "$size" "$file"
elif [ "$change" -gt $((64 << 20)) ]; then
  # Blocks of deleted files go back to the Mac first, once the deletion is on the disk. In the file
  # they would not.
  sync
  fstrim / || true
  mkdir -p "${file%/*}"
  (umask 077 && fallocate -l "$size" "$file")
fi
GUEST
