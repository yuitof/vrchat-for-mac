# System architecture

This document covers the running VM and GPU path as well as the planned macOS app. The overview
diagram shows the M15 presentation design. The current executor owns the game windows (§3.2).
See the [roadmap](roadmap.md) for implementation status and [decisions.md](decisions.md) for ADRs.

## 1. Overview

```
┌──────────────────────────────────────── macOS host (Apple silicon) ─────────────────────────────────────────┐
│                                                                                                             │
│  VRChat.app (Swift/AppKit)                      vfm-vmm (Rust, libkrun)               VRChat (GPU executor) │
│  ┌───────────────────────────────┐   control    ┌─────────────────────────────┐       (Rust + C/ObjC, own   │
│  │ UI, settings, lifecycle       │◀────────────▶│ HVF vCPUs, guest RAM        │       sandboxed process)   │
│  │ hardware detection            │  (socket)    │ virtio: blk, fs, net, input,│      ┌───────────────────┐ │
│  │ window + compositor           │              │   console/vsock,            │ ring │ decode → validate │ │
│  │   CAMetalLayer, IOSurfaces    │◀──────┐      │   gpu (2D scanout +         │◀────▶│ → handle tables   │ │
│  │ keyboard/mouse/gamepad capture│       │      │   vfm-gpu context proxy)    │ fds/ │ → DXMT unix funcs │ │
│  │                               │       │         Core Audio in/out                 │ (AIR → Metal)     │ │
│  └───────────────────────────────┘       │            ▲ hv_vm_map(guest RAM,       │ → Metal           │ │
│                                          │            │   host-visible blobs)      │ swapchain:        │ │
│                                          └────────────┼─── IOSurface frames ───────│  IOSurface pool   │ │
│                                                       │                            └───────────────────┘ │
├───────────────────────────────────────────────────────┼─────────────────────────────────────────────────────┤
│  ARM64 Linux guest (4 KiB pages, 48-bit VA, TSO)      │ virtio-mmio                                          │
│   init ─ guest agent ─ compositor (Steam UI, Wine windows) ─ PipeWire      ─ network                        │
│   Steam client ─ Steam Linux Runtime ─ FEX ─ Proton x86-64 (Wine) ─ VRChat.exe + EAC (genuine, unmodified)  │
│        DXMT d3d11/dxgi (PE) ─ winemetal.dll (PE) ─ __wine_unix_call ─ winemetal.so = vfm-gpu client         │
│        ─ /dev/dri/renderD128 (virtio-gpu context, capset "vfm-gpu") ─ shared rings in host-visible blobs     │
└─────────────────────────────────────────────────────────────────────────────────────────────────────────────┘
```

Processes on the host:

| Process | Language | Responsibilities | Why separate |
|---|---|---|---|
| `VRChat.app` | Swift | UI, settings, hardware detection, window, compositing, input capture, audio I/O, storage management, starting and stopping the other processes | The user-facing process must survive VM and GPU failures |
| `vfm-vmm` | Rust | libkrun VM: vCPUs (HVF), guest RAM, virtio devices, the vfm-gpu **context proxy** (rings, blobs, doorbells, fences) | libkrun takes over its process (`krun_start_enter`-style lifecycle). Needs the hypervisor entitlement; crash containment |
| `VRChat` (GPU executor) | Rust core; C/ObjC for DXMT glue | Protocol decoding and validation, handle tables, Metal execution via DXMT's Unix-side functions, shader caching (translation runs in the guest, ADR-0014), swapchain | One sandboxed process per guest GPU context, with its own host address space. The provider in `vfm-vmm` handles IPC and fences (ADR-0015) |

`scripts/build-vmm.sh` installs the `vfm-gpu-executor` Cargo binary as `build/bin/VRChat`.

## 2. CPU execution

```
VRChat.exe (x86-64 PE)   ─┐
EAC client (x86-64)      ─┤ translated by FEX (Linux-level, x86-64 Proton; hardware TSO)
Wine/Proton (x86-64)     ─┤
DXMT front end (x86-64)  ─┤
vfm-gpu client (x86-64)  ─┘ ← candidate for a FEX host thunk (native ARM64)
Steam client, compositor, init, kernel, audio, network: native ARM64
HVF: guest runs at EL1/EL0 directly on the Apple CPU; no instruction emulation of ARM64 code
```

- Path X (x86-64 Proton under FEX) is required for VRChat because EAC's Proton module is x86-64
  Linux code. Path E (ARM64EC Proton) is used for non-EAC D3D11 tests
  ([analysis](research/arm64ec-proton-and-eac.md), ADR-0005).
- QEMU TCG and other full-system emulation are not used.
- TSO: either per-thread, through the guest kernel (`PR_SET_MEM_MODEL`, used by
  `FEXInterpreter.cpp:276-291` **[V]**), or whole-VM through `HV_SYS_REG_ACTLR_EL1` (macOS 15+
  **[V]**). Chosen in M4.
- Steam client: the native ARM64 Linux client (`linux_arm64_beta`) exists but is officially
  unsupported outside Steam Frame **[R]**. Alternative: the x86-64 client under FEX. Chosen in M12 by
  measurement.

## 3. Graphics

### 3.1 Command path (ADR-0002, ADR-0003)

1. VRChat calls D3D11. DXMT (unchanged apart from a small patch) tracks state, encodes argument
   buffers and batches encoder work into `wmtcmd_*` lists ([DXMT internals](research/dxmt-internals.md)).
2. `winemetal.dll` issues `__wine_unix_call(code, params)`. Our `winemetal.so` (the vfm-gpu client)
   implements all ~145 calls:
   - It allocates **opaque handles** for created objects. They are never host pointers.
   - It flattens command lists into length-prefixed records with handle and arena references.
   - It places CPU-visible buffer memory in **shared arenas** (host-visible virtio-gpu blobs mapped
     into the process).
   - It appends messages to a **shared-memory ring** and rings a **doorbell** (`EXECBUFFER`) only
     when the executor is idle.
   - It waits for replies only for calls whose results the caller needs immediately.
3. The provider in the VMM passes blob descriptors over a Unix socket, forwards doorbells over a
   nonblocking pipe, and completes virtio fences. The executor reads the command data from the
   shared blobs.
4. The executor copies each message out of shared memory (no double fetch), validates sizes, opcodes,
   handle types and generations, arena ranges and enum values, translates handles to Metal objects,
   then calls DXMT's own Unix-side function for the operation, or our replacement for OS-integration
   calls.
5. Completion: `MTLSharedEvent` values are mirrored into a shared, guest-readable table, so
   `signaledValue()` is a local read. Blocking waits use virtio-gpu fences.

### 3.2 Presentation (no copy back to the guest)

The running executor creates and owns the AppKit window and presents the game's swapchain through
its Metal layer. **[V]** Visible windows use the display's presentation timing. For hidden windows,
the executor spaces drawable requests using the window's display refresh rate and updates it when
the window changes screens, display settings change, or the window's visibility changes.
[Apple display configuration notification](https://developer.apple.com/documentation/appkit/nsapplication/didchangescreenparametersnotification)

**[V]** The executor uses the active display mode's rate when available. If Core Graphics has no
usable rate, such as when a variable-refresh mode exposes no fixed rate, it uses AppKit's reported
maximum. If a hidden window has no assigned screen, it uses the last screen if still connected,
then the primary screen. With no screen or no positive rate from either API, it skips the hidden
window delay until a subsequent update supplies a rate.
[Core Graphics display refresh rate](https://developer.apple.com/documentation/coregraphics/cgdisplaymode/refreshrate) · [AppKit maximum frame rate](https://developer.apple.com/documentation/appkit/nsscreen/maximumframespersecond)

The following design applies to the standalone app (M15).

- `CreateMetalViewFromHWND(hwnd)` becomes "create surface for window W". Wine's window geometry comes
  from the guest compositor and the guest agent.
- The executor owns a pool of IOSurface-backed textures per surface. `nextDrawable` hands one out;
  `presentDrawable` sends its IOSurface ID and timing to the app.
- The app composites the game surface above the guest desktop scanout in its window (CAMetalLayer, or
  layer contents for the IOSurface), and draws the guest cursor itself (SteamAC finding, see
  [study](research/steamac-study.md)).
- Frames never return to guest memory. Unified memory does not make this free: IOSurfaces are shared
  by reference across processes, and the remaining copy is the app's composition pass, which is
  avoidable for a full-window game by presenting the IOSurface directly. Measure in M15/M18.
- The guest desktop (Steam UI) uses the ordinary virtio-gpu 2D/blob scanout through libkrun's display
  backend in this design. The development launcher currently embeds the existing Xvnc desktop
  over the loopback-only RFB forward. See ADR-0021.

### 3.3 Memory

| Memory | Backing | Visible to |
|---|---|---|
| Guest RAM | host anonymous memory, `hv_vm_map` | guest; vmm |
| Rings, reply slots, event mirror, data arenas | host shared memory (16 KiB aligned), host-visible virtio-gpu blobs | guest process (mmap of blob), vmm (`hv_vm_map`), executor (MTLBuffer no-copy over the same pages) |
| Private GPU resources (render targets, private textures and buffers) | Metal private storage | allocated by each executor for GPU use. Per-process GPU memory isolation is unverified (R-SEC-1) |
| Shader caches | files under `Cache/` | executor only |

### 3.4 Shaders

DXBC is translated to Metal AIR in the guest, by DXMT's airconv (LLVM 15) in `vfm-airconv`, a native
aarch64 helper the client starts next to the game (ADR-0014). The host never parses DXBC: it
receives the finished AIR and hands it to Metal's compiler service. Caches are keyed by content hash and stored under the app's `Cache/`
directory at a host-chosen path. Guest-supplied paths are ignored (DXMT internals §3.5). VRChat loads
user-generated shaders continuously, so pipeline compilation latency is a primary risk (R-PERF-2).
**[V]** The executor queues render and mesh pipeline creation on Metal worker threads and
answers the original protocol v1 request when compilation completes. Other guest threads can
keep submitting commands. DXMT waits at first use when a pipeline is still compiling
(`external/dxmt/src/d3d11/d3d11_context_impl.cpp:4835`). [Measurements](measurements/2026-12-21-heavy-world-render-stalls.md)

## 4. Guest environment

| Layer | Baseline (M4-M13) | Minimal target (M16) |
|---|---|---|
| Kernel | Our ARM64 build: 4 KiB pages, 48-bit VA, virtio-{gpu,blk,fs,net,input,vsock,console}, DRM virtio-gpu, TSO support, no modules or initrd where possible; direct boot via `krun_payload_load_external` **[V]** | same |
| Userland | Distribution rootfs (ADR-0006: provisional Fedora aarch64) | Buildroot: BusyBox, glibc, minimal init and guest agent |
| Display | Small compositor for Steam's UI and Wine windows, plus Xwayland | same, trimmed |
| Steam | Steam client (native ARM64 or x86-64 under FEX), Steam Linux Runtime, Steam's FEX tool, Proton (x86-64), Proton EAC Runtime | same, installed by Steam into `system.img` |
| Ours | vfm-gpu client (`winemetal.so`), DXMT PE DLLs (patched), guest agent | same |

Not included: GNOME, KDE or any desktop environment, display managers, package managers in the final
image, GRUB, or development tools at runtime.

## 5. Storage (ADR-0007, M14)

```
~/Library/Application Support/VRChat for Mac/
├── Window State/     shared game window position, size and fullscreen preference
└── Instances/
    └── default/
        ├── system.img        sparse ext4 guest disk, virtio-blk with discard
        ├── capacity          maximum data capacity chosen in Settings, such as "64 GB" (ADR-0051, ADR-0067)
        ├── system-version    release whose system files the disk has (release builds, ADR-0049)
        └── ssh/
            ├── id_ed25519     host-side private key
            └── id_ed25519.pub public key authorized in the guest
```

Other folders in `Instances/` with the same layout are further guest disks. **Disk to use** in
Settings lists those whose names `scripts/guest-disk.sh` accepts and that contain `system.img`.
The launcher boots the chosen one at the next launch and passes its name to the helper scripts in
`VFM_INSTANCE`, so SSH uses that instance's key. **New Disk…** in Settings creates such a folder with
`install.sh --disk-only --capacity GB` and the Linux system of the app's release, and **Delete…** moves
one to the Trash (ADR-0049).

The image is created sparse and grows on demand. Nothing is preallocated. TRIM in the guest becomes
discard on the host (`krun_block_device_*` handles discards **[V]**). Reclaim and compaction policy
is defined in M14.

When **Maximum data capacity** is raised in Settings, the VMM extends the raw image at the next
launch while holding its disk lock. The launcher then runs `scripts/guest-set-capacity.sh` before
starting Steam. It grows the mounted ext4 file system, or reserves a part of it in a file for a capacity
below the disk's size (ADR-0051). It can run again after an interruption. At every launch
`scripts/guest-free-space.sh` reports the free space, for a warning when little is left, and trims the
file system in the background, so that the space of deleted files goes back to the Mac.

The app bundle carries the guest kernel and the helper scripts the launcher runs
(`Contents/Resources/Runtime`) and always runs those copies.
The launcher mounts the
Mac screenshot folder separately at `/mnt/vfm-screenshots`. The guest exports images from the
Proton profile and the game installation to this share. See ADR-0007 for storage compatibility.

The widgets are an app extension (`Contents/PlugIns/VRChatWidgets.appex`) that macOS runs in its own
sandbox. The launcher writes what they show to `Application Support/VRChat for Mac/Widgets`: the
play time of each day, and copies of the newest pictures. Only the extension decodes the pictures,
because the guest wrote them (ADR-0060). A click on the picture widget opens `Contents/Helpers/VRChat Pictures.app`, which
draws screenshots with Quick Look and saves the widget's settings in the same folder (ADR-0062).

`vfm-vmm --share DIRECTORY` exposes a Mac folder for manual file exchange through the
`vfm-share` tag. Use `scripts/guest-mount-share.sh` to mount it in the guest at
`/mnt/vfm-share` with `nodev,nosuid`. **[V]** A default case-insensitive APFS
folder does not preserve Linux filename case distinctions, so Steam, prefixes, and world data
stay on the ext4 disk. Run `scripts/test-storage.sh` to measure a candidate volume.

## 6. Input, audio, networking

- **Input [V]:** The desktop runtime forwards keyboard and mouse events from the focused AppKit
  game window to the guest input agent, which injects them into Xvnc using XTest. The agent
  reports Wine's pointer confinement so the host can switch between relative gameplay input
  and absolute menu input. The host uses a transparent AppKit cursor over the game image and
  recenters the Mac pointer in response to relative motion delivered to the focused game view.
  While the view is focused, the guest sends an initial cursor state and pushes changes on the
  input connection. The agent watches the Wine clip window and XFixes display-cursor events.
  The pre-subscription query protocol remains available for older installations.
- **Clipboard:** Explicit Copy, Cut and Paste shortcuts in the focused native game window share
  UTF-8 text over the existing input connection. The guest uses the X11 clipboard
  selection, and the Mac uses the general pasteboard. See ADR-0026.
- **Audio:** The host Core Audio service publishes device names and carries PCM over a libkrun
  vsock-to-Unix-socket mapping. The guest audio service exposes each device through PipeWire and
  its PulseAudio interface for Proton. See [audio forwarding](audio.md) and ADR-0018.
- **Discord Rich Presence:** A pipe bridge in the game's Wine session and a guest relay carry
  the game's Discord IPC over vsock. `vfm-vmm` validates each frame and talks to Discord on the
  Mac. See [Discord Rich Presence](discord.md), ADR-0034 and ADR-0036.
- **Networking:** VRChat needs UDP (Photon) and Steam needs TCP and UDP. Options are libkrun TSI,
  virtio-net + gvproxy/passt, or vmnet. Chosen in M12 by testing.

## 7. Trust boundaries

| Boundary | Untrusted side | Enforcement |
|---|---|---|
| Guest → vmm (virtio) | guest kernel and userland | libkrun device emulation, our context proxy bounds checks |
| Guest → executor (protocol) | any guest process that can open the render node | copy-then-validate, typed generation-checked handles, arena bounds, opcode and enum whitelists, quotas, sticky error state, no guest paths or Mach ports, executor sandbox |
| Guest → Discord (via vfm-vmm) | any guest process that can reach the relay | whole frames read and size-checked, handshake and Rich Presence commands only, rebuilt from validated fields, guest `pid` replaced with the host's, no guest paths (`docs/discord.md`) |
| Guest-controlled GPU addresses | DXMT argument buffers | CPU-side protocol checks do not establish what memory GPU work can reach. Per-process GPU memory isolation is unverified (R-SEC-1) |
| Guest AIR → Metal's compiler | shader code (DXBC is translated in the guest, ADR-0014) | AIR reaches Apple's compiler service. The executor sandbox limits CPU-side access and leaves Mach services and IOKit unrestricted (R-GPU-1, ADR-0015) |
| App ↔ vmm ↔ executor | n/a (same user) | narrow IPC, explicit message schemas |

EAC and VRChat binaries are never modified. No hypervisor-identity masking is done (CLAUDE.md
policy).

## 8. Lifecycle (summary)

1. The app probes the hardware and sizes the VM: vCPUs from P/E core counts, RAM from physical memory
   minus host reserve, and render resolution from the display.
2. The app starts the bundled VMM with the workspace kernel and the default instance's guest
   disk. The VMM's provider starts a bundled executor for each guest GPU context and
   exchanges descriptors over a Unix socket (ADR-0015).
3. The guest boots, the guest agent reports readiness, and Steam starts.
4. The user signs in through Steam's own UI. Steam installs and updates VRChat.
5. The app launches VRChat through Steam (`steam -applaunch 438100` with the compatibility tool set
   to Proton).
6. Shutdown: the guest agent asks Steam and VRChat to exit, the guest powers off, then the vmm and the
   executor exit. On a crash, the app tears down the remaining processes and keeps logs.
7. If you reopen VRChat during shutdown, the splash waits for the VM to exit, then starts VRChat
   with the current settings. Closing the splash or quitting cancels the pending launch
   ([ADR-0041](decisions.md#adr-0041-queue-a-reopen-during-vm-shutdown)).
8. **VRChat → Sign Out of Steam…** closes the game and asks the active guest’s Steam client to
   run its own Sign Out action. Once Steam returns to sign-in, the launcher shuts down the guest
   and quits. The next launch uses the usual Steam sign-in flow and the existing game installation.
