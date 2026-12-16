#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
exec "$root/scripts/guest-ssh.sh" '
  set -eu
  path=/mnt/vfm-screenshots
  if ! findmnt -n -M "$path" -t virtiofs -S vfm-screenshots >/dev/null; then
    sudo -n mkdir -p "$path"
    sudo -n mount -t virtiofs -o nodev,nosuid,noexec vfm-screenshots "$path"
  fi
  test -w "$path"
  if ! systemctl is-active --quiet vfm-screenshots.service; then
    exporter=$(cat)
    sudo -n systemd-run --quiet --collect --unit=vfm-screenshots --service-type=exec \
      --uid="$(id -u)" --property=Restart=on-failure --property=UMask=0077 \
      /usr/bin/python3 -c "$exporter" "$HOME" "$path"
  fi
' < "$root/scripts/guest-export-screenshots.py"
