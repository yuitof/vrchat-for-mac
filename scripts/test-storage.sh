#!/bin/sh
# M14: boot a disposable root disk and compare virtio-blk with virtio-fs.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
vmm=${VFM_STORAGE_VMM:-"$root/build/bin/vfm-vmm"}
image=${ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}
mkdir -p "$root/build/logs"
scratch=$(mktemp -d "$root/build/storage.XXXXXXXX")
share=
pid=
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    python3 -c 'import shutil,sys
for path in filter(None, sys.argv[1:]):
    shutil.rmtree(path)' "$share" "$scratch"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
share=$(mktemp -d "${VFM_STORAGE_SHARE_ROOT:-$scratch}/vfm-share.XXXXXXXX")
log="$root/build/logs/storage.log"

cat > "$scratch/init" <<'GUEST'
#!/bin/sh
set -eu
mount -t proc proc /proc
trap 'sync; echo o > /proc/sysrq-trigger' EXIT
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mount -o remount,rw /
mkdir -p /blk /share
mount -t virtiofs -o nodev,nosuid vfm-share /share
python3 /storage.py /blk /share

# Write fresh ext4 blocks and let the host measure their allocation.
dd if=/dev/urandom of=/blk/trim-data bs=1M count=192 conv=fsync status=none
echo 'VFM-STORAGE trim allocated'
for attempt in $(seq 30); do
    [ ! -e /share/measure ] || break
    sleep 1
done
test -e /share/measure
rm /blk/trim-data
sync
fstrim -v /
sync
echo 'VFM-STORAGE trim done'
GUEST

docker run --rm --platform linux/arm64 \
    -v "$scratch:/out" -v "$root/guest/rootfs/tests:/tests:ro" "$image" sh -euc '
    dnf -q -y install e2fsprogs python3 util-linux >/dev/null
    install -m 755 /out/init /vfm-storage-init
    install -m 644 /tests/storage.py /storage.py
    mkdir -p /image/dev /image/proc /image/sys /image/tmp
    mknod /image/dev/console c 5 1
    chmod 1777 /image/tmp
    cp -a /bin /etc /lib /lib64 /usr /image/
    cp /vfm-storage-init /storage.py /image/
    truncate -s 3G /out/test.img
    mkfs.ext4 -q -F -d /image /out/test.img
'

"$vmm" --kernel "$root/build/guest/Image" --disk "$scratch/test.img" \
    --cpus 2 --ram-mib 1536 --no-net --no-gpu --no-snd --share "$share" \
    --cmdline 'init=/vfm-storage-init' </dev/null >"$log" 2>&1 &
pid=$!
await_log() {
    for attempt in $(seq 60); do
        if grep -aq "$1" "$log"; then return 0; fi
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    cat "$log" >&2
    return 1
}
await_log 'VFM-STORAGE trim allocated'
before=$(du -k "$scratch/test.img" | cut -f1)
touch "$share/measure"
await_log 'VFM-STORAGE trim done'
after=$(du -k "$scratch/test.img" | cut -f1)
grep -aE 'VFM-STORAGE|benchmark|trimmed' "$log"
echo "VFM-STORAGE image allocation before TRIM ${before} KiB, after TRIM ${after} KiB"
# The two filesystems can have different semantics. Print the matrix and
# fail on missing coverage or a discard path that fails to reclaim blocks.
test "$(grep -ac 'VFM-STORAGE /blk .* PASS' "$log")" -eq 7
test "$(grep -ac 'VFM-STORAGE /share .*[[:space:]]\(PASS\|FAIL\)' "$log")" -eq 7
test "$after" -lt "$before"
