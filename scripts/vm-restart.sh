#!/bin/sh
# Development: restart the desktop VM (e.g. after scripts/build-vmm.sh) without
# losing guest state: Steam is shut down cleanly, the guest powers off, and the
# VMM is started again with the same image once its ports are free.
#
#   scripts/vm-restart.sh [vfm-vmm args]   (log: build/logs/vm-desktop.log, VNC password inside)
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
disk=$("$root/scripts/guest-disk.sh" --require)
ssh="$root/scripts/guest-ssh.sh"
if pgrep -f "build/bin/vfm-vmm" >/dev/null; then
  "$root/scripts/guest-poweroff.sh" >/dev/null 2>&1 || true
  for i in $(seq 120); do pgrep -f "build/bin/vfm-vmm" >/dev/null || break; sleep 1; done
  if pgrep -f "build/bin/vfm-vmm" >/dev/null; then echo "vm-restart: the VM did not stop" >&2; exit 1; fi
fi
for i in $(seq 60); do lsof -nP -iTCP:5905 -iTCP:2222 -sTCP:LISTEN >/dev/null 2>&1 || break; sleep 1; done
cd "$root"
env ${VFMG_DEBUG:+VFMG_DEBUG=$VFMG_DEBUG} ${VFMG_TRACE:+VFMG_TRACE=$VFMG_TRACE} ${VFMG_STATS:+VFMG_STATS=$VFMG_STATS} nohup build/bin/vfm-vmm --kernel build/guest/Image --disk "$disk" --vnc --dev-ssh \
  --ssh-authorized-key "$("$root/scripts/guest-disk.sh" --ssh-key).pub" "$@" \
  > build/logs/vm-desktop.log 2>&1 &
for i in $(seq 120); do "$ssh" true >/dev/null 2>&1 && { echo "vm-restart: guest up"; exit 0; }; sleep 2; done
echo "vm-restart: the guest did not come up (see build/logs/vm-desktop.log)" >&2
exit 1
