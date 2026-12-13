# Guest memory returned to macOS (2026-12-13)

Host: MacBook Pro, Apple M1 Max, macOS 26.6. Guest: 24 GiB, as in
[2026-12-12-m10-m13.md](2026-12-12-m10-m13.md). All results **[V]** unless marked.

## The report

After several minutes of VRChat with world changes, Activity Monitor showed `vfm-vmm` at about
36 GB (14 GB at the start).

What it was, measured on that VMM:

| Measure | Value |
|---|---|
| Physical footprint (task ledger; Activity Monitor, `vmmap`, `top`) | 36.2 GB, of which 34 GB compressed or swapped; about 0.3 GB resident |
| Dirty memory by VM object (`footprint --vmObjectDirty`) | 25 GB, of which 23 GB swapped |
| Guest (`free`) | 11.3 GB used by programs, 11.4 GB file cache, 1.9 GB free |
| GPU blobs mapped by the provider | 1.7 GB |
| macOS swap | 21.4 of 22.5 GB used |

- The VM had **no balloon device**, so the guest could not report free pages: every page it had
  touched stayed allocated in `vfm-vmm` until the VM stopped. Linux also keeps freed memory as
  file cache. The 25 GB is guest RAM touched (nearly all 24 GiB) plus GPU blobs.
- The task ledger's further ~11 GB is not attributed to any VM object; double accounting of the
  guest memory mapped into the hypervisor is a candidate **[I]**.
- `vmmap` also shows an 8 GiB range of anonymous memory (6.1 GiB "shared memory" in 128 MiB pieces
  and 1.9 GiB private): libkrun's virtio-gpu window, where blobs are mapped into the guest
  (`DEFAULT_SHM_SIZE = 1 << 33`, `external/libkrun/src/libkrun/src/api/device_builders.rs:2156`).
  It is address space; none of it was resident or swapped.

## Changes

- `vfm-vmm` adds a virtio-balloon used only for free page reporting, in libkrun's `Replace` mode
  (guest RAM in 2 MiB blocks; a reported block is replaced by fresh memory, which releases it; on
  macOS `madvise()` would not). The guest kernel has `CONFIG_VIRTIO_BALLOON` and
  `CONFIG_PAGE_REPORTING`; it reports in 2 MiB units (order 9).
- `vfm-cache-trim` in the guest: every 30 s, above 4 GiB of file cache, reclaim the excess through
  cgroup v2 `memory.reclaim` (least recently used first, file pages only: `swappiness=0`, at most
  1 GiB per pass). Free page reporting then returns the pages.

## Results

| Test | Result |
|---|---|
| Fresh VM | footprint 1.2 GB; guest sees virtio device 5 (balloon) with the reporting feature |
| 8 GiB written to `/dev/shm` in the guest, then deleted | footprint 2.8 → 14.5 GB; 12.0 GB 5 s after the delete, 8.5 GB at 15 s, 7.2 GB from 30 s on (the guest then used 2.1 GB for programs, 2.7 GB cache) |
| File cache trimmed (the script run by hand with a 1 GiB limit, two passes) | guest file cache 3.16 → 1.00 GiB; footprint 8.8 → 6.9 GB |
| VRChat, home world, 3 minutes | 51-60 fps, 0 rejections; footprint steady at 18.0 GB with the guest at 8.4 GB used, 4.4 GB cache |

Not yet measured: a session changing worlds, the case reported. Expect the footprint to follow
what the game uses plus up to 4 GiB of cache instead of growing to the guest's size.
