# Study of SteamAC and SteamAC Lite

Status: research notes. Studied revisions: `fxgl/steamac` `671c66b0` (v1.10.1+1, Apache-2.0; `wmtr/`
is BSD-3-Clause) and `r-fallingstar/steamac-lite` `6ab739ce` (v1.9.8-lite.16+1, Apache-2.0).
**No code, headers or protocol definitions from either project are used in this repository.** This
document records what we learned and where we deliberately diverge. Labels: **[V]** verified in their
source, **[R]** their reported results, which we have not reproduced.

## What SteamAC is

A macOS launcher that boots **Valve's signed ARM64 SteamOS image** (the Steam Frame build),
unmodified, in a libkrun VM (`README.md`, `manual/architecture.md`). Graphics:

- Default: DXVK, then Venus (Mesa) over virtio-gpu, then virglrenderer, then MoltenVK or KosmicKrisp
  (Vulkan on Metal).
- Optional "DXMT" path: DXMT's winemetal unix calls remoted over a private virtio-gpu context
  (`wmtr/`, capset 30) to a host executor library loaded into the VM process.

**[V]** (from their docs and build files)

Component inventory (from `manual/architecture.md`):

- libkrun v1.19.8 with 25 patches: 2D resources, `SET_SCANOUT_BLOB`, SHM blob mapping, the wmtr
  context type (in rutabaga_gfx), a CoreAudio virtio-snd backend, display resize, thread QoS, and
  others.
- A Linux 7.2.9 guest kernel with 4 KiB pages, a blob-alignment fix, Asahi TSO patches and ALSA fixes.
- A custom initramfs and an overlay "layer" over SteamOS's read-only `/usr`.
- A Swift/AppKit launcher with GameController, CoreAudio and gvproxy networking.

## Lessons we adopt

| Lesson | Evidence | Our use |
|---|---|---|
| DXMT's unixlib boundary is a viable remoting point, and it is much faster than Vulkan layering for D3D11 | Death's Door on an M1 Max: ~41 FPS DXVK/Venus vs ~117 FPS DXMT remoted (120 Hz cap) **[R]** (`manual/vulkan-drivers.md`) | ADR-0002 |
| DXMT's staging allocator ignores substituted buffer memory | their DXMT patch 0002, confirmed by our reading of `dxmt_ring_bump_allocator.hpp:117-125` **[V]** | small local DXMT patch |
| Host-visible blobs must be 16 KiB aligned. The guest kernel needs a placement fix | their kernel patch 0001 **[V]** (exists) | check upstream status in M4/M8 |
| Guest needs 4 KiB pages and TSO for FEX | their kernel config and Asahi patches **[V]** | ADR-0005 / M4 |
| VRChat + EAC: x86-64 Proton + FEX with fidelity patches. ARM64 Steam defaults to the Android VRChat build | SteamAC Lite `docs/eac-how-it-works.md` **[R]** | [ARM64EC/EAC analysis](arm64ec-proton-and-eac.md) |
| A game layer composited over the guest scanout hides the guest cursor, so the host must draw it | `manual/architecture.md` "Cursor on the DXMT path" **[V]** | presentation design (M15) |
| Metal pipeline compilation stutters ~50-100 ms per new pipeline | `README.md` limitations **[R]** | risk R-PERF-2. VRChat loads user shaders continuously |
| VRChat-specific gaps: AVPro/Unity video playback, microphone, camera | SteamAC Lite release notes **[R]** | risks R-APP-* |

## Where we deliberately diverge

| Topic | SteamAC | VRChat for Mac | Why |
|---|---|---|---|
| Threat model of the GPU path | Their docs: *"guest programs can run code on the Mac with your user's rights. The in-process executor and DXMT's raw-host-address protocol are not a VM security boundary"* (`manual/vulkan-drivers.md`). Source comment: *"The wire still uses DXMT's object handles; this is not a hostile-guest sandbox/type system"* (`wmtr/src/wmtr_objects.h:1-4`) **[V]** | The guest is untrusted. Typed, generation-checked opaque handles. Every reference is validated. Copy-then-validate against double fetch. The executor runs in its own sandboxed process | Project requirement: never interpret guest values as host pointers |
| Wire format | Params structs copied verbatim, pointers tagged in place (`WMTR_REF_*`) **[V]** | Own opcode space with explicit per-opcode layouts. References are typed `(arena, offset, length)` or handles. Encoder commands are flattened records | Stable across DXMT versions; validatable |
| Executor location | Dynamic library inside the VM process **[V]** | Separate host process (in-process allowed only for development) | Isolation of GPU address space and airconv parsing |
| Guest OS | Valve's full SteamOS image (Plasma, gamescope, A/B updates, ~4.5 GB download) | Baseline distribution first, then a purpose-built minimal image | Project goal: minimal, VRChat-specific |
| Vulkan path | Primary for non-DXMT games | Not used for VRChat rendering | Project requirement |
| Scope | Any Steam game | VRChat only | Fewer components, tighter tests |
| Hardware realism script (SMBIOS/DMI, hostname) | Offered as optional in SteamAC Lite (`fex-eac/realism.sh`) **[V]** | Not used | No spoofing or masking |

## Things to watch

- SteamAC's measured numbers are our only external performance reference. Re-measure everything on
  our own stack (roadmap M18).
- Their patch lists are a useful checklist of the libkrun, kernel and DXMT gaps we may hit. We
  re-derive each fix from upstream sources and do not copy patches.
