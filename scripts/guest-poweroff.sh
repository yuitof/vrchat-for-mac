#!/bin/sh
# Shut down an existing development guest through its authenticated SSH forward.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/guest-ssh.sh" '
  R=$HOME/.local/share/Steam
  if pgrep -f "[s]teamrtarm64/steam" >/dev/null; then
    LD_LIBRARY_PATH=$R/steamrtarm64 timeout 20 "$R/steamrtarm64/steam" -shutdown >/dev/null 2>&1 || true
    for i in $(seq 40); do pgrep -f "[s]teamrtarm64/steam" >/dev/null || break; sleep 1; done
  fi
  sync
  sudo -n systemctl --no-block poweroff
'
