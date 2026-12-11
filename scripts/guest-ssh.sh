#!/bin/sh
# Development: run a command in the running guest as user vfm (vfm-vmm --dev-ssh).
# SPDX-License-Identifier: MIT
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
exec ssh -q -i "$root/build/guest/dev_ssh_key" -p 2222 -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 vfm@127.0.0.1 "$@"
