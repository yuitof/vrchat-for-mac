# M10: DXMT integration plan

Status: **done** for x86-64 guests (2026-12-12; results in
[measurements/2026-12-12-m10-m13.md](measurements/2026-12-12-m10-m13.md)). Started 2026-12-11. Prerequisites M6–M9 are done
([roadmap](roadmap.md)). This document is the working plan; update it as parts land.

## Goal

A D3D11 program running under Proton in the guest renders on the Apple GPU. The stack:

```
D3D11 app ─ DXMT PE DLLs (d3d11/dxgi/d3d10core/winemetal.dll, x86-64) ─ __wine_unix_call
  ─ winemetal.so = vfm-gpu client (x86-64 Linux ELF, ours) ─ virtio-gpu ─ provider
  ─ executor: decode + validate (schema) ─ DXMT's Unix-side Metal functions ─ Metal
  (shaders: DXBC → AIR by airconv in vfm-airconv, a native helper in the guest; ADR-0014)
```

## Parts

| Part | What | Status |
|---|---|---|
| A | Toolchain: mingw-w64, meson, ninja, cmake (Homebrew); LLVM 15.0.7 static arm64 (`scripts/build-llvm15.sh`) | ✅ (79 static libraries in build/llvm15/install). Superseded by ADR-0030: no LLVM is compiled |
| B | Wine pieces for DXMT's cross build: x86-64 PE import libs (`libwinecrt0.a`, `libntdll.a`, `libdbghelp.a`) from the WineHQ 11.0 release tarball (Proton 11's base; Proton's git tree lacks generated sources), built in an arm64 Linux container (`scripts/build-wine-pieces.sh`); `winebuild` compiled natively for macOS from the same sources | ✅ |
| C | DXMT x86-64 PE DLLs, pinned DXMT + `patches/dxmt/`, `-Dwine_builtin_dll=false` (Proton loads d3d11/dxgi/d3d10core as native DLLs; winemetal.dll stays builtin) — `scripts/build-dxmt-pe.sh` | ✅ |
| D | Build DXMT's Unix-side Metal functions for arm64 macOS as a dylib (LGPL, dynamically loaded, ADR-0011) | ✅ `scripts/build-dxmt-host.sh` builds `winemetal_noairconv.dylib` for the executor and the full native DXMT build for reference tests |
| E | **Protocol v1: winemetal call forwarding** (below) — schema, generator, host dispatcher (`gpu/executor/src/v1.rs`, `v1/special.rs`) | ✅ 146 calls classified as schema-driven, special, guest-local (airconv), host-implemented, or forbidden. Handles are typed and `check()` audits DXMT's Unix side for pointers hidden in integer fields |
| F | Guest `winemetal.so`: the client (`gpu/client`) + virtio-gpu transport + Wine unixlib table, x86-64 and aarch64 (`gpu/client/guest/build.sh`) | ✅ |
| G | Tests: D1 (host loop), G3 (guest without Wine), D2/P2 (D3D11 under Proton + FEX), W1 (ring wrap); DXMT's own tests and ARM64EC not yet | 🔜 |

## Host-side development loop

DXMT's native build gives a complete D3D11-on-Metal stack for macOS. Protocol v1 is developed
and tested on the host first: a D3D11 test program (offscreen render + readback, no window) links
native `d3d11.dylib`, whose `winemetal` thunk layer is rebuilt with `WINE_UNIX_CALL` routed to our
marshalling client → protocol (T0/T1) → executor → DXMT's real unix functions → Metal. The same
client code then becomes the guest `winemetal.so` (part F). Reference results come from the same
test against unmodified native DXMT.

Reference result (2026-12-11): `gpu/tests/d3d11-triangle` (HLSL → DXBC with vkd3d-compiler 1.19,
offscreen draw, staging copy, Map, analytic check) against unmodified native DXMT: device at
feature level 11_0 on the Apple M1 Max, 20,200 interior pixels, max error 1/255, 0 mismatches —
PASS. (D3D11's default rasterizer culls the shared counter-clockwise test triangle; the test sets
`CULL_NONE`.)

## Protocol v1: winemetal call forwarding (design)

DXMT's unix-call ABI at `v0.81`: 146 calls, 64 params structs (39 with guest pointers), nested
pointer-carrying structs (`WMTBufferInfo`, `WMT*PipelineInfo`, `WMTFunctionConstant`,
`WMTCaptureInfo`) and ~70 `wmtcmd_*` command records (measured with a parser over
`winemetal_thunks.h` / `winemetal.h`).

**Wire form.** One message per unix call: opcode `0x1000 + n` where `n` is *our* stable call id
(a name → id table, independent of DXMT's index), body = the params struct with every pointer
field replaced by an *extent* `(kind, offset, length)` into the message's trailing data or an arena,
followed by that data (nested structs, arrays, strings). Command lists are flattened records, as in
the PoC.

**Schema.** A table (source of truth, checked into `gpu/proto/`) describes, per params struct and
nested struct, each field as one of:

| Kind | Host action |
|---|---|
| `value` (with optional enum whitelist / range) | copy after range check |
| `handle_in(type set)` | table lookup; type, generation, state checked; replaced by the Objective-C object |
| `handle_out(type)` | the client pre-assigns the handle; the host registers DXMT's returned object under it |
| `ptr_in(struct S | bytes(len field) | string(max))` | extent validated, copied to private memory, pointer replaced |
| `ptr_out(bytes(len field))` | private buffer, copied back into the reply |
| `ptr_inout(struct S)` | both |
| `cmd_list(render | compute | blit)` | flattened records, each record validated by its own schema |
| `memory(arena)` | `WMTBufferInfo.memory`: arena extent (client-side allocation from shared arenas) |
| `forbidden` | message rejected (Mach ports, bootstrap names, guest file paths, capture outside debug) |

Generation: a script reads the schema plus DXMT's headers, checks that every field of every struct
is classified (CI fails on DXMT updates that add unclassified fields), and emits the C client
marshallers and the Rust validators/translators. Handle types come from the creating call (e.g.
`MTLDevice_newBuffer.ret` → `Buffer`).

**Host-implemented calls** (not delegated to DXMT's unix side): `CreateMetalViewFromHWND` /
`ReleaseMetalView` / `MetalLayer_*` / `MetalDrawable_texture` (presentation surfaces → IOSurface
swapchain, M15), `MTLSharedEvent_setWin32EventAtValue` / `SharedEventListener_*` (event mirror +
guest notification), `WMTGetOSVersion` and display queries (capability block), cache calls with a
host-chosen path. **Rejected:** `WMTBootstrapRegister/LookUp`, guest Mach ports
(`newSharedTexture` with a port, `newSharedEventWithMachPort`, `createMachPort`),
`WMTSetMetalShaderCachePath` from the guest, capture manager outside debug builds.

**VSync.** The executor adds the actual window display's refresh rate to the existing
`WMTQueryDisplaySettingForLayer` reply. AppKit screen and display configuration notifications
update that rate on the main thread. The local DXMT patch uses it to convert DXGI's `SyncInterval`
to a Metal presentation duration every frame. DXMT uses its Windows display mode if the reply
has no host rate and still honors an explicit `d3d11.preferredMaxFrameRate` override.
[Apple Metal presentation timing](https://developer.apple.com/documentation/metal/mtlcommandbuffer/present%28_%3Aafterminimumduration%3A%29?language=objc)

**Window resolution.** The same display query carries the Mac content view's backing pixel
dimensions. When the size changes, windowed D3D11 requests a normal Win32 window resize and
lets the app resize its swapchain. AppKit samples after a live resize to avoid reallocating
the swapchain for every intermediate size. The guest can request a new window size or fullscreen
state through the same layer query. DXMT forwards DXGI fullscreen mode changes and observes the
Win32 client rectangle and borderless style. Host-requested Win32 sizes are suppressed during
that observation. AppKit handles fullscreen transitions and reports their completion to DXMT.
DXGI tracks the mode requested by the application separately. A game that uses a windowed
swapchain in a borderless window can reaffirm windowed mode without exiting macOS fullscreen.
When the focused VRChat window's borderless style differs from the completed Mac fullscreen
mode, DXMT uses Alt+Enter once so VRChat can update its own setting. The resulting Win32
size change is suppressed until the shortcut settles, then DXMT reapplies the Mac window size.
[Unity Screen API](https://docs.unity3d.com/6000.0/Documentation/ScriptReference/Screen.html)

In windowed mode, AppKit caps the frame to the window's current screen's visible area. If a
move or display reconfiguration leaves an existing frame oversized, it fits the frame to the
new area while preserving the window's proportions. VRChat receives the fitted backing size.
Native fullscreen uses the display's fullscreen area. VRChat can choose its own fullscreen
render resolution. The Metal layer fills the window when the render and window proportions
match. A different aspect ratio leaves black bars around the centered render area, and
pointer coordinates use that same area.
[AppKit window maximum size](https://developer.apple.com/documentation/appkit/nswindow/maxsize)

At boot, `vfm-vmm --vnc` sizes the Xvnc desktop from the active displays. `--geometry` overrides
the startup size. When a Mac game window moves between displays, the single Xvnc output
follows the destination display's usable fullscreen resolution even if another Mac app has
keyboard focus. The guest agent adjusts both the output mode and framebuffer and reports the
applied dimensions. DXMT synchronizes Wine's display mode before requesting the Win32 client
resize. Native fullscreen reports its completed state once the guest mode has been acknowledged.
Dragging a window edge on the same display keeps the guest monitor mode steady.
[AppKit backing coordinates](https://developer.apple.com/documentation/appkit/nsview/converttobacking%28_%3A%29-4ra9y?language=objc)

**Round trips.** Calls returning only handles are asynchronous (client-assigned handles); calls
returning GPU addresses / resource ids / compile results / queries are synchronous (measured cost:
0.2–0.6 µs warm, M9). `MTLSharedEvent_signaledValue` reads the event mirror.
