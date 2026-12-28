<!-- SPDX-License-Identifier: MIT -->
# 4 KiB IPA granule against the default 16 KiB (2026-12-27)

M1 Max (64 GB), macOS 26.6, guest with 6 vCPUs and 16 GiB. The
libkrun switch and the tools named here are on the local branch `experiment/ipa-granule-4k`, not in `main`
(ADR-0064).

**Result: keep 16 KiB.** The 4 KiB granule works, but VRChat ran 2.9% slower with it (83.3 against
85.8 fps), memory-heavy guest code lost more, and nothing got meaningfully faster. **Not tested:** busy
instances, other chips, and blobs that are only 4 KiB aligned (the one thing the 4 KiB granule would
allow).

## Method

A libkrun patch adds `KRUN_IPA_GRANULE=4k|16k`, which calls `hv_vm_config_set_ipa_granule`, and prints the granule read back from the VM's
configuration. Both sides use the same binary, kernel and disk image; only that variable differs.
**[V]** `hv_vm_config_get_default_ipa_granule` returns 16 KiB, which is what the app uses today.

Five boots per granule, alternating which goes first, with nothing else in the guest. Each boot has a
fresh clone of the disk. The Mac was not idle (1-minute load 2-8). Tools: `tools/ipa-granule-bench/`
(`build-images.sh`, `run.sh`, `summary.py`). Medians, with the range in brackets; "ranges overlap: no"
means that every run of one side beat every run of the other.

## Memory microbenchmarks

`chase_4k` and `chase_2m` follow random pointers, one per 4 KiB of the buffer, with the buffer in 4 KiB
or 2 MiB guest pages. They are close to the worst case for address translation. `compute_control` does
not use memory. All **[V]**.

| Test | 16 KiB median (min-max) | 4 KiB median (min-max) | Change | Ranges overlap |
|---|---|---|---|---|
| compute_control (ns/op, n=5/5) | 0.941 (0.933-0.945) | 0.939 (0.936-0.958) | -0.2% | yes |
| first_touch_new_4k (ns/page, n=5/5) | 833.3 (815.4-851.1) | 1726 (1701-1788) | +107.1% | no |
| chase_4k_8MiB (ns/access, n=5/5) | 7.47 (7.33-7.55) | 7.36 (7.32-7.68) | -1.5% | yes |
| chase_4k_32MiB (ns/access, n=5/5) | 28.47 (27.9-28.63) | 31.12 (30.46-32.3) | +9.3% | no |
| chase_4k_128MiB (ns/access, n=5/5) | 42.45 (41.54-45.15) | 50.32 (49.41-60.96) | +18.5% | no |
| chase_4k_512MiB (ns/access, n=5/5) | 118.8 (108.6-121) | 123.4 (116.4-201.3) | +3.9% | yes |
| chase_4k_2048MiB (ns/access, n=5/5) | 191.1 (182-253.7) | 222.8 (216.1-300.3) | +16.6% | yes |
| chase_4k_4096MiB (ns/access, n=5/5) | 238.8 (218.3-297.2) | 305.2 (301.1-345.3) | +27.8% | no |
| chase_2m_8MiB (ns/access, n=5/5) | 7.04 (6.92-7.16) | 7.48 (7.33-7.66) | +6.2% | no |
| chase_2m_32MiB (ns/access, n=5/5) | 7.82 (7.56-8.17) | 34.1 (33.17-36.15) | +336.1% | no |
| chase_2m_128MiB (ns/access, n=5/5) | 27.17 (26.57-34.28) | 45.92 (39.18-48.92) | +69.0% | no |
| chase_2m_512MiB (ns/access, n=5/5) | 94.83 (84.1-136.3) | 121.8 (93.66-158) | +28.4% | yes |
| chase_2m_2048MiB (ns/access, n=5/5) | 151 (149.3-159.3) | 184.8 (164.5-220.5) | +22.4% | no |
| chase_2m_4096MiB (ns/access, n=5/5) | 160.3 (156.2-175) | 203.5 (193.2-238.5) | +26.9% | no |
| chase_4k_6threads_512MiB_each (ns/access, n=5/5) | 173.8 (172.2-194.1) | 205.3 (196.1-209.2) | +18.1% | no |
| memcpy_4k (GB/s, n=5/5) | 35.68 (32.94-35.96) | 33.81 (32.3-35.49) | -5.2% | yes |
| fault_unmap_4k (ns/page, n=5/5) | 503.3 (496.3-506) | 487.8 (485.5-490.1) | -3.1% | no |
| mprotect_pair (ns/page, n=5/5) | 1877 (1839-2026) | 1830 (1760-2070) | -2.5% | yes |
| compute_control_2 (ns/op, n=5/5) | 0.937 (0.932-0.956) | 0.938 (0.935-0.966) | +0.1% | yes |

## x86-64 code under this repository's FEX

`fex_heap_*` build and walk 2 million linked Python objects; `fex_gcc_compile` compiles a generated C
file. FEX ran outside Steam, with its default settings. All **[V]**.

| Test | 16 KiB median (min-max) | 4 KiB median (min-max) | Change | Ranges overlap |
|---|---|---|---|---|
| fex_heap_build (s, n=5/5) | 0.995 (0.982-1.023) | 1.093 (1.078-1.11) | +9.8% | no |
| fex_heap_walk (s, n=5/5) | 0.554 (0.535-0.635) | 0.559 (0.526-0.571) | +0.9% | yes |
| fex_gcc_compile (s, n=5/5) | 7.669 (7.645-7.72) | 7.967 (7.929-7.983) | +3.9% | no |

## VRChat (2026-12-28)

VRChat in desktop mode in the account's home world, untouched, window in front at 2418x1360, VRChat's
frame limit set to unlimited, 6 vCPUs and 24 GiB. `game.sh` started a copy of the installed app
(`0.1.4-24-g16267a5`) whose only changes were this branch's `libkrun` and its own bundle identifier.
Each run booted the VM, waited 60 s in the world and recorded for 120 s, in the order 16, 4, 4, 16, 16,
4 KiB. Method and columns as in [2026-12-19](2026-12-19-vm-resources.md#method). All **[V]**.

| Run | Load | World (s) | fps | Interval p50 / p95 / p99 worst / max (ms) | Game CPU ms/frame | Busiest thread | Guest busy (vCPUs) | PSI cpu | VMM (% of a core) |
|---|---|---|---|---|---|---|---|---|---|
| run1-16k | 4.93 | 73 | 85.7 (82-87, n=23) | 11.4 / 15.0 / 20.9 / 77.7 | 27.33 | 94% | 2.95 | 13.1% | 329 |
| run2-4k | 6.32 | 72 | 83.5 (82-85, n=23) | 11.7 / 15.0 / 21.1 / 55.7 | 27.88 | 94% | 2.94 | 13.7% | 332 |
| run3-4k | 5.01 | 78 | 83.1 (80-85, n=23) | 11.8 / 14.9 / 20.8 / 76.4 | 28.20 | 94% | 2.96 | 13.9% | 332 |
| run4-16k | 4.90 | 71 | 85.9 (84-87, n=23) | 11.4 / 14.7 / 19.4 / 50.5 | 27.27 | 94% | 2.99 | 13.6% | 333 |
| run5-16k | 5.48 | 72 | 85.9 (83-88, n=23) | 11.4 / 14.8 / 21.5 / 56.6 | 27.41 | 94% | 2.97 | 14.0% | 334 |
| run6-4k | 5.85 | 77 | 83.4 (81-85, n=24) | 11.8 / 15.1 / 20.9 / 53.3 | 27.90 | 94% | 2.90 | 13.0% | 326 |

| | 16k mean (range) | 4k mean (range) | Change |
|---|---|---|---|
| world | 72 (71-73) | 75.67 (72-78) | +5.1% |
| fps | 85.82 (85.66-85.93) | 83.3 (83.07-83.47) | -2.9% |
| p50 | 11.4 (11.4-11.4) | 11.77 (11.7-11.8) | +3.2% |
| p95 | 14.83 (14.7-15) | 15 (14.9-15.1) | +1.1% |
| p99 | 20.6 (19.4-21.5) | 20.93 (20.8-21.1) | +1.6% |
| ms | 27.34 (27.27-27.41) | 27.99 (27.88-28.2) | +2.4% |
| main | 93.86 (93.8-93.97) | 94 (93.92-94.12) | +0.1% |
| busy | 2.972 (2.95-2.992) | 2.932 (2.897-2.956) | -1.3% |
| psi | 13.57 (13.06-14.03) | 13.52 (13.02-13.86) | -0.4% |
| vmm | 332 (328.9-334.5) | 329.9 (325.8-332.4) | -0.6% |

`ms` is the game's CPU time per frame over all its threads; `world` is the time from opening the app to
the home world. Every 16 KiB run had a higher frame rate and less CPU time per frame than every 4 KiB
run. The 95th and 99th percentile intervals and the load times overlap or nearly do, so three runs
don't show a difference there. The busiest thread was at 94% with both, so the CPU limits the frame rate.

The copy has to be outside the home folder: the executor's sandbox hides an app bundle there, and Metal
then crashes in `CFBundleCopyBundleURL` when the executor starts.

## Correctness

**[V]** With both granules, the guest self-test passed (network, virtio-gpu, TSO: 0 forbidden outcomes)
on a clean v0.1.5 system image, and `guest_v1` copied 64 KiB through GPU blobs on the host GPU 20
times out of 20 without a mismatch.

## Reading the numbers

- **[I]** macOS seems to map guest memory in single granules, not in larger blocks. With 2 MiB guest
  pages, a 32 MiB buffer costs 7.8 ns per access at 16 KiB (2,048 translations) and 34 ns at 4 KiB
  (8,192), as if only the first fits in the TLB. So 4 KiB also takes away most of what huge pages give.
- **[I]** New memory is twice as slow to use because macOS fills it one granule at a time, so 4 KiB
  takes up to four times as many faults. Memory that the guest reuses is not affected (3% faster).
- **[I]** VRChat loses less than the microbenchmarks because its main thread, which limits the frame
  rate, spends only part of its time waiting for address translation.
