# Choosing the GPU remoting boundary

Status: analysis and decision (ADR-0002 in [decisions](../decisions.md)). It builds on
[DXMT internals](dxmt-internals.md). Labels: **[V]** verified in source, **[R]** reported by a
third party, **[I]** inference or estimate to be measured.

This records the original boundary comparison. The running implementation places airconv in the
guest (ADR-0014) and runs the Metal executor in a separate host process for each guest GPU context
(ADR-0015). See [architecture](../architecture.md) for the deployed path.

## Candidates

### A1: DXMT unixlib boundary (winemetal unix-call table) (**chosen**)

```
Linux guest (inside Proton):
  VRChat ─ d3d11.dll/dxgi.dll (DXMT front end + core, PE) ─ winemetal.dll (PE thunks)
        └─ __wine_unix_call ─ winemetal.so  ← our remoting client (replaces DXMT's Mach-O unixlib)
VM boundary: virtio-gpu context (shared-memory rings in host-visible blobs + doorbell/fence)
macOS host:
  executor: decode → validate → translate handles → DXMT's own Unix-side Metal functions + airconv
  → Metal → Apple GPU; presentation into the app window
```

### A2: a deeper DXMT-internal interface

For example `dxmt::CommandQueue` chunks or the `dxmt::` allocation and encoding classes. Rejected.
These are C++ classes with templates, `std::function` and reference counting. They are compiled into
the PE DLLs (`src/dxmt/*.hpp`), have no stable ABI, and would cross a PE/ELF boundary as well as the
VM. Every DXMT update would break the boundary. **[V]** (structure); **[I]** (maintenance cost).

### B: Direct3D 11 API remoting

```
Linux guest: VRChat ─ d3d11.dll/dxgi.dll forwarding front end (serialises COM calls)
VM boundary: virtio-gpu
macOS host:  D3D11 receiver ─ DXMT native build (Mach-O d3d11 + dxmt core + winemetal) ─ Metal
```

DXMT has a native build mode (no Wine; `src/nativemetal/wineunixlib.h` turns `WINE_UNIX_CALL` into
a direct call), so a host-side D3D11 receiver could reuse DXMT entirely. **[V]**

## Comparison

| Criterion | A1: unixlib boundary | B: D3D11 API boundary |
|---|---|---|
| **Interface size** | ~145 C calls with packed, fixed-width params (`winemetal_thunks.h`, `pack(8)`) **[V]** | ID3D11Device(1-5), ID3D11DeviceContext(1-4), ~20 resource/view/state interfaces, IDXGIFactory/Adapter/Output/SwapChain(1-4), queries, D3D11On12 and interop: several hundred methods plus COM identity, refcounts and private data **[I]** |
| **Guest implementation complexity** | Moderate. Flatten command lists and rewrite handles and pointers. One serialiser per params struct. | High. A full COM implementation of D3D11/DXGI whose semantics must match DXMT exactly: `Map`/`Unmap` memory, `GetData` polling, `CheckFormatSupport`, swap chain modes, deferred contexts. |
| **Host implementation complexity** | Validation and translation layer. Reuses DXMT's Unix functions and airconv. | Receiver plus the full DXMT native front end. Reuse is high, but the host then runs ~35k lines of D3D11 logic on guest-controlled input. |
| **API compatibility** | Whatever DXMT supports. D3D11 behaviour is unchanged because the D3D11 code is unchanged. | The same in principle. Any mismatch in the forwarding layer adds bugs DXMT does not have. |
| **Boundary crossings per frame** | Low. One `encodeCommands` per encoder pass, plus present and commit, plus creations, which are rare after warm-up. Draws are batched by DXMT already (`winemetal.h:1182-1232`). **[V]** | High. Every D3D11 call, thousands per Unity frame. Can be asynchronous, but `Map(WRITE_DISCARD)` per dynamic constant buffer needs a shared-memory renaming protocol. **[I]** |
| **Synchronous round trips** | Avoidable for creations (client-assigned handles), retain/release, and event polling (shared-memory mirror). Remaining: `gpu_address`/`gpu_resource_id`-returning creations, airconv compile results, readbacks. | `Map(READ)`, `GetData`, `CheckFeatureSupport`, `CreateTexture2D` failures, swap chain `GetBuffer`, and so on. More query-style calls. |
| **CPU translation overhead (x86-64 Proton, required for EAC)** | DXMT front end and our client run under FEX. SteamAC's measurement of x86-64 vs ARM64EC Proton (Wine *and* DXMT translated vs native): ~16% more VM CPU in one Unity title **[R]**. That figure is an upper bound on the DXMT-front-end share. | Only the thin forwarder runs under FEX, and the DXMT front end runs natively on the host. Lower guest CPU per draw **[I]**, but the per-call serialisation volume is higher. |
| **CPU translation overhead (ARM64EC Proton)** | DXMT front end native (ARM64X build) **[V]** | Same |
| **Resource management** | Buffers are created by the client in shared arenas, and DXMT already accepts substituted memory (`WMTBufferInfo.memory` in/out). One small DXMT patch is needed. **[V]** | Every mappable D3D11 resource needs a guest mapping. Re-implements DXMT's allocation strategy across the boundary. |
| **Shader handling** | DXBC goes to the host airconv, results are cached on the host, and only reflection data returns to the guest. | Same. |
| **Host attack surface** | Validation layer, then a narrow Metal call layer and airconv. Accepts the guest-controlled GPU addresses inherent to DXMT ([DXMT internals §3.4](dxmt-internals.md)). | Whole D3D11 implementation fed by guest data. Same GPU-address exposure, because DXMT still encodes argument buffers, now on the host from guest-chosen offsets. |
| **Upstream tracking** | The unix-call table changes between DXMT versions (indices, a `NULL` slot at index 83). The client is versioned per DXMT pin, and the protocol uses our own stable opcodes. | The D3D11 API is frozen. Changes are in host DXMT only. |
| **Expected performance** | Close to in-process DXMT plus transport latency per crossing. SteamAC's implementation of the same boundary: ~117 FPS (display-limited) vs ~41 FPS for DXVK→Venus on an M1 Max **[R]**. | Unknown. Higher crossing volume. Possibly lower guest CPU under FEX. |

## Decision

**A1, remoting at DXMT's unixlib boundary.** It has the smallest interface, the lowest crossing
frequency because DXMT batches encoder work, the most reuse (DXMT front end unchanged, DXMT Unix
functions and airconv reused on the host), and the smallest host attack surface. A third party's
implementation of the same boundary already shows it is viable. We implement our own protocol, handle
model, validation and transport rather than reuse theirs (see [SteamAC study](steamac-study.md)).

Revisit if profiling (roadmap M18) shows that the FEX-translated DXMT front end dominates frame CPU
under x86-64 Proton. Mitigations in order of cost:

1. Run the remoting client natively through a FEX host thunk. FEX ships a thunk generator and host
   thunks for libGL, libvulkan, libdrm and others (`external/FEX/ThunkLibs/`) **[V]**.
2. Use ARM64EC Proton for titles without EAC.
3. Approach B for selected hot calls only.

## What "independent implementation" covers

Taken from DXMT (LGPL-2.1-or-later): the D3D11 front end, the `dxmt` core, `winemetal.dll` thunks,
the Unix-side Metal functions, and airconv.

Written by us (MIT): the guest client `winemetal.so` replacement, the wire protocol, the virtio-gpu
context type in the VMM, the host executor (decoder, validator, handle tables, memory arenas,
scheduling, presentation, event delivery), and the shader cache policy.

Not used: SteamAC's `wmtr` code, protocol or headers.
