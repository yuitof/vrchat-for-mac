# Unresolved technical risks

Likelihood and impact: H/M/L. "Retire by" names the milestone whose test settles the risk. Update
this file whenever a risk is retired or a new one appears.

## Anti-cheat and policy

| ID | Risk | L | I | Mitigation / next step | Retire by |
|---|---|---|---|---|---|
| R-EAC-1 | EAC's Proton module is x86-64. VRChat must use x86-64 Proton fully under FEX, which costs CPU (~16% VM CPU in one third-party measurement) | — (known) | M | ADR-0005. Measure. FEX host thunk for the client. Watch for aarch64 EAC modules | M13/M18 |
| R-EAC-2 | **Confirmed 2026-12-11:** Steam's FEX-2612 → EAC `210 Unexpected error (#1)` at Wine module mapping ([steam-arm64.md](research/steam-arm64.md)). Was: stock FEX may still fail EAC's ptrace/signal behaviour, so fidelity patches from a third-party branch would be needed. Those patches may lag FEX releases or be rejected upstream | H | H | Test with Steam's FEX tool first. If needed, a reviewed, pinned FEX patch set limited to Linux-fidelity fixes (ADR-0010). Track upstream FEX | M13 |
| R-EAC-3 | **Not observed 2026-12-11:** genuine EAC reached `301 successfully loaded` in our unmasked libkrun guest. Was: EAC may refuse our libkrun guest (VM heuristics). We will not mask the environment | M | **Critical** | Test early, at M13, with a minimal x86-64 Proton + EAC sample if one is available. Report honestly. SteamAC Lite reports success without masking **[R]** | M13 |
| R-EAC-4 | VRChat's VM policy is "unsupported, but we don't mind". Policy or EAC behaviour can change and affect accounts | M | H | Document clearly for users. Never spoof | ongoing |
| R-EAC-5 | Long-session integrity checks interacting with FEX's code cache and SMC handling (a DEP check reported on another title) | M | M | Long-session soak tests in M13 | M13 |

## Graphics and remoting

| ID | Risk | L | I | Mitigation / next step | Retire by |
|---|---|---|---|---|---|
| R-SEC-1 | The guest controls GPU addresses in DXMT argument buffers. CPU-side protocol checks do not establish which memory submitted GPU work can access | — (inherent) | H | **2026-12-13:** ADR-0015 provides one sandboxed executor per guest GPU context. Per-process GPU memory isolation is unverified. The sandbox leaves Mach services and IOKit unrestricted | M15 |
| R-SEC-2 | **Retired 2026-12-12 (ADR-0014):** airconv now runs in the guest; the host never parses DXBC. Was: airconv/LLVM 15 parses guest-supplied DXBC on the host | — | — | — | M10 |
| R-SEC-3 | DXMT Unix functions assume trusted arguments (for example, enum values cast directly to Metal enums), and Metal itself does not bound-check on release builds: out-of-range binding indices, missing pipelines and oversized counts crash the process, and `getCString` writes past its limit **[V]** ([measurements](measurements/2026-12-13-f2-airconv.md)) | M | M | **Mitigated 2026-12-13:** every enum, count and descriptor Metal was seen to crash or assert on is validated (generated tables plus `formats.rs`, `v1/state.rs`); `vfm-gpu-fuzz` (F2) runs hostile call sequences against the executor. Remaining: classes F2 has not reached; GPU-side out-of-bounds access stays R-SEC-1 | M10 (fuzz each release) |
| R-TECH-1 | **Measured 2026-12-11 (M9):** 0.2–0.6 µs warm (host polling), 36–132 µs cold (doorbell). Was: synchronous round-trip latency over virtio-gpu (doorbell → host thread → fence → guest wake-up) is too high for calls DXMT makes synchronously (`newBuffer`, `newTexture`, pipeline creation, compile) | M | H | Measure P1. Client-side pooling, prefetching of buffers, asynchronous pipeline compilation where DXMT allows. DXMT patches to batch creations if needed | M8/M10 |
| R-TECH-2 | **Mitigated for kernel 7.3.6-vfm** (size check enforces alignment, M4). Was: the guest kernel places host-visible blobs without honouring the 16 KiB `blob_alignment` (SteamAC carries a kernel fix **[R]**) | M | M | Check the upstream kernel version. Carry a minimal kernel patch, or use the 4 KiB IPA granule (macOS 26) | M8 |
| R-TECH-3 | **Retired 2026-12-11** (gpu/tests/shm-spike: one shm object, two mappings; hv_vm_map OK, no-copy MTLBuffer OK, GPU/CPU writes coherent across both views, 4 MiB, 0 mismatches; cross-process fd passing still to be exercised by T1). Was: `hv_vm_map` of memory that is also mapped in the executor process (shm/mach memory entry), and `newBufferWithBytesNoCopy` over that memory, are unverified | M | H | Early spike in M8. Fallback: executor in-process for the first release (weaker isolation, documented) | M8 |
| R-TECH-4 | libkrun has no extension point for custom virtio-gpu contexts. Our patch (E2) may not be accepted upstream | M | M | Keep the patch small and generic. Propose it upstream with an `Assisted-by:` trailer. Carry it locally meanwhile | M8 |
| R-TECH-5 | DXMT's unix-call table changes between versions, so the client must be updated per pin | H | L | Our own opcode space. Per-version mapping table. CI check that the table length and names match the pinned DXMT | M10 |
| R-PERF-1 | Under x86-64 Proton the DXMT front end is FEX-translated. CPU-bound in draw-heavy VRChat worlds? | M | H | Measure. Thunk the client. Consider Approach B for hot paths (remoting-boundary) | M18 |
| R-PERF-2 | **Shader/pipeline compile stutter.** VRChat loads new avatar and world shaders continuously, at ~50-100 ms per Metal pipeline **[R]** | H | H | Asynchronous compilation where DXMT supports it, content-addressed host caching of AIR and Metal pipeline data, and pre-warming of popular shaders | M13/M18 |
| R-COMPAT-1 | DXMT feature gaps relevant to VRChat avatars: no stream output **[R]**; geometry and tessellation shader emulation paths; `ID3D11Fence` unsupported (Unity logs it and continues **[R]**) | M | H | Test a corpus of VRChat-like shaders in M11. Report upstream (human-authored, ADR-0011) | M11/M13 |
| R-COMPAT-2 | Presentation: frame pacing, VRR, window resize and fullscreen, and cursor visibility with the game layer over the guest scanout | M | M | IOSurface swapchain and an app compositor that draws the cursor. Test resize, fullscreen and Retina scaling | M15 |

## Platform and environment

| ID | Risk | L | I | Mitigation / next step | Retire by |
|---|---|---|---|---|---|
| R-ENV-1 | Native ARM64 Linux Steam client is officially unsupported outside Steam Frame **[R]**. The x86-64 client under FEX costs CPU | M | M | Evaluate both in M12. Keep the choice switchable | M12 |
| R-ENV-2 | ARM64 Steam installs VRChat's Android build by default **[R]** | H | M | Force the Proton compatibility tool for app 438100 via Steam's config (`CompatToolMapping`) and verify the depot | M13 |
| R-ENV-3 | Guest display stack: Steam's UI (CEF) and Wine need a compositor and X11/Wayland without Venus/Vulkan, so software rendering only for the UI | M | M | Choose a small wlroots kiosk compositor (pixman) + Xwayland in M12. Measure CPU | M12 |
| R-ENV-4 | **Mostly retired 2026-12-12:** our virtio-snd device (patches/libkrun/0002) with a CoreAudio backend: VRChat plays through the Mac's speakers and records from its microphone **[V]**. Open: latency not measured; microphone permission belongs to the app that starts the VM (Terminal today, the macOS app in M15). Was: no virtio-snd in upstream libkrun; VRChat requires voice | M | M | Implement virtio-snd + CoreAudio backend (separate work item). Test latency | M13/M15 |
| R-ENV-5 | Networking: VRChat (Photon) uses UDP. TSI and virtio-net options differ in UDP and NAT behaviour | M | M | Test both in M12 | M12 |
| R-ENV-6 | Video players in VRChat worlds (AVPro/Unity video through Proton's media stack) are reported broken or fragile **[R]** | H | M | Out of scope until M13 passes. Then investigate GStreamer and Media Foundation in Proton | after M13 |
| R-ENV-7 | **Retired 2026-12-11** (M4: per-thread TSO via libkrun's kernel fork, litmus 332 → 0). Was: TSO availability: per-thread needs out-of-tree kernel patches (Asahi). Whole-VM EnTSO (macOS 15+) slows native ARM64 guest code | L | M | Evaluate both in M4 | M4 |
| R-ENV-8 | Memory on 8 GB Macs: guest RAM + Steam + VRChat + executor + Metal resources | M | H | Dynamic sizing from `hwprobe`, balloon/free page reporting (`krun` balloon device **[V]**), measurement on an 8 GB Mac | M17 |
| R-ENV-9 | Only one test machine (M1 Max, macOS 26.6). Other generations are untested | H | M | Community test matrix (M17). Avoid generation-specific assumptions (families come from the capability block) | M17 |

## GPU path (added 2026-12-12)

| ID | Risk | L | I | Mitigation / next step | Retire by |
|---|---|---|---|---|---|
| R-GPU-1 | Guest-supplied AIR reaches Metal's compiler service via `newLibrary` (DXBC is translated in the guest since ADR-0014) | M | H | The executor runs in a sandboxed process (ADR-0015). This limits the executor's CPU-side access. Metal still compiles and executes guest-controlled shaders | M15 |
| R-GPU-2 | The DXMT shader cache is shared by every guest process (one host directory, names hashed from guest-chosen strings): a guest can fill or poison it for its other processes | L | M | One cache directory per VM; size limit; clear with the image | M14 |
| R-GPU-3 | **Retired 2026-12-12:** arena ranges come back when Metal frees the buffer (dealloc hook on the MTLBuffer, `ARENA_RECLAIM`, coalescing free list in the client); churn test: 2000 × 1 MiB buffers in one 64 MiB arena **[V]**. **2026-12-13:** memory itself is given back too: idle arenas go back to the host (`ARENA_UNREGISTER`, then the blob is destroyed; one spare kept), blob memory is reference counted on the host (unmapped when the guest's blob, the executor's arena and every Metal buffer on it are gone; libkrun removes the guest mapping first, patch 0003), and a guest process's Metal objects are released when its context ends: VRChat's 344 MB go back to 0 when it exits **[V]** ([measurements](measurements/2026-12-13-f2-airconv.md)). Was: buffer arenas were never reclaimed | — | — | — | M18 |
| R-MEM-1 | **Mitigated 2026-12-13:** guest memory was never returned to macOS: with no balloon device, every page the guest touched stayed in `vfm-vmm` (a VRChat session reached the whole 24 GiB plus GPU blobs, mostly compressed or swapped on the Mac). Now free page reporting (virtio-balloon, libkrun `Replace` mode) returns freed pages, and `vfm-cache-trim` keeps the guest's file cache at 4 GiB ([measurements](measurements/2026-12-13-guest-memory.md)). Remaining: memory the game itself holds; the task ledger counts ~11 GB more than the VM objects hold **[I]** | — | — | Measure a session changing worlds | M18 |
| R-GPU-4 | Creations allowlisted as asynchronous (command buffers, encoders, views, fences, samplers, depth-stencil states) assume success; a nil result surfaces later as rejected handles | L | M | Errors are logged under `VFMG_DEBUG`; move a call off the allowlist if seen | M18 |
| R-GPU-5 | The input agent listens on guest port 7002 (reachable only through the NAT forward on the Mac's 127.0.0.1) and injects any events it receives into the guest X server | L | L | Host-side only consumer; move to virtio-input with the macOS app | M15 |

## Legal and process

| ID | Risk | L | I | Mitigation | Retire by |
|---|---|---|---|---|---|
| R-LIC-1 | Distribution of GPL components (kernel, BusyBox) and LGPL components (DXMT, glibc, Wine) requires source availability | — | M | [licensing.md](licensing.md) obligations checklist before any binary release | first release |
| R-LIC-2 | DXMT forbids AI-generated upstream contributions, so fixes we need may not reach upstream | H | L | Local patch set. A human writes upstream submissions (ADR-0011) | ongoing |
| R-LIC-3 | Accidental redistribution of proprietary Steam, VRChat or EAC files in images or caches | L | H | Never build images containing them. `.gitignore` covers `steamapps`, `userdata`, `*.img`. Release checklist | first release |
