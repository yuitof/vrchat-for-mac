# vfm-gpu: smallest viable remoting proof of concept

Status: **specification (design)**. Nothing is implemented yet. It covers roadmap milestones M6
(protocol design), M7 (loopback), M8 (virtio-gpu transport) and M9 (render from a Linux guest).
Constants marked *tunable* are starting points to be measured.

## 1. Goal

Show that a client with no access to host pointers can drive Metal on the Apple GPU through our
protocol: create objects, upload data, record a render pass, submit, synchronise, and read back a
correct image. The protocol must be validated, safe against malformed input, and shaped like DXMT's
winemetal call set, so that M10 (DXMT integration) only adds opcodes and does not redesign it.

**In scope:** the wire format, handles, shared-memory arenas, ring and doorbell, reply slots, event
mirror, fences, about 20 opcodes, the host validator, three transports, and tests.

**Out of scope:** DXMT, airconv, presentation to a window (an optional stretch goal in M9), multiple
GPUs, the 32-bit (WoW64) call table, and performance tuning beyond measurement.

## 2. Components

| Crate / directory (planned) | Language | Role |
|---|---|---|
| `gpu/proto/` (`vfm_gpu_proto.h` + `vfm-gpu-proto` crate) | C header + Rust | Canonical wire layout. Rust mirror with size/offset assertions |
| `gpu/executor/` (`vfm-gpu-executor`) | Rust (+ small ObjC shim) | Decode, validate, handle tables, Metal execution |
| `gpu/client/` (`libvfmgpu`) | C | Client library: arenas, ring writer, handle allocator, transports |
| `gpu/tests/` | C / Rust / Metal | Triangle test, malformed-input tests, fuzz targets, benchmarks |

## 3. Transports

All transports expose the same three primitives to the client and executor:

1. Map shared blobs.
2. Doorbell (client → host: "ring has work").
3. Wait/notify (host → client: "reply ready", "event value reached", "ring space available").

| ID | Transport | Shared memory | Doorbell | Notify | Used in |
|---|---|---|---|---|---|
| T0 | in-process | `mmap` anonymous, two views | condition variable | condition variable | M7 unit tests |
| T1 | cross-process (macOS) | `shm_open` / `mmap` of the same fd in two processes | Unix socket byte | Unix socket byte | M7. Proves executor isolation (ADR-0004) |
| T2 | virtio-gpu | host-visible blobs (`VIRTGPU_BLOB_MEM_HOST3D`, `DRM_IOCTL_VIRTGPU_MAP`) | `DRM_IOCTL_VIRTGPU_EXECBUFFER` with a 16-byte doorbell command | out-fence FD on `ring_idx` signalled by the host | M8/M9 |

T2 needs the libkrun external-context provider ([libkrun assessment §4](research/libkrun-virtio-gpu.md)).
Capset ID: **29**, provisional. It is private, below 32, and not used by rutabaga (1-10) or by
SteamAC (30). The capset payload starts with the magic `"VFMG"` so that a collision is detectable.

## 4. Shared memory

Blob 0 is the control blob, 4 MiB *tunable*, 16 KiB aligned:

```
offset 0        control header (1 page): magic "VFMG", proto major/minor, feature bits,
                ring_size, slot_count, slot_size, event_slots; host-written: host caps offset
+16 KiB         submission ring: u64 head (client, own cache line), u64 tail (host, own cache line),
                u32 host_idle (host), data[ring_size] (power of two, 1 MiB tunable)
next page       reply slots[slot_count = 32]: { u64 done_seq; u32 status; u32 out_len; u8 data[16 KiB] }
next page       event mirror[event_slots = 4096]: { u64 value } (host-written, client-read)
next page       error record: { u32 sticky_status; u32 reserved; u64 failing_seq; u16 opcode; … }
next page       host capability block (written once at HELLO; see §7)
```

Arena blobs 1…N hold data: buffer contents, upload and readback staging, large inline payloads.
Each is 64 MiB *tunable*, a multiple of 16 KiB, and registered with `ARENA_REGISTER`. The client
sub-allocates them. The host creates `MTLBuffer`s with `newBufferWithBytesNoCopy` over its mapping of
the same pages.

Ordering rules:

- The client writes the message bytes, issues a release fence, then advances `head`.
- The host reads `head` with acquire. It never reads past `head`, and it **copies each message into
  private memory before parsing it**. Validation always runs on the private copy (no double fetch).
- Reply slots: the host writes the payload, issues a release, then stores `done_seq`. The client
  reads `done_seq` with acquire.

## 5. Wire format

All integers are little-endian. All structs are naturally aligned with no implicit padding (explicit
`reserved` fields, which must be zero). Messages are 16-byte aligned.

```c
struct vfmg_msg {            /* 24 bytes */
    uint32_t size;           /* total bytes incl. header, multiple of 16, <= ring_size/2 */
    uint16_t opcode;         /* enum vfmg_op */
    uint16_t flags;          /* VFMG_F_SYNC = 1 (reply expected), VFMG_F_PAD = 2 (wrap filler;
                                a remainder smaller than this header is skipped without one) */
    uint64_t seq;            /* client sequence, strictly increasing */
    uint32_t reply_slot;     /* valid if SYNC */
    uint32_t reserved;       /* 0 */
    /* opcode-specific fixed body, then optional variable data */
};

typedef uint64_t vfmg_handle;          /* 0 = null */
/* bits 63..56 type (enum vfmg_type), 55..32 generation (24 bits, != 0), 31..0 index */

struct vfmg_mem_ref {        /* 24 bytes; refers to shared arena memory */
    uint32_t arena;          /* registered arena id */
    uint32_t reserved;       /* 0 */
    uint64_t offset;
    uint64_t length;
};
```

**Handles.** The client allocates each index from a per-type free list and increments the generation
when an index is reused. The host keeps a table per type: `index → {generation, state, object}`.
A reference is valid only if all of these hold:

- the type matches what the opcode expects;
- the index is below the table limit;
- the generation matches;
- the state is `live`.

A failed creation marks the entry `poisoned`. Later uses fail validation and the error is recorded,
which avoids a synchronous round trip per creation. Host pointers and GPU addresses never appear in
handles.

**Errors.** Validation failure handling:

1. The opcode is skipped.
2. `sticky_status` is set if it was clear, with `failing_seq` and `opcode`.
3. Sync replies return `VFMG_STATUS_*`.

Some errors put the context into `LOST`, where every later sync call returns `DEVICE_LOST`:

- three protocol violations within one second (*tunable*): malformed headers, sequence errors;
- any ring corruption: a bad size, or `head` behind `tail`;
- quota exhaustion.

A call that fails validation or execution (a bad handle or value, an unsupported call, Metal
refusing a creation) is only answered with its status and logged by the host: every call is checked
before it runs, so going on is safe, and counting such failures towards `LOST` froze VRChat
(2026-12-12: rendering stopped with its messages unprocessed). **[V]** Not implemented yet: answering
sync calls of a `LOST` context with `DEVICE_LOST` (the host stops reading the ring; the client
reports the error record after waiting 2 s).

Context destruction releases every object.

**Versioning.** `HELLO` carries `{major, minor, client_features}`. The host accepts the same major and
any minor ≤ its own, and replies with negotiated features. Opcodes are append-only within a major
version.

## 6. PoC opcode set

S = synchronous (reply slot), A = asynchronous. "→ winemetal" names the DXMT unix call each one
stands for in M10.

| Op | Name | S/A | Body (after header) | Reply | → winemetal |
|---|---|---|---|---|---|
| 0x0001 | HELLO | S | proto version, features | negotiated features, caps offset | — |
| 0x0002 | ARENA_REGISTER | A | arena id, blob id, size | — | — |
| 0x0003 | ARENA_UNREGISTER | A | arena id | — | — (the executor drops its reference to the arena's memory; buffers built on it keep theirs. Clients send it synchronously before destroying the blob) |
| 0x0010 | RETAIN | A | handle | — | `NSObject_retain` |
| 0x0011 | RELEASE | A | handle | — | `NSObject_release` |
| 0x0100 | NEW_COMMAND_QUEUE | A | new handle, max cmdbufs | — | `MTLDevice_newCommandQueue` |
| 0x0101 | NEW_BUFFER | S | new handle, length, options, mem_ref (shared) or none (private) | gpu_address | `MTLDevice_newBuffer` |
| 0x0102 | NEW_TEXTURE | S | new handle, texture descriptor (type, format, w/h/d, mips, array, samples, usage, storage) | gpu_resource_id | `MTLDevice_newTexture` |
| 0x0103 | NEW_LIBRARY | S | new handle, mem_ref (metallib bytes) | status, error text | `MTLDevice_newLibrary` |
| 0x0104 | NEW_FUNCTION | A | new handle, library handle, name (inline, ≤ 256 B) | — | `MTLLibrary_newFunction` |
| 0x0105 | NEW_RENDER_PIPELINE | S | new handle, vertex/fragment function handles, color formats, depth format, sample count | status, error text | `MTLDevice_newRenderPipelineState` |
| 0x0106 | NEW_SHARED_EVENT | A | new handle, mirror slot | — | `MTLDevice_newSharedEvent` |
| 0x0200 | COMMAND_BUFFER | A | new handle, queue handle | — | `MTLCommandQueue_commandBuffer` |
| 0x0201 | RENDER_ENCODER | A | new handle, cmdbuf handle, render pass (≤ 8 color + depth attachments: texture handle, load/store, clear) | — | `MTLCommandBuffer_renderCommandEncoder` |
| 0x0202 | RENDER_ENCODE | A | encoder handle, record count, records (§6.1) | — | `MTLRenderCommandEncoder_encodeCommands` |
| 0x0203 | END_ENCODING | A | encoder handle | — | `MTLCommandEncoder_endEncoding` |
| 0x0204 | ENCODE_SIGNAL_EVENT | A | cmdbuf handle, event handle, value | — | `MTLCommandBuffer_encodeSignalEvent` |
| 0x0205 | COMMIT | A | cmdbuf handle | — | `MTLCommandBuffer_commit` |
| 0x0206 | WAIT_EVENT | S | event handle, value, timeout_ns | status | `MTLSharedEvent_waitUntilSignaledValue` |
| 0x0300 | TEXTURE_READ | S | texture handle, region, level, slice, mem_ref (dest), bytes_per_row | status | `MTLTexture_getBytes` |

### 6.1 Flattened render records

```c
struct vfmg_rec { uint16_t type; uint16_t size; uint32_t reserved; /* body */ };  /* size % 8 == 0 */
```

PoC record types: `SET_PIPELINE(handle)`, `SET_VERTEX_BUFFER(handle, offset, index ≤ 30)`,
`SET_VERTEX_BYTES(index, len ≤ 4096, inline bytes)`, `SET_VIEWPORT(6 × float)`,
`DRAW(primitive, vertex_start, vertex_count, instance_count, base_instance)`.

The host walks the records with bounds checks (`size ≥ 8`, `offset + size ≤ body`), validates every
field, and only then builds the Metal calls. In M10 the same mechanism carries DXMT's `wmtcmd_*`
types: the client translates each `wmtcmd` into a record and the host rebuilds a private `wmtcmd`
linked list for DXMT's `encodeCommands`.

## 7. Avoiding round trips

- **Device queries are answered locally.** `HELLO` publishes a host capability block: macOS version,
  device name, registry ID, supported GPU families, unified memory, limits
  (`maxBufferLength`, recommended working set, argument-buffer tier), and per-format capabilities.
  These cover DXMT's `supportsFamily`, `supportsTextureSampleCount`, `hasUnifiedMemory`,
  `WMTGetOSVersion`, and similar calls (sources: `tools/hwprobe` probes the same properties).
- **Creations are asynchronous** with client-assigned handles. The exceptions are calls whose results
  DXMT consumes immediately (GPU address, GPU resource ID, compile errors).
- **Event state is mirrored.** The host updates `event_mirror[slot]` from a `MTLSharedEvent` listener.
  `signaledValue()` reads the mirror. `WAIT_EVENT` only blocks if the mirror is behind.
- **Doorbell suppression.** The client rings the doorbell only if `host_idle` is set after it
  publishes `head`. The host re-checks `head` after setting `host_idle`, so wake-ups are never lost.
- **Waiting.** Spin for a bounded time (*tunable*, ~20 µs), then block on the transport's notify
  primitive.

## 8. Backpressure and lifetime

- If free ring space is smaller than the message, the client publishes what it has, rings the
  doorbell, and waits for a "space" notification (T2: a fence on a dedicated `ring_idx`). The host
  never waits for the client.
- Quotas per context (*tunable*): live handles per type, total arena bytes, private GPU bytes, and
  message size. When one is exceeded, the creation fails (poisoned), then the context is marked `LOST`.
- `RELEASE` drops the host reference. Objects used by in-flight command buffers remain alive through
  Metal's own references, or through an explicit per-commit retain list when using unretained command
  buffers, as DXMT does.
- Context teardown waits for the queue to idle (bounded), then frees everything. The executor must
  survive any client behaviour.

## 9. Host validation checklist (all opcodes)

1. Header: `size` is ≥ 24, a multiple of 16, ≤ ring_size/2, and does not cross `head`. `opcode` is
   known. `flags` has only known bits set. `reserved` is 0. `seq` is strictly increasing.
   `reply_slot < slot_count` when SYNC.
2. The body length for the opcode is exact, or ≥ the fixed part with variable data bounded.
3. Every handle passes the type, index, generation and state checks. New handles are of the right
   type, free, and have a nonzero generation.
4. Every `mem_ref`: the arena is registered to this context, `offset + length` does not overflow and
   is ≤ the arena size, and the alignment is what the opcode requires (buffers: 16 KiB for no-copy).
5. Enums are whitelisted (pixel formats, storage modes, primitive types, load/store actions). Sizes are
   within device limits from the capability block.
6. Strings have a bounded length, are UTF-8, and contain no NUL.
7. Nothing derived from guest data is ever used as a pointer, file path, Mach port or selector name.

## 10. Tests and success criteria

| Test | Transport | Pass condition |
|---|---|---|
| L1 layout | — | C (`static_assert`/`offsetof`) and Rust (`size_of`/`offset_of!`) agree on every wire struct. A cross-language test compares both against one table |
| V1 validator unit tests | T0 | Each checklist rule has a rejecting test (bad size, unknown op, wrong-type, stale or poisoned handle, OOB `mem_ref`, overflow, wrap marker misuse). Rejection never crashes and sets the sticky error |
| F1 fuzzing | T0 | `cargo fuzz` on decode+validate (and execution with a mock Metal layer): 1 h without crash, hang or leak |
| R1 triangle | T0 | 256×256 BGRA8 triangle rendered through the protocol is **pixel-identical** to the same pipeline rendered directly with Metal (reference image produced by the test itself) |
| R2 triangle, isolated | T1 | R1 with the executor in a separate process. Killing the client mid-stream leaves the executor running with zero live objects |
| I1 isolation | T0/T1 | Handles from context A are rejected in context B. Arenas of A are not addressable from B |
| P1 latency | T0/T1/T2 | Report p50/p99 of a SYNC no-op round trip and async message throughput (msgs/s, MB/s) in `docs/measurements/` |
| G1 guest triangle | T2 | R1 run by an ARM64 Linux guest program in a libkrun VM produces the identical image (readback over the protocol) |
| G2 guest robustness | T2 | A guest program sending random messages cannot crash the vmm or the executor |

**PoC done** = L1, V1, F1, R1, R2, I1, P1 pass (M7), plus G1, G2 (M9).

## 11. Path to DXMT (M10)

- Replace the PoC client API with the full winemetal unix-call table (146 entries at DXMT `v0.81`).
  Each entry maps to an opcode, or is answered locally (§7), or is rejected (§9.7: bootstrap
  register/lookup, guest Mach ports, guest cache paths, capture outside debug).
- Host: for each Metal-only opcode, after validation, fill DXMT's params struct with translated host
  objects and call DXMT's Unix function. This is LGPL code, linked dynamically.
- Add airconv compilation (`SM50*`) with host caching. Add presentation surfaces with an IOSurface
  swapchain and the app compositor. Add Win32-event delivery via the event mirror and notifications.
