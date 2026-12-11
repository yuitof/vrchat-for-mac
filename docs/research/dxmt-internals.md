# DXMT internal interfaces

Status: research findings. Studied revision: DXMT `ca4f7fb1865e8b5bf4e09026ed1763898b2e6709`
(tag `v0.81`, 2026-12-08), fetched by `scripts/fetch-deps.sh dxmt`. Paths below are relative to
`external/dxmt/`. Labels: **[V]** verified in source at that revision, **[R]** reported by a
third party and not verified by us, **[I]** our inference.

## 1. Components and sizes

| Directory | Role | Runs where (stock Wine on macOS) | Lines* |
|---|---|---|---|
| `src/d3d11`, `src/d3d10`, `src/dxgi` | Direct3D 11/10 and DXGI COM front end | Windows PE DLLs | 19.1k / 3.1k / 1.7k |
| `src/dxmt` | Metal-oriented core: command queue, contexts, allocators, presenter, formats | linked into the PE DLLs | 13.2k |
| `src/airconv` | DXBC (SM 5.0) → Metal AIR (LLVM IR) shader compiler, LLVM 15 | Unix side (Mach-O) | 29.1k |
| `src/winemetal` | `winemetal.dll` (PE thunks) and `unix/winemetal_unix.c` (Mach-O, calls Metal) | both | 9.6k |
| `src/d3d12` | experimental D3D12 | PE | 11.9k |
| `src/nvapi`, `src/nvngx` | NVIDIA API stubs | PE | 1.7k |

\* `wc -l` over `*.c*`, `*.h*`, `*.m*` per directory. **[V]**

License: LGPL-2.1-or-later since after v0.80; MIT up to v0.80 (`LICENSE`, `LICENSE.OLD`). **[V]**
`AGENTS.md`: *"AI must not be used to generate code for contributions to this project."* **[V]**
That rules out upstreaming AI-written patches. See [licensing](../licensing.md).

## 2. The PE/Unix boundary is the Metal boundary

DXMT runs on Wine's PE/Unix split. The D3D11 front end, the `dxmt` core and `winemetal.dll` are
Windows PE code. Every Metal operation goes through `winemetal.dll`, whose exports pack their
arguments into a params struct and call `WINE_UNIX_CALL(code, params)`
(`src/winemetal/winemetal_thunks.c:13-17`, 136 call sites; `airconv_thunks.c`, 12 call sites).
The Unix side dispatches through a function table **[V]**:

- `src/winemetal/unix/winemetal_unix.c:3184`: `__wine_unix_call_funcs[]`, 146 entries (one is
  `NULL`), the 64-bit table.
- `:3334` `__wine_unix_call_wow64_funcs[]` for 32-bit processes. VRChat is 64-bit, so this table is
  out of scope.

The table is the whole Metal surface DXMT uses, about 145 operations:

| Group | Examples (unix function names) | Count (approx.) |
|---|---|---|
| Object lifetime | `NSObject_retain/release`, `NSAutoreleasePool_alloc_init`, `NSArray_*`, `NSString_*` | 10 |
| Device and queries | `MTLCopyAllDevices`, `MTLDevice_supportsFamily`, `recommendedMaxWorkingSetSize`, `hasUnifiedMemory`, `registryID` | 15 |
| Resource creation | `MTLDevice_newBuffer/newTexture/newSamplerState/newDepthStencilState/newHeap/newFence/newEvent/newSharedEvent`, `MTLBuffer_newTexture`, `MTLTexture_newTextureView`, `MTLHeap_newBuffer/newTexture` | 20 |
| Pipelines and shaders | `MTLDevice_newLibrary/newLibraryWithSource/newRenderPipelineState/newMeshRenderPipelineState/newComputePipelineState/newTileRenderPipelineState/newBinaryArchive`, `MTLLibrary_newFunction[WithConstants]` | 12 |
| Shader compiler (airconv) | `thunk_SM50Initialize/Compile/GetCompiledBitcode/DestroyBitcode/GetArgumentsInfo/CompileGeometryPipeline*/CompileTessellationPipeline*` | 12 |
| Command recording | `MTLCommandQueue_commandBuffer`, `MTLCommandBuffer_{blit,compute,render}CommandEncoder`, **`MTL{Blit,Compute,Render}CommandEncoder_encodeCommands`**, `MTLCommandEncoder_endEncoding`, `MTLCommandBuffer_commit` | 12 |
| Synchronization | `MTLCommandBuffer_status/waitUntilCompleted/encodeSignalEvent/encodeWaitForEvent`, `MTLSharedEvent_signaledValue/signalValue/waitUntilSignaledValue/setWin32EventAtValue`, `SharedEventListener_*` | 12 |
| CPU data transfer | `MTLTexture_replaceRegion/getBytes`, `MTLBuffer_didModifyRange/updateContents` | 4 |
| Presentation and display | `CreateMetalViewFromHWND`, `ReleaseMetalView`, `MetalLayer_nextDrawable/setProps/getProps/setColorSpace/getEDRValue`, `MetalDrawable_texture`, `MTLCommandBuffer_presentDrawable[AfterMinimumDuration]`, `WMTGetPrimaryDisplayId`, `WMTQueryDisplaySetting*` | 16 |
| MetalFX | `MTLDevice_new{Temporal,Spatial}Scaler`, `MTLCommandBuffer_encode*Scale`, `supportsFX*` | 6 |
| Caches | `CacheReader_*`, `CacheWriter_*`, `DispatchData_alloc_init`, `WMTSetMetalShaderCachePath`, `MTLBinaryArchive_serialize` | 7 |
| Cross-process sharing | `MTLDevice_newSharedTexture`, `MTLSharedEvent_createMachPort`, `MTLDevice_newSharedEventWithMachPort`, `WMTBootstrapRegister/LookUp` | 5 |
| Residency | `MTLDevice_newResidencySet`, `MTLResidencySet_*`, `MTLCommandQueue_addResidencySet` | 6 |
| Debug | `MTLCaptureManager_*`, `DeveloperHUDProperties_*`, `MTLCommandBuffer_logs/error`, `MTLLogContainer_enumerate` | 10 |

Two design properties make this a good remoting boundary **[V]**:

1. **It is already a flat C ABI over a single entry point.** Every call is `(code, params*)`. Params
   structs are declared in `src/winemetal/winemetal_thunks.h` under `#pragma pack(push, 8)` with
   fixed-width fields. `WMTMemoryPointer` is 8 bytes on every target (`winemetal.h:125`,
   `STATIC_ASSERT`s at `:192-193`).
2. **Encoder work is batched.** Draws, binds and state changes are not individual calls. DXMT builds
   a linked list of `wmtcmd_*` records and submits a whole encoder pass with one
   `MTL*CommandEncoder_encodeCommands(encoder, cmd_head)` call (`winemetal.h:903`,
   `winemetal_unix.c:888`). The render command set has 46 types (`WMTRenderCommandType`,
   `winemetal.h:1182-1232`). Blit and compute have their own sets.

## 3. In-process assumptions that do not survive a VM boundary

All of these are correct for a single macOS process. Each one has to be handled by a remoting layer.

### 3.1 Handles are host pointers **[V]**

`typedef uint64_t obj_handle_t;` (`winemetal.h:28`). The Unix side returns raw Objective-C object
pointers: `params->ret = (obj_handle_t)buffer;` (`winemetal_unix.c:170`). It casts incoming
handles straight back: `id<MTLDevice> device = (id<MTLDevice>)params->device;` (`:158`). Some
handles are not Objective-C objects at all. The `SharedEventListener` handle is a `malloc`ed C
struct (`:2592-2601`).
**Consequence:** a remoting host must never accept guest-supplied handle values as pointers.

### 3.2 Command lists are chained by process pointers **[V]**

`struct wmtcmd_base { uint16_t type; uint16_t reserved[3]; struct WMTMemoryPointer next; }`
(`winemetal.h:903-907`). The executor follows `next` (`winemetal_unix.c:890-892`). Records also
embed pointers to inline data, for example `wmtcmd_render_setbytes.bytes` (`winemetal.h:1267`).
**Consequence:** the client has to flatten the list into a self-contained, offset-addressed buffer.

### 3.3 Buffer memory may be guest-allocated **[V]**

`WMTBufferInfo { length; options; memory (inout); gpu_address (out) }` (`winemetal.h:195`). If
`memory.ptr` is non-null, the Unix side wraps it with `newBufferWithBytesNoCopy`. Otherwise it
returns `[buffer contents]` (`winemetal_unix.c:161-169`). DXMT allocates such memory itself with
`wsi::aligned_malloc(…, DXMT_PAGE_SIZE)` (4096) or `malloc`:

| Site | Uses the returned `info.memory`? |
|---|---|
| `src/dxmt/dxmt_buffer.cpp:45-50` | yes (`mappedMemory_ = info_.memory.get_accessible_or_null()`) |
| `src/dxmt/dxmt_texture.cpp:195-200` | yes |
| `src/dxmt/dxmt_context.cpp:58-64` (dummy cbuffer) | yes (memset via returned pointer) |
| `src/dxmt/dxmt_occlusion_query.hpp:168-180` | i386 only; 64-bit passes `nullptr` |
| **`src/dxmt/dxmt_ring_bump_allocator.hpp:117-125`** (`StagingBufferBlockAllocator::allocate`) | **no**: keeps writing to its own `malloc` pointer |

The contract already says the Unix side may substitute memory (`memory` is in/out). Only the staging
allocator ignores the substituted pointer. SteamAC hit the same bug and patched it
(`external/steamac/host/dxmt/patches/0002-…`). **Consequence:** the remoting client can back every
CPU-visible buffer with shared memory it controls and return that pointer. The only DXMT change
needed is a small patch to the staging allocator.

### 3.4 GPU virtual addresses are written into memory by the CPU **[V]**

DXMT uses Metal 3 argument buffers by address. `newBuffer` returns `gpu_address`
(`winemetal_unix.c:171`) and `newTexture` returns `gpu_resource_id` (`:280`). The front end writes
these values into argument-buffer memory on the CPU, for example
`entries[index].buffer_handle = buffer_alloc->gpuAddress() + …` (`src/dxmt/dxmt_context.cpp:106`,
also `:142, :220-227, :340, :380, :409`).
**Consequence:** the guest necessarily learns host GPU virtual addresses and controls the values the
GPU dereferences. A hostile guest can forge them. This cannot be validated on the CPU, so isolation
has to come from the process and its GPU address space. See [risks](../risks.md) (R-SEC-1).

### 3.5 OS integration through Wine's macOS driver and NT objects **[V]**

- `CreateMetalViewFromHWND` (`winemetal_unix.c:1685-1720`) resolves `macdrv_functions` or
  `get_win_data` with `dlsym` and attaches a Metal view to the Cocoa window of a Wine HWND. A Linux
  guest has no such window.
- `MTLSharedEvent_setWin32EventAtValue` (`:2552-2574`) calls `NtSetEvent` from a Metal listener
  block. The event lives in the guest.
- `WMTBootstrapRegister/LookUp` (`:2755-2779`) register and look up Mach bootstrap services, and
  `MTLDevice_newSharedTexture` and `MTLSharedEvent_createMachPort` (`:2724, :2794`) pass Mach port
  names. A guest has no meaningful Mach ports, and must not be able to register host services.
- `CacheReader/CacheWriter_alloc_init` and `WMTSetMetalShaderCachePath` take a host file **path**
  from the caller (`unix/cache.c:187, 207, 232`). The latter calls the private
  `MTLSetShaderCachePath`.
- `WMTGetOSVersion` reports the macOS version. DXMT uses it to choose Metal 3.1 or 3.2 behaviour
  (`src/dxmt/dxmt_device.cpp:39-43`).

### 3.6 Synchronous queries on hot paths **[V]**

`CommandQueue` polls `cpu_coherent.signaledValue()` (`src/dxmt/dxmt_command_queue.cpp:117, 232`) and
checks `status()` / `waitUntilCompleted()` per chunk (`:197-198`). The C++ wrapper
(`src/winemetal/Metal.hpp`) calls `NSObject_retain/release` for every `WMT::Reference` copy or
destruction. In process these calls cost nanoseconds. Across a VM boundary, any of them that is
synchronous costs a round trip (tens of microseconds; to be measured in M7).

### 3.7 Shader compilation is on the Unix side **[V]**

`SM50Compile` (airconv) runs in the Unix library. `SM50GetCompiledBitcode` returns the bitcode, which
the front end wraps with `MakeDispatchData` and passes to `newLibrary`
(`src/d3d11/d3d11_shader.cpp:80-82`). A per-variant cache (`find_cached_variant`,
`d3d11_pipeline_cache.cpp:147-153`) and an SQLite-backed `CacheReader/CacheWriter`
(`unix/cache.c`) avoid recompiling. Compilation inputs are DXBC bytecode supplied by the
application, which for VRChat includes **user-generated avatar and world shaders**.

## 4. Build configurations relevant to us

| Configuration | Files | Notes |
|---|---|---|
| x86-64 PE + Mach-O unixlib (stock) | `build-win64.txt`, `src/winemetal/unix/meson.build` | unixlib links Metal, MetalFX, QuartzCore, Cocoa, `-lsqlite3`, built `-ObjC -DDXMT_NATIVE=1` |
| ARM64EC/ARM64X PE | `build-arm64ec.txt` (`arm64ec-w64-mingw32-gcc`, `-marm64x`) | native ARM64 D3D11 front end for ARM64EC Wine **[V]** |
| Native (no Wine) | `meson setup` without cross file | all Mach-O; `src/nativemetal/wineunixlib.h` maps `WINE_UNIX_CALL` to a direct table call |

The Unix library is macOS-only by construction: it is Objective-C and links Apple frameworks. A guest
needs a different implementation of the same 146-entry table. That is our remoting client.

Prerequisites (`docs/DEVELOPMENT.md`): Meson ≥ 1.3, **LLVM 15 exactly** (static, for airconv),
Xcode 16+ with the Metal toolchain, and Wine ≥ 8 headers and tools (`winebuild`) for cross builds. **[V]**

Hardware gating (`src/dxmt/dxmt_device.cpp:39-55`, `src/d3d11/d3d11.cpp:59`) **[V]**:
- macOS ≥ 15 → Metal 3.2 feature set, otherwise Metal 3.1.
- `MTLGPUFamilyApple7` (M1 and later) → feature level 11_1. Otherwise 11_0 and the experimental
  non-Apple path.
- Format support and the tessellation path vary with Apple8/Apple9 (`src/dxmt/dxmt_format.cpp:37-181`,
  `src/d3d11/d3d11_pipeline_ts.cpp:55`).

## 5. Implications for the remoting design

1. **Boundary:** remote the `__wine_unix_call` table (Approach A, see
   [remoting-boundary](remoting-boundary.md)). D3D11 semantics, state tracking, argument-buffer
   encoding and resource management stay in DXMT unchanged. Only the Metal-call layer crosses the VM.
2. **Reuse on the host:** the executor can call DXMT's own Unix-side functions for the pure-Metal
   operations (sections 2 groups 2-8, 10, 12), after it validates arguments and translates handles.
   This reuses about 3.5k lines of Metal glue and all 29k lines of airconv. It does not reimplement
   them.
3. **Reimplement on the host:** presentation (3.5), Win32 event notification, caches with host-chosen
   paths, display queries, and OS version reporting.
4. **Reject:** Mach bootstrap register/lookup, guest-supplied Mach ports, capture manager outside
   debug builds, and private-API cache path changes driven by the guest.
5. **Patch DXMT (small, local):** the staging allocator memory fix (3.3). Later, optional
   performance patches to reduce synchronous calls (3.6).
6. **Avoid round trips:** client-assigned handles make creations asynchronous. A shared-memory
   mirror of `MTLSharedEvent` signaled values makes `signaledValue()` a local read. Retain/release
   are asynchronous. See [the PoC specification](../gpu-remoting-poc.md).
