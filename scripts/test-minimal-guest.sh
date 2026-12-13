#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$root/build/buildroot"
log="$out/boot.log"
disk=$(mktemp "$out/boot-disk.XXXXXXXX")
pid=
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    rm "$disk"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cp -c "$out/minimal.img" "$disk"

"$root/build/bin/vfm-vmm" --kernel "$root/build/guest/Image" --disk "$disk" \
    --cpus 2 --ram-mib 512 --no-net --no-gpu --no-snd \
    --cmdline 'init=/sbin/init vfm.buildroot_probe' </dev/null >"$log" 2>&1 &
pid=$!
for i in $(seq 60); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
done
if kill -0 "$pid" 2>/dev/null; then
    cat "$log" >&2
    exit 1
fi
wait "$pid"
pid=
grep -a 'VFM-MINIMAL' "$log"
grep -aq 'VFM-MINIMAL boot PASS' "$log"
