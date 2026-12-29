# vfm-gpu: remoting protocol

Status: **implemented** (M6-M9, 2026-12-11). This began as the specification of a proof of concept
with about 20 opcodes of its own. DXMT's calls (protocol v1,
[M10](m10-dxmt-integration.md)) replaced those opcodes, and they were removed on 2026-12-29 (§6).
Everything else here is what ships: transports, shared memory, wire format, errors and the
validation checklist. Constants marked *tunable* are starting points to be measured.

## 1. Goal

A client with no access to host pointers drives Metal on the Apple GPU through our protocol: it
creates objects, uploads data, records passes, submits, synchronises, and reads back a correct
image. The protocol is validated and safe against malformed input.

## 2. Components

| Crate / directory | Language | Role |
|---|---|---|
| `gpu/proto/` (`vfm_gpu_proto.h` + `vfm-gpu-proto` crate) | C header + Rust | Canonical wire layout. Rust mirror with size/offset assertions |
| `gpu/executor/` (`vfm-gpu-executor`) | Rust (+ small ObjC shim) | Decode, validate, handle tables, calls DXMT's Metal functions |
| `gpu/provider/`, `gpu/link/` | Rust | The VMM's side of transport T2, and its link to the executor process (ADR-0015) |
| `gpu/client/` (`winemetal.so`) | C | Client: arenas, ring writer, handle allocator, transports |
| `gpu/tests/` | C / C++ | D3D11 programs and a guest test of protocol v1. The executor's own tests are in `gpu/executor/tests/` |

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
/* bits 63..56 type (VFMG_TY_*), 55..32 generation (24 bits, != 0), 31..0 index */
```

References to shared memory name a registered arena and an offset, never an address
([M10](m10-dxmt-integration.md)).

**Handles.** The client chooses the index and generation of each new object. The host keeps a table
per type: `index → {type, generation, object}`. A reference is valid only if all of these hold:

- the type matches what the call expects;
- the index is in the table;
- the generation matches.

A failed creation adds nothing to the table. Later uses fail validation and the error is recorded,
which avoids a synchronous round trip per creation. Host pointers never appear in handles.

**Errors.** Validation failure handling:

1. The opcode is skipped.
2. `sticky_status` is set if it was clear, with `failing_seq` and `opcode`.
3. Sync replies return `VFMG_STATUS_*`.

Some errors put the context into `LOST`, where every later sync call returns `DEVICE_LOST`:

- three protocol violations within one second (*tunable*): malformed headers, sequence errors;
- any ring corruption: a bad size, or `head` behind `tail`.

A call that fails validation or execution (a bad handle or value, an unsupported call, a full
quota, Metal refusing a creation) is only answered with its status and logged by the host: every
call is checked before it runs, so going on is safe, and counting such failures towards `LOST`
froze VRChat (2026-12-12: rendering stopped with its messages unprocessed). **[V]** Not implemented yet: answering
sync calls of a `LOST` context with `DEVICE_LOST` (the host stops reading the ring; the client
reports the error record after waiting 2 s).

Context destruction releases every object.

**Versioning.** `HELLO` carries `{major, minor, client_features}`. The host accepts the same major and
any minor ≤ its own, and replies with negotiated features. Opcodes are append-only within a major
version.

## 6. Opcodes

S = synchronous (reply slot), A = asynchronous.

| Op | Name | S/A | Body (after header) | Reply |
|---|---|---|---|---|
| 0x0001 | HELLO | S | proto version, features | negotiated features, caps offset |
| 0x0002 | ARENA_REGISTER | A | arena id, blob id, size | — |
| 0x0003 | ARENA_UNREGISTER | S | arena id | — (the executor drops its reference to the arena's memory; buffers built on it keep theirs. Clients wait for the reply before destroying the blob) |
| 0x0004 | NOP | S/A | — | — |
| 0x0005 | V1_HELLO | S | digest of the DXMT interface | — (`UNSUPPORTED` if client and executor were built from different tables) |
| 0x0006 | AUTORELEASE_DRAIN | A | handles a drained guest autorelease pool held | — |
| 0x0007 | ARENA_RECLAIM | S | 8 zero bytes | arena ranges whose buffers Metal has freed |
| 0x1000 + n | DXMT's call n | S/A | params struct and its data ([M10](m10-dxmt-integration.md)) | sanitised params struct and outputs |

The proof of concept used 0x0010 to 0x0300 for its own objects and render records. No released
client sent them, and one compiled Metal source text from the guest on the host. They are answered
with `UNSUPPORTED`, which the V1 test checks. Do not reuse the numbers.

## 7. Avoiding round trips

- **Device queries are answered locally.** `HELLO` publishes a host capability block: macOS version,
  device name, registry ID, supported GPU families, unified memory, limits
  (`maxBufferLength`, recommended working set, argument-buffer tier), and per-format capabilities.
  These cover DXMT's `supportsFamily`, `supportsTextureSampleCount`, `hasUnifiedMemory`,
  `WMTGetOSVersion`, and similar calls (sources: `tools/hwprobe` probes the same properties).
- **Creations are asynchronous** with client-assigned handles. The exceptions are calls whose results
  DXMT consumes immediately (GPU address, GPU resource ID, compile errors).
- **Event state is mirrored.** The host updates `event_mirror[slot]` from a `MTLSharedEvent` listener.
  `signaledValue()` reads the mirror. A wait only blocks if the mirror is behind.
- **Doorbell suppression.** The client rings the doorbell only if `host_idle` is set after it
  publishes `head`. The host re-checks `head` after setting `host_idle`, so wake-ups are never lost.
- **Waiting.** Spin for a bounded time (*tunable*, ~20 µs), then block on the transport's notify
  primitive.

## 8. Backpressure and lifetime

- If free ring space is smaller than the message, the client publishes what it has, rings the
  doorbell, and waits for a "space" notification (T2: a fence on a dedicated `ring_idx`). The host
  never waits for the client.
- Quotas per context (*tunable*): live handles per type, arenas, bytes per transfer, and message
  size. When one is exceeded, the call is refused.
- A guest's release drops the host reference. Objects used by in-flight command buffers remain
  alive through Metal's own references, or through an explicit per-commit retain list when using unretained command
  buffers, as DXMT does.
- Context teardown waits for the queue to idle (bounded), then frees everything. The executor must
  survive any client behaviour.

## 9. Host validation checklist (all opcodes)

1. Header: `size` is ≥ 24, a multiple of 16, ≤ ring_size/2, and does not cross `head`. `opcode` is
   known. `flags` has only known bits set. `reserved` is 0. `seq` is strictly increasing.
   `reply_slot < slot_count` when SYNC.
2. The body length for the opcode is exact, or ≥ the fixed part with variable data bounded.
3. Every handle passes the type, index and generation checks. New handles are of the right
   type, free, and have a nonzero generation.
4. Every reference to shared memory: the arena is registered to this context, `offset + length`
   does not overflow and is ≤ the arena size, and the alignment is what the opcode requires (buffers: 16 KiB for no-copy).
5. Enums are whitelisted (pixel formats, storage modes, primitive types, load/store actions). Sizes are
   within device limits from the capability block.
6. Strings have a bounded length, are UTF-8, and contain no NUL.
7. Nothing derived from guest data is ever used as a pointer, file path, Mach port or selector name.

## 10. Tests

| Test | Transport | Pass condition |
|---|---|---|
| L1 layout | — | C (`static_assert`/`offsetof`) and Rust (`size_of`/`offset_of!`) agree on every wire struct. A cross-language test compares both against one table |
| V1 validator | T0 | Malformed messages are answered with the right status, never crash, and set the sticky error. So are the removed opcodes |
| F1 random messages | T0 | 20,000 random messages do not crash the executor |
| F2 fuzzing | T1 | `vfm-gpu-fuzz`: random sequences of DXMT's calls cause no memory fault or hang |
| R2 isolation of the executor | T1 | Handshake and arenas with the executor in a separate process, which exits cleanly when the client goes |
| I1 isolation | T0 | Arenas of context A are unknown in context B |
| W1 ring wrap | T0 | Messages continue across the end of the ring |
| P1 latency | T0/T1 | Reports p50/p99 of a synchronous no-op round trip |
| D1 triangle | T1 | `gpu/tests/d3d11-triangle/run-remote.sh`: a D3D11 triangle through the protocol matches the analytic reference |
| G3 guest | T2 | `gpu/tests/guest-v1`: the guest client without Wine |

The first results, with the proof of concept's own triangle (R1, R2, G1, G2), are in
[measurements](measurements/2026-12-11-m4-m5.md).
