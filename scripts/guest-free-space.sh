#!/bin/sh
# Print how many MiB the files in the running guest can still take. In the background, give the
# space of files deleted since the last time back to the Mac: Linux itself does so once a week.
#
#   guest-free-space.sh
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
exec "$root/scripts/guest-ssh.sh" '
  setsid -f sh -c "sync; sudo -n fstrim /" </dev/null >/dev/null 2>&1 || true
  set -- $(stat -f -c "%a %S" /)
  echo $(($1 * $2 >> 20))'
