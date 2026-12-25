# What a large guest memory costs the Mac (2026-12-25)

Host: MacBook Pro, Apple M1 Max, 64 GB, macOS 26.6. The question, from the project owner: does guest
memory set to all of the Mac's memory mean that the game takes that much? All results **[V]** unless marked.

## An idle guest

`vfm-vmm` with 4 vCPUs, the app's guest kernel, virtio-gpu and the balloon, on a disposable Fedora disk with
only a test script as init. No Steam, no VRChat. Two runs each with 24 and 64 GiB, one with 60. The script wrote 3 GiB of random data to a
tmpfs and then emptied the file. Physical footprint by VM object (`footprint --vmObjectDirty`):

| Guest memory | Idle | 3 GiB in use | 40 s after freeing them | 2 minutes after |
|---|---|---|---|---|
| 24 GiB | 0.64 GB | 3.7 GB | 0.7 and 1.1 GB | 1.0 GB |
| 60 GiB | 1.35 GB | 4.4 GB | 2.3 GB | not measured |
| 64 GiB | 1.42 GB | 4.5 GB | 1.5 and 2.2 GB | 1.5 GB |

- **Guest memory is a limit, not a reservation.** The largest guest takes 0.8 GB more at rest than the
  smallest. That is the memory that Linux reserves at boot, 1.3 GiB and 0.6 GiB, most of it 64 bytes for each
  page of 4 KiB **[I]**.
- **What the guest frees goes back to macOS** at every size. A few hundred MB stay for minutes, from run to
  run: Linux keeps lists of freed pages for each processor (349 MB in the second run with 24 GiB).
- **64 GiB boots on a Mac with 64 GB.** A VM's addresses have 36 bits by default, which is 64 GiB, and the guest's
  memory starts at 2 GiB with the 8 GiB GPU window after it. libkrun asks for the most that the chip has
  (40 bits here) when the end is above 64 GiB (`external/libkrun/src/hvf/src/lib.rs:286`).

## With VRChat

A session of 52 minutes with 24 GiB, in use by the project owner:

| Measure | Value |
|---|---|
| Guest: programs / file cache / free | 8.2 / 4.2 / 11.5 GiB |
| `vfm-vmm` by VM object | 14 GB |
| `vfm-vmm` in Activity Monitor (task ledger) | 18 GB |

- Half of the 24 GiB had never been taken from the Mac, or was given back.
- Activity Monitor shows more than the VM holds. The same difference was seen on
  [2026-12-13](2026-12-13-guest-memory.md); why is not known.
- The file cache does not grow with the guest: `vfm-cache-trim` keeps it at 4 GiB.
- In the home world the footprint was the same with 8, 12 and 24 GiB
  ([2026-12-19](2026-12-19-vm-resources.md)).
- A later session with 60 GiB, whose addresses end above 64 GiB, reached a world and shut down normally after
  13 minutes. Its footprint was not measured.

## What a larger limit changes

It matters only when a world needs more than the limit was. With 24 GiB, Linux then compresses memory and
in the end stops a program. With all of the Mac's memory, macOS compresses and swaps instead, which slows the
whole Mac but does not end VRChat **[I]**. The recommended size therefore still leaves 8 GiB.

Not measured: the footprint of VRChat with more than 24 GiB, VRChat with 64 GiB, a world that needs more than
24 GiB, and Macs with less memory.
