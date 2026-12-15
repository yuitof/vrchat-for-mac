#!/bin/sh
# Development: run a command in the running guest as user vfm (vfm-vmm --dev-ssh).
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
key=$("$root/scripts/guest-disk.sh" --ssh-key)
exec ssh -q -i "$key" -p 2222 -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 vfm@127.0.0.1 "$@"
