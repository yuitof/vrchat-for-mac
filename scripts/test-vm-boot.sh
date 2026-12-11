#!/bin/sh
# Milestone M4 test: boot the guest with --selftest and check the results.
#
#   scripts/test-vm-boot.sh [extra vfm-vmm args]
#
# Uses an APFS clone of build/guest/system.img so the test never changes the
# real image. Prints the guest's VFM-SELFTEST lines; exits non-zero on failure.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
g="$root/build/guest"
log="$root/build/logs/test-vm-boot.log"
mkdir -p "$root/build/logs"
rm -f "$g/test-system.img"
cp -c "$g/system.img" "$g/test-system.img"
start=$(date +%s)
"$root/build/bin/vfm-vmm" --kernel "$g/Image" --disk "$g/test-system.img" --selftest "$@" \
  </dev/null >"$log" 2>&1 &
pid=$!
# watchdog: 300 s
( exec sleep 300 ) &
sleeper=$!
( wait_for() { while kill -0 "$sleeper" 2>/dev/null; do sleep 1; done; }; wait_for; kill "$pid" 2>/dev/null ) &
wait "$pid" || true
kill "$sleeper" 2>/dev/null || true
end=$(date +%s)
rm -f "$g/test-system.img"
grep -a "VFM-SELFTEST\|vfm-vmm:" "$log" || true
echo "wall time: $((end - start)) s (VM start to power-off)"
grep -aq "VFM-SELFTEST RESULT PASS" "$log"
