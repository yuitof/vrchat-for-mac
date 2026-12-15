#!/bin/sh
# Milestone M4 test: boot the guest with --selftest and check the results.
#
#   scripts/test-vm-boot.sh [extra vfm-vmm args]
#
# Uses an APFS clone of the Application Support disk so the test never changes the
# real image. Prints the guest's VFM-SELFTEST lines; exits non-zero on failure.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
g="$root/build/guest"
disk=$("$root/scripts/guest-disk.sh" --require)
log="$root/build/logs/test-vm-boot.log"
mkdir -p "$root/build/logs"
scratch=$(mktemp -d "${disk%/*}/.boot-test.XXXXXX")
pid=
sleeper=
cleanup() {
  [ -z "$sleeper" ] || kill "$sleeper" 2>/dev/null || true
  if [ -n "$pid" ]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cp -c "$disk" "$scratch/test-system.img"
start=$(date +%s)
"$root/build/bin/vfm-vmm" --kernel "$g/Image" --disk "$scratch/test-system.img" --selftest "$@" \
  </dev/null >"$log" 2>&1 &
pid=$!
# watchdog: 300 s
( exec sleep 300 ) &
sleeper=$!
( wait_for() { while kill -0 "$sleeper" 2>/dev/null; do sleep 1; done; }; wait_for; kill "$pid" 2>/dev/null ) &
wait "$pid" || true
pid=
kill "$sleeper" 2>/dev/null || true
sleeper=
end=$(date +%s)
grep -a "VFM-SELFTEST\|vfm-vmm:" "$log" || true
echo "wall time: $((end - start)) s (VM start to power-off)"
grep -aq "VFM-SELFTEST RESULT PASS" "$log"
