# libkrun virtio-gpu: extensibility assessment

Status: research findings and proposed extension. Studied revisions: libkrun
`f6f5811a91bb44015a4c46b02e529f06e55dc166` (`main`, 2026-12-11, 50 commits after `v1.19.8`),
rutabaga_gfx 0.1.90 (crates.io, SHA-256 `70cb7d48…172f`, the version locked in libkrun's
`Cargo.lock`), virtio-spec `bb1dd2e1`. Paths are relative to `external/<name>/`. Labels: **[V]**
verified in source, **[R]** reported by a third party, **[I]** inference.

## 1. What libkrun provides today

**Device and features [V].**
`src/devices/src/virtio/gpu/device.rs:25-31` advertises `VIRTIO_GPU_F_VIRGL`, `EDID`,
`RESOURCE_UUID`, `RESOURCE_BLOB`, `CONTEXT_INIT` and `BLOB_ALIGNMENT`. `blob_alignment` is the host
page size, `sysconf(_SC_PAGESIZE)` (`device.rs:73`), which is 16 KiB on Apple silicon (measured:
`hw.pagesize = 16384`).

**Rendering backend [V].** `virtio_gpu.rs` wraps `rutabaga_gfx::Rutabaga`. It selects
`Rutabaga2D` by default, plus Venus (virglrenderer) or gfxstream with the `gpu-virglrenderer` /
`gpu-gfxstream` features (`src/devices/Cargo.toml:17-19`, `virtio_gpu.rs:390-445`).

**Contexts and fences [V].** Context creation passes `context_init` (capset ID) to rutabaga
(`worker.rs:210`). Fences with `VIRTIO_GPU_FLAG_INFO_RING_IDX` are tracked per `(ctx_id, ring_idx)`
(`worker.rs:399-438`, `virtio_gpu.rs:244`).

**Blob mapping on macOS [V].** `virtio_gpu.rs:1056-1110` (`resource_map_blob`, `cfg(macos)`):

1. `rutabaga.map(resource_id)` returns a host pointer.
2. The resource must export a handle of type `RUTABAGA_HANDLE_TYPE_MEM_DMABUF`, otherwise the call
   fails with `ErrUnspec`.
3. The guest address in the host-visible shared-memory window is bounds-checked
   (`checked_blob_map_addr`).
4. A `WorkerMessage::GpuAddMapping` asks the VMM thread to `hv_vm_map(host, guest, size, flags)`
   (`src/hvf/src/lib.rs:314-340`). The flags are always `READ|EXEC`, plus `WRITE` if writable.
   Mapping is therefore at host-page granularity (16 KiB) and executable for the guest. **[V]**
   (flags) / **[I]** (we would prefer non-exec for data blobs).

**External kernel [V].** `krun_payload_load_external(kernel_path, format, initrd_path, cmdline)`
(`include/libkrun.h:510`) boots our own kernel. libkrunfw is not required.

**Storage [V].** `krun_block_device_*` (raw/qcow2, discard handled on the device thread,
`include/libkrun.h:798-831`). `krun_fs_device_*` (virtio-fs with optional DAX window,
`include/libkrun.h:298-382`).

**Not present [V].** There is no virtio-snd device in `src/devices/src/virtio/` (the directory holds
`balloon block console fs gpu input net rng rtc vhost_user vsock`). There is no use of
`HV_SYS_REG_ACTLR_EL1` (TSO) and no use of `hv_vm_config_set_ipa_granule` (4 KiB IPA granule, macOS
26+). Both appear only in the generated bindings.

**vhost-user [V].** `VhostUserDevice` exists (GPU and sound backends are listed in
`docs/vm-lifecycle.md:60`), but shareable guest memory is only implemented for Linux
(`memfd_create` under `cfg(all(feature = "vhost-user", target_os = "linux"))`,
`src/libkrun/src/vmm/builder.rs:1881-1890`). It is **not usable on macOS today**.

## 2. rutabaga_gfx extensibility

- Components are a closed enum: `RutabagaComponentType { NoneSelected, Rutabaga2D, VirglRenderer,
  Gfxstream, CrossDomain, Magma }` (`src/rutabaga_utils.rs:649-656`). The builder only instantiates
  these (`src/rutabaga_core.rs:1351-1530`). **[V]**
- The `RutabagaComponent` (`rutabaga_core.rs:90`) and `RutabagaContext` (`:277`) traits are what a
  new context type would implement (`create_blob`, `map`, `context_create_blob`, `submit_cmd`,
  `context_create_fence`, …). **[V]**
- The "remote" path (`src/remote/`, MIT-licensed files) forwards contexts to a forked worker process
  ("broccolini"). It only routes virgl, gfxstream, cross-domain and magma capsets
  (`rutabaga_core.rs:1416-1521`). **[V]**
- Capset IDs known to rutabaga: 1 virgl, 2 virgl2, 3 gfxstream-vulkan, 4 venus, 5 cross-domain,
  6 drm (native context), 7 magma, 8 gfxstream-gles, 9 gfxstream-composer, 10 rocm
  (`rutabaga_utils.rs:215-224`). The virtio spec defines 1-5 (`device-types/gpu/description.tex:554-558`).
  **[V]** The Linux UAPI reports supported capsets as a 32-bit mask
  (`VIRTGPU_PARAM_SUPPORTED_CAPSET_IDs`), so a private ID must be below 32. **[R]** This comes from
  SteamAC's `wmtr/include/wmtr_vgpu.h` comment and is still to be checked against the kernel source
  in M8.

Adding a context type therefore requires changing code either in rutabaga_gfx or in libkrun's wrapper.

## 3. Extension options

| Option | Change | Pros | Cons |
|---|---|---|---|
| **E1** Patch rutabaga_gfx: new component and context type | `[patch.crates-io]` fork of rutabaga_gfx | Fits rutabaga's model | Forks a third crate. The component enum and builder are touched in many places. SteamAC took this route (`external/steamac/host/libkrun/patches/0013-rutabaga_gfx-macos-wmtr-context-type…`) **[V]** |
| **E2** Patch libkrun: an "external context provider" in `virtio_gpu.rs` (**recommended**) | libkrun only | Contexts of our capset never reach rutabaga. libkrun's own resource table and `GpuAddMapping` path are reused. Small and generic, so upstreamable as "pluggable context types" (libkrun accepts AI-assisted contributions with an `Assisted-by:` trailer, `CONTRIBUTING.md:107-126`) | Must re-implement for our contexts the blob/fence plumbing rutabaga provides |
| **E3** vhost-user GPU on macOS | Shareable guest RAM on macOS (shm/mach memory entries) in libkrun | Device in a separate process, with natural isolation | Large change to libkrun's memory model. hv_vm_map of memory shared with another process still has to be verified |

## 4. Proposed libkrun extension (E2)

A provider trait, registered by the embedding application through a new libkrun API call, owned by
the GPU worker:

```text
trait ExternalContextProvider {
    fn capsets(&self) -> Vec<(capset_id, version, caps_bytes)>;
    fn create_context(&mut self, ctx_id, capset_id, name) -> Result<()>;
    fn destroy_context(&mut self, ctx_id);
    fn submit(&mut self, ctx_id, cmd: &[u8], ring_idx: Option<u8>) -> Result<()>;   // SUBMIT_3D
    fn create_fence(&mut self, ctx_id, ring_idx, fence_id) -> Result<()>;            // signals via callback
    fn create_blob(&mut self, ctx_id, resource_id, blob_id, size, flags) -> Result<HostMemory>;
    fn destroy_blob(&mut self, resource_id);
}
// HostMemory = { host_ptr (16 KiB aligned), size, writable } for GpuAddMapping
```

Behaviour required in `virtio_gpu.rs`:

1. Add the provider's capsets to `GET_CAPSET_INFO/GET_CAPSET`.
2. Route `CTX_CREATE` with a provider capset, and route `SUBMIT_3D`, `CTX_DESTROY` and fenced commands
   for those contexts, to the provider.
3. Route `RESOURCE_CREATE_BLOB` with `blob_mem = HOST3D` in such a context to the provider. Record the
   resource in libkrun's table. On `RESOURCE_MAP_BLOB`, call `GpuAddMapping` with the provider's
   pointer, bypassing the DMABUF export check. On unmap and unref, unmap and notify the provider.
4. Report provider fence completions through the existing per-ring fence path.
5. Ask for non-executable guest mappings of data blobs (a small change in `hvf::map_memory`).

Everything about the protocol, executor and shared memory lives in our crates, outside libkrun.

### Implemented (M8, 2026-12-11)
`patches/libkrun/0001-virtio-gpu-external-context-provider.patch` implements E2 as a `dlopen`ed
provider (`KRUN_GPU_CONTEXT_PROVIDER`, C table `krun_gpu_context_provider_v1`) instead of a new
public API, so libkrun's generated bindings are unchanged. Our provider is `gpu/provider`.

## 5. Other libkrun changes we expect to need

| Need | Why | Status |
|---|---|---|
| Guest TSO | FEX performance for x86-64 code. Either the guest kernel toggles `ACTLR_EL1` per thread (Asahi `PR_SET_MEM_MODEL` patches, reported to work under HVF by SteamAC Lite **[R]**), or the VMM sets EnTSO for all vCPUs via `hv_vcpu_set_sys_reg(HV_SYS_REG_ACTLR_EL1)`, available from macOS 15.0 (`Hypervisor.framework/Headers/hv_vcpu_types.h:340-346`) **[V]** | to evaluate in M4 |
| Audio device | VRChat needs speakers and microphone. No virtio-snd in upstream libkrun **[V]** | separate work item |
| Display backend | Steam's UI and the guest desktop scanout. `krun_display` backend API in `src/display/`, `include/libkrun_display.h` **[V]** | app implements it in M15 |
| Input | `include/libkrun_input.h` (virtio-input) **[V]** | app implements it in M15 |
| 4 KiB IPA granule (optional) | Removes the 16 KiB blob-alignment constraint on macOS 26+. `hv_vm_config_set_ipa_granule`, `API_AVAILABLE(macos(26.0))` (`hv_vm_config.h:113-143`) **[V]** | measured, not used: slower (ADR-0064) |

## 6. Guest kernel side

- The standard Linux virtio-gpu DRM driver is enough for the transport: context init with a capset,
  host-visible blobs (`VIRTGPU_BLOB_MEM_HOST3D`), `DRM_IOCTL_VIRTGPU_MAP`, and `EXECBUFFER` with
  `ring_idx` and out-fence FDs. **[I]**, based on the UAPI that SteamAC's client uses
  (`external/steamac/wmtr/src/transport_virtgpu.c:1-80`). To be verified in M8.
- Blob placement in the host-visible window must respect `blob_alignment` (16 KiB). SteamAC carries
  a kernel patch because the driver used a fixed alignment
  (`external/steamac/guest/kernel/patches/0001-drm-virtio-align-host-visible-blob-placement…`). **[R]**
  Check upstream kernel status in M4/M8.
- Guest page size must be 4 KiB for FEX and x86 software. The host is 16 KiB, so the stage-2 granule
  remains 16 KiB unless the macOS 26 4 KiB granule is used.
