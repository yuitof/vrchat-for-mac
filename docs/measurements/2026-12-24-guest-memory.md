# The least guest memory for VRChat (2026-12-24)

Host: MacBook Pro, Apple M1 Max, 64 GB, macOS 26.6. App built from `f3dcd77`, 6 vCPUs, disk capacity
64 GiB. VRChat in desktop mode in the user's private home world, untouched. All results **[V]** unless
marked.

Each run set `memoryGiB` in the launcher's preferences, started the app with `VFMG_STATS=1`, waited for
`guest-launch-vrchat: in a world` and then read the guest every 20 s for 4 minutes. The guest has
compressed swap (zram) of half its memory. One run each.

| Guest memory | World | Guest used / available | zram used | PSI memory, some | Killed for memory |
|---|---|---|---|---|---|
| 4 GiB | not reached | 1.7 / 2.2 GiB after the kill | 2.0 of 2.0 GiB at the kill | up to 34% over 60 s | two Steam processes, then `VRChat.exe` 2 minutes after the start |
| 8 GiB | after 83 s | 5.5 / 2.3 GiB | 3.7 of 3.9 GiB | 3.4% over 60 s while loading, 0 after 2 minutes | nothing |

- **4 GiB is not enough.** Linux ended VRChat at 1.6 GiB of resident memory, with 200 KiB of swap left. The
  guest then did not shut down within the launcher's time limit; a second try took 7 s.
- **8 GiB is enough for the home world**, at 60–67 fps with a 99th percentile of 19–24 ms between frames.
  Its swap is almost full, so a busy instance can still run out **[I]** (they have held more than 12 GB,
  [2026-12-12](2026-12-12-m10-m13.md#memory-2026-12-12)).
- `vfm-vmm` had a footprint of 5.1 GB with 8 GiB, and a peak of 13 GB.

The least guest memory in Settings is therefore 8 GiB (ADR-0038). Not measured: 6 GiB, busy instances with
8 GiB, and a Mac with 8 GB of memory, whose guest now also gets 8 GiB.
