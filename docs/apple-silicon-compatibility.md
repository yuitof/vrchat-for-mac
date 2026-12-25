# Apple silicon and macOS compatibility

Status: runtime tested on Apple M1 Max. Other configurations await M17 hardware testing.
Labels: **[V]** verified (SDK header, source, or measured), **[R]** reported, **[I]**
inference.

## 1. Tested configurations

| Mac | Chip | RAM | macOS | What was tested |
|---|---|---|---|---|
| development machine | Apple M1 Max (8P + 2E) | 64 GiB | 26.6 (25G5028f) | M9 guest GPU, M11 x86-64 Proton D3D11 samples and P2, and M13 VRChat desktop home world. [Runtime measurements](measurements/2026-12-13-m11-m18.md) |

`tools/hwprobe` output on that machine (abridged) **[V]**:

- Host page size: 16384.
- Hypervisor: supported, 128 address spaces. IPA size 1 TiB with a 4 KiB granule, 4 TiB with
  16 KiB.
- Metal: families `apple7, mac2, metal3, metal4`. Argument buffers tier 2. BC textures yes. MSAA 8×
  no. Unified memory. Recommended working set 51.8 GiB. `maxBufferLength` 38.9 GiB.
- CPU features: `FEAT_SME` 0, `FEAT_LSE2` 1, `FEAT_AFP` 0, `FEAT_BF16` 0.
- Displays: built-in Retina display at 120 Hz with EDR up to 16×, and two external 60 Hz displays.
- Volume: sparse files supported, case-insensitive.

## 2. Minimum macOS version

| Requirement | Needs | Source |
|---|---|---|
| libkrun on macOS | 14 (Sonoma) | `external/libkrun/docs/building.md:105` **[V]** |
| krunkit | 14 | `external/krunkit/README.md:6` **[V]** |
| HVF configurable IPA size | 13 | `hv_vm_config.h:23-65` **[V]** |
| HVF EL2, PMU config, GIC APIs | 15 | `hv_vm_config.h:72-107`, `hv_gic_*.h` **[V]** |
| **HVF `ACTLR_EL1` EnTSO** (TSO for FEX without a kernel patch) | **15** | `hv_vcpu_types.h:340-346` **[V]** |
| HVF 4 KiB IPA granule | 26 | `hv_vm_config.h:113-143` **[V]** |
| DXMT Metal 3.2 behaviour | 15 (3.1 on 14) | `external/dxmt/src/dxmt/dxmt_device.cpp:39-43` **[V]** |
| DXMT residency sets | 15 (`@available(macOS 15)`) | `winemetal_unix.c:2938-2971` **[V]** |
| Metal 4 GPU family | 26 | `MTLDevice.h:255` **[V]** |
| DXMT build | Xcode 16+ (Metal toolchain), macOS 14+ to build | `docs/DEVELOPMENT.md` **[V]** |

**Decision (ADR-0009, provisional): macOS 15 minimum.** macOS 26-only features (4 KiB IPA granule,
Metal 4) are used opportunistically after runtime checks. Check 15.x specifics such as the GIC and TSO
behaviour on a macOS 15 machine in M17.

## 3. Hardware differences that matter

| Area | Varies by | How we handle it |
|---|---|---|
| GPU family | M1 = Apple7, M2 = Apple8, M3/M4 = Apple9, M5 = Apple10 **[R]** (mapping from Apple's feature tables; only Apple7 measured) | Never assume a family. The executor reports `supportsFamily` results in the capability block, and DXMT already branches on Apple7/8/9 (`dxmt_format.cpp`, `d3d11_pipeline_ts.cpp`). Feature level 11_1 needs Apple7, which every Apple silicon Mac has **[V]** (`d3d11.cpp:59`) |
| Hardware ray tracing, mesh shading performance, dynamic caching | M3+ **[R]** | not required by D3D11. No dependency |
| SME | M4+ (`FEAT_SME`) **[R]**. SteamAC's libkrun carries an "SME mask for M4" **[R]** | Detect `hw.optional.arm.FEAT_SME`. Make sure the guest does not see an unsupported SME configuration (M17) |
| CPU core counts (P/E) | 8 to 32 cores | vCPUs = P-cores − 2, between 6 and 8, by default; Settings allows 6 up to all cores (ADR-0038). VRChat did not start with 4 **[V]**. vCPU threads run with user-interactive QoS so performance cores are preferred (`patches/libkrun/0004`) |
| Unified memory | 8 GB to 192 GB+ | Guest RAM is 8, 16 or 24 GiB by default, so that 8 GiB stay for macOS, and 32 GiB on a Mac with more than 64 GB; Settings allows 8 GiB up to all of the Mac's memory, which is a limit and not reserved (ADR-0038). VRChat did not start with 4 GiB **[V]**. A Mac with 8 GB gets a guest of 8 GiB, which relies on macOS's own swap and is untested **[I]**. The home world fits in 8 GiB with zram **[V]**; busy instances have needed more than 12 GiB. Blob arenas are accounted separately from guest RAM |
| IPA size | 1 TiB (4 KiB granule) and 4 TiB (16 KiB) on M1 Max **[V]**; may differ elsewhere | Query `hv_vm_config_get_max_ipa_size` at runtime |
| TSO | all Apple silicon CPUs implement the TSO mode **[R]**. HVF exposes the bit from macOS 15 **[V]** | Required for FEX performance. Without it FEX falls back to slower ordering emulation |
| Displays | refresh rate (60/120 Hz ProMotion), scale, EDR | Read `NSScreen`. Size the guest scanout and DXMT surfaces from the window's backing pixels. Honour the max FPS |
| Storage | free space, case sensitivity, APFS sparse-file support | Check before creating `system.img`. Sparse files are required |

## 4. Runtime detection plan

The app runs the probe logic of `tools/hwprobe` at launch (ported into the app) and:

1. Refuses to start below macOS 15 or without `kern.hv_support`.
2. Sizes vCPUs and RAM from core counts and memory.
3. Selects TSO mode (whole-VM EnTSO or guest per-thread) from macOS version and the guest kernel
   capability.
4. Passes GPU capabilities to the executor, which publishes them to the guest (PoC spec §7).
5. Logs the probe output with every run (local only) for compatibility reports.

## 5. Limitations to document for users (initial)

- Desktop mode only. Headsets are a separate future objective.
- Runtime coverage currently includes one M1 Max on macOS 26.6.
- Some VRChat avatar shaders may render incorrectly because of DXMT gaps (stream output, for example).
- First-time shader compilation causes stutter.
