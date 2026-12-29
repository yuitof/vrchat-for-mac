# Roadmap

Milestones follow the project plan's 18 steps. Each one has explicit success criteria and a
reproducible test. Status: ✅ done, 🔜 next, ⏳ planned. Record results in `docs/measurements/` and
link them here when a milestone closes.

| # | Milestone | Status |
|---|---|---|
| M1 | Clone and verify the SHA-256 repository | ✅ |
| M2 | Documentation, MIT license, repository configuration | ✅ |
| M3 | Upstream research and technical constraints | ✅ |
| M4 | Minimal ARM64 Linux VM with libkrun | ✅ ([results](measurements/2026-12-11-m4-m5.md)) |
| M5 | Native Metal triangle (host only) | ✅ ([results](measurements/2026-12-11-m4-m5.md)) |
| M6 | Remoting protocol design → implementation-ready spec and headers | ✅ (L1: 158 C/Rust layout checks) |
| M7 | Protocol over loopback transports (T0, T1) | ✅ ([results](measurements/2026-12-11-m4-m5.md)) |
| M8 | virtio-gpu transport (libkrun external context, T2) | ✅ ([results](measurements/2026-12-11-m4-m5.md)) |
| M9 | Apple-GPU rendering from an ARM64 Linux guest | ✅ G1, G2 pass |
| M10 | DXMT integration (full winemetal call table) | ✅ protocol v1; D1, G3 pass; F2 fuzzer; airconv in the guest; sandboxed executor per guest context ([plan](m10-dxmt-integration.md), [results](measurements/2026-12-12-m10-m13.md), [follow-up results](measurements/2026-12-13-f2-airconv.md)) |
| M11 | Standalone D3D11 programs through Proton (ARM64EC, then x86-64 + FEX) | 🔜 x86-64 + FEX: D2, P2 and S1–S4 pass, with a [P2 CPU baseline](measurements/2026-12-13-m11-m18.md#m11-and-m12). Unity sample and ARM64EC pending |
| M12 | Steam installation and updates in the guest | ✅ Signs in from a Mac window, installs and updates VRChat, survives reboots ([checked](measurements/2026-12-28-milestones.md)) |
| M13 | VRChat with genuine EAC | ✅ EAC loads in-game, the home world runs at 60 fps with sound ([checked](measurements/2026-12-28-milestones.md)). Heavier worlds are part of M18 |
| M14 | Hybrid storage | ✅ [Semantics, throughput and TRIM](measurements/2026-12-13-m11-m18.md#m14) tested ([checked](measurements/2026-12-28-milestones.md)). Steam data stays on ext4 |
| M15 | Native macOS application | ✅ Released since v0.1.0, with an installer, updates, settings in the game window and the microphone ([checked](measurements/2026-12-28-milestones.md)) |
| M16 | Minimal guest (Buildroot) | 🔜 [64 MiB boot probe passes](measurements/2026-12-13-m11-m18.md#m16). Steam, graphics, audio, and the VRChat checklist remain on Fedora |
| M17 | Compatibility across Apple silicon generations | 🔜 [M1 Max measured](measurements/2026-12-13-m11-m18.md#m15-and-m17). Additional hardware pending |
| M18 | Whole-pipeline profiling and optimisation | 🔜 Before and after numbers for [render stalls](measurements/2026-12-21-heavy-world-render-stalls.md), [frame pacing](measurements/2026-12-16-frame-pacing.md), [VM sizes](measurements/2026-12-19-vm-resources.md) and the [IPA granule](measurements/2026-12-27-ipa-granule.md). FEX host thunk, shader cache warm-up and long sessions in heavy worlds pending |

---

### M1-M3 (done 2026-12-11)
SHA-256 repository verified. LICENSE, README, `.gitignore`, `.gitattributes`. Pinned dependency
fetching. Research documents in `docs/research/`. Tests: see the commit messages and
[dependency-management](dependency-management.md).

### M4: Minimal ARM64 Linux VM
- **Build:** libkrun (pinned, `make BLK=1 NET=1 GPU=1 INPUT=1` or the Cargo equivalent); a minimal
  `vfm-vmm` runner (Rust); our ARM64 kernel config (4 KiB pages, 48-bit VA, virtio drivers, DRM
  virtio-gpu); a Fedora aarch64 rootfs in a sparse raw image (ADR-0006).
- **Success:**
  1. The VM boots to a shell over virtio-console in < 5 s on this Mac.
  2. `getconf PAGESIZE` = 4096.
  3. `/dev/dri/renderD128` exists, and virtio-gpu reports `CONTEXT_INIT`, `RESOURCE_BLOB` and
     `blob_alignment` = 16384.
  4. Networking works (`curl` to an HTTPS endpoint).
  5. TSO works: one of `prctl(PR_SET_MEM_MODEL, TSO)` with a patched kernel, or whole-VM EnTSO via
     `HV_SYS_REG_ACTLR_EL1`. A litmus test (message passing) shows no reordering under TSO.
- **Test:** `scripts/test-vm-boot.sh` boots the VM, checks 1-5 over the console, and exits non-zero
  on failure.

### M5: Native Metal triangle
- **Build:** a small host program (Swift or ObjC) rendering a triangle offscreen and on screen
  (CAMetalLayer).
- **Success:** offscreen render matches a checked-in golden image (pixel-exact on the same device;
  tolerance documented for other GPUs). The on-screen variant presents at display refresh.
- **Test:** a native Metal triangle, removed with the proof of concept's protocol on 2026-12-29.
  `gpu/tests/d3d11-triangle/build-native.sh` renders the same triangle through native DXMT.

### M6: Protocol design → headers
- **Deliverables:** `gpu/proto/vfm_gpu_proto.h` and the Rust mirror implementing
  [gpu-remoting-poc.md](gpu-remoting-poc.md) §4-§9.
- **Success:** L1 layout test passes. The spec is updated with every change.

### M7: Loopback
- **Success:** V1, F1, R1, R2, I1, P1 from the PoC spec pass. Latency numbers recorded.
  (R1, G1 and G2 used the proof of concept's own opcodes, which are gone:
  [spec §6](gpu-remoting-poc.md).)

### M8: virtio-gpu transport
- **Build:** libkrun external context provider patch (`patches/libkrun/`), the T2 client transport,
  the vmm context proxy, and cross-process blob sharing with the executor.
- **Success:**
  1. A guest program creates a context of capset 29, maps a blob, and exchanges a SYNC no-op with the
     executor.
  2. `hv_vm_map` of executor-shared memory is verified working (risk R-TECH-3).
  3. P1 numbers recorded for T2.

### M9: Render from the guest
- **Success:** G1 and G2 pass. Optional: present the guest-rendered frame in a host window through an
  IOSurface.

### M10: DXMT integration
- **Build:** DXMT pinned and patched (staging allocator); full client call table; host opcodes,
  airconv compilation and cache; presentation surfaces; Win32 event notification.
- **Success:**
  1. DXMT's own test programs and a D3D11 triangle (built with mingw) render correctly through the
     client in a Linux guest under ARM64EC Wine, compared against stock DXMT on macOS where possible.
  2. No validator rejections in normal operation.
  3. Fuzzed winemetal-level sequences cannot crash the executor.

**Status (2026-12-12):** done for the host and x86-64 guests. Protocol v1 forwards all 146
winemetal calls (schema-driven, special and host-implemented; 8 forbidden); D1 (host loop) and G3
(guest, aarch64 and x86-64 under FEX) pass; executor tests including W1 (ring wrap) pass. Not done:
ARM64EC; DXMT's own test programs.

**Update (2026-12-13):** criterion 3 has a test: F2, `vfm-gpu-fuzz`, a hostile guest sending random
winemetal call sequences to the executor ([results](measurements/2026-12-13-f2-airconv.md)).
Everything it and direct probing of Metal found is validated. Shader translation (airconv) moved
to the guest (ADR-0014); D1, D2, P2 and VRChat pass with no rejection.

### M11: D3D11 programs through Proton
- **Success:** a set of D3D11 samples (triangle, textured cube, compute, MSAA, a Unity-built test
  scene) render correctly under ARM64EC Proton and under x86-64 Proton + FEX. CPU time per frame is
  recorded for both.

**Status (2026-12-12):** D2 (offscreen triangle, pixel-exact) and P2 (swapchain in a Mac window,
60 s at 83–88 fps, Win32 input messages from the host window) pass under x86-64 Proton + FEX with
the `proton-dxmt` compatibility tool. Presentation and input (native windows, the input agent)
were committed with the label "M12" in commit messages; they belong here and to M13.

### M12: Steam
- **Decide:** native ARM64 Steam client vs x86-64 under FEX; display stack for Steam's UI;
  networking option.
- **Success:** Steam signs in through its own UI (QR or password + Steam Guard), installs and updates
  a free D3D11 title. The client restarts after a guest reboot without signing in again. No
  credentials are stored outside Steam's own files in the guest image.

### M13: VRChat with genuine EAC
- **Success:**
  1. VRChat (app 438100) installs through Steam with the Windows depot (Proton compatibility tool
     forced).
  2. EAC's bootstrapper logs `Easy Anti-Cheat successfully loaded in-game`.
  3. The user can log in and join a world, rendering through DXMT and vfm-gpu with audio.
- **Constraints:** no modification of VRChat or EAC, and no environment masking (ADR-0010). If EAC
  rejects the genuine environment, stop and report.

**Status (2026-12-12):** VRChat launches from Steam in desktop mode through
FEX → SLR4 → `proton-dxmt` and EAC's `start_protected_game`; VRChat's log reports the Apple M1 Max
as a Direct3D 11.0 [level 11.1] device and the EOS anti-cheat client initialising; the login scene
renders in a native Mac window. The user logged in and joined the home world; after fixing a
lost wakeup in the provider it runs at 59.9 fps there ([results](measurements/2026-12-12-m10-m13.md)).
Audio now goes through the [Core Audio and PipeWire service](audio.md) over virtio-vsock.
Longer sessions and heavier worlds are part of M18. The Steam launch dialog is answered in
the guest UI (`scripts/guest-launch-vrchat.sh` automates it for development).

### M14: Hybrid storage
- **Success:** a test suite in the guest on virtio-fs vs virtio-blk covering case sensitivity,
  symlinks, permissions, `flock`/`fcntl` locks, rename atomicity and fsync, with throughput and
  latency. Each directory is relocated only if it passes. Guest TRIM is shown to shrink
  `system.img`'s allocated size (`du`).

### M15: macOS application
- **Success:** one app manages hardware detection, VM sizing, start and stop, Steam sign-in, VRChat
  launch, window and presentation, mouse capture, keyboard, audio in and out, shared directories,
  logs and settings. A clean quit leaves no processes or mapped resources.

### M16: Minimal guest
- **Success:** a Buildroot image replaces Fedora with no functional regression on the M13 checklist.
  Report image size, boot time and idle RAM before and after.
- **[V]** `scripts/build-minimal-guest.sh` builds a separate AArch64 image from the pinned
  Buildroot release. `scripts/test-minimal-guest.sh` boots a disposable copy on the existing kernel.
  The probe isolates startup with networking, GPU and sound disabled. The development runtime
  continues to use Fedora for the Steam and VRChat workloads.

### M17: Hardware compatibility
- **Success:** a matrix of tested Macs (chip, RAM, macOS) with `tools/hwprobe` output, M9/M11/M13
  results and FPS. Configurations only known theoretically are labelled as such.

### M18: Profiling and optimisation
- **Method:** measure first (Instruments: Metal System Trace, Time Profiler for vmm and executor;
  guest `perf`; FEX statistics). Optimise only measured bottlenecks: FEX host thunk for the client,
  doorbell batching, shader cache warm-up, and others.
- **Success:** documented before/after numbers for each change.
