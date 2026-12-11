# M10: DXMT integration plan

Status: **in progress** (started 2026-12-11). Prerequisites M6–M9 are done
([roadmap](roadmap.md)). This document is the working plan; update it as parts land.

## Goal

A D3D11 program running under Proton in the guest renders on the Apple GPU. The stack:

```
D3D11 app ─ DXMT PE DLLs (d3d11/dxgi/d3d10core/winemetal.dll, x86-64) ─ __wine_unix_call
  ─ winemetal.so = vfm-gpu client (x86-64 Linux ELF, ours) ─ virtio-gpu ─ provider
  ─ executor: decode + validate (schema) ─ DXMT's Unix-side Metal functions + airconv ─ Metal
```

## Parts

| Part | What | Status |
|---|---|---|
| A | Toolchain: mingw-w64, meson, ninja, cmake (Homebrew); LLVM 15.0.7 static arm64 (`scripts/build-llvm15.sh`) | ✅ (79 static libraries in build/llvm15/install) |
| B | Wine pieces for DXMT's cross build, from Proton's pinned Wine source (`ValveSoftware/wine` at Proton's submodule commit): x86-64 PE import libs (`libwinecrt0.a`, `libntdll.a`, `libdbghelp.a`) built in a Linux container; `winebuild` built natively for macOS. Not the prebuilt binary Wine that DXMT's CI downloads (not reproducible from source here) | todo |
| C | DXMT x86-64 PE DLLs, pinned DXMT + `patches/dxmt/` (staging-allocator fix, [DXMT internals §3.3](research/dxmt-internals.md)) | todo |
| D | Host library: DXMT's `winemetal_unix.c` + `cache.c` + airconv built for arm64 macOS as a dylib (LGPL, dynamically linked, ADR-0011), called by the executor after validation | ✅ `scripts/build-dxmt-host.sh`: DXMT's native build → `winemetal.dylib` (exports `__wine_unix_call_funcs`, airconv on LLVM 15) plus native `d3d11/dxgi/d3d10core.dylib` |
| E | **Protocol v1: winemetal call forwarding** (below) — schema, generator, host dispatcher | extractor done (`gpu/proto/gen/extract_winemetal.py` → `gpu/proto/winemetal_calls.json`: 146 table entries, all resolved to PE thunks; all 145 calls classified in `gpu/proto/gen/winemetal_schema.py`, verified against the headers with 0 problems: 90 schema-driven (138 input handles, 14 output handles, 10 input / 7 in-out structs, byte/string/array transfers), 18 special (airconv, encodeCommands, binary archives, DispatchData), 29 host-implemented, 8 forbidden); generators next |
| F | Guest `winemetal.so` (x86-64 Linux ELF; aarch64 for ARM64EC tests) generated from the schema | todo |
| G | Tests: DXMT's own tests and a mingw-built D3D11 triangle under Proton (ARM64EC first, then x86-64 + FEX); schema fuzzing | todo |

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

**Round trips.** Calls returning only handles are asynchronous (client-assigned handles); calls
returning GPU addresses / resource ids / compile results / queries are synchronous (measured cost:
0.2–0.6 µs warm, M9). `MTLSharedEvent_signaledValue` reads the event mirror.
