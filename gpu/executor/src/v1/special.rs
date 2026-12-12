//! Protocol v1 special and host-implemented calls (hand-written marshalling;
//! the client side is gpu/client/vfmg_special.c).
//!
//! Wire formats: the params struct keeps DXMT's size and layout; pointer
//! fields carry references (inline / arena) or client-chosen handles; data
//! that has no field travels in the extra bytes. Objects that are not
//! Objective-C objects (airconv shaders, bitcode, errors) live in the object
//! table as foreign entries and are destroyed only by their own calls.
//!
//! SPDX-License-Identifier: MIT

use super::*;
use vfm_gpu_proto::v1_tables::off;

const REFLECTION_SIZE: usize = 72; // struct MTL_SHADER_REFLECTION (winemetal_layout.json)
const MAX_BYTECODE: u64 = 16 << 20;
const MAX_ARG_NODES: u32 = 16;
const MAX_ARGUMENTS: u32 = 1024;
const MAX_ERROR_TEXT: u64 = 8192;

/// Host file for a guest-named shader cache: $VFM_SHADER_CACHE_DIR (default
/// ~/Library/Caches/vfm/dxmt-shader-cache)/<64-bit FNV-1a of the name>.sqlite.
fn shader_cache_file(name: &[u8]) -> String {
    let dir = std::env::var("VFM_SHADER_CACHE_DIR").unwrap_or_else(|_| {
        format!("{}/Library/Caches/vfm/dxmt-shader-cache", std::env::var("HOME").unwrap_or_else(|_| "/tmp".into()))
    });
    let mut h: u64 = 0xcbf29ce484222325;
    for b in name {
        h = (h ^ *b as u64).wrapping_mul(0x100000001b3);
    }
    format!("{dir}/{h:016x}.sqlite")
}

/// Write the guest-visible handle `h` (or 0) at `off` in a reply copy of params.
fn put(buf: &mut [u8], off: usize, v: u64) -> Result<(), Status> {
    wr(buf, off, v)
}

impl V1 {
    pub(super) fn special<A: Arenas>(
        &mut self,
        index: usize,
        params: &[u8],
        extra: &[u8],
        arenas: &A,
        out: &mut Vec<u8>,
    ) -> Result<(), Status> {
        let name = t::CALL_TABLE[index].name;
        match name {
            "_MTLBlitCommandEncoder_encodeCommands" => self.encode(index, params, extra, arenas, t::TY_BLITENCODER, &t::BLIT_CMDS),
            "_MTLComputeCommandEncoder_encodeCommands" => {
                self.encode(index, params, extra, arenas, t::TY_COMPUTEENCODER, &t::COMPUTE_CMDS)
            }
            "_MTLRenderCommandEncoder_encodeCommands" => {
                self.encode(index, params, extra, arenas, t::TY_RENDERENCODER, &t::RENDER_CMDS)
            }

            // Guest autorelease pools: placeholders (the executor drains its own pool per batch).
            "_NSAutoreleasePool_alloc_init" => self.placeholder(params, t::TY_AUTORELEASEPOOL),
            // Event listeners: placeholders. A notification request names a mirror slot
            // (chosen by the client, in the event_handle field); when the shared event
            // reaches the value, the executor raises the slot and bumps slot 0 (the
            // generation the guest's listener thread waits on), which then sets the
            // guest's Win32 event itself.
            "_SharedEventListener_create" => self.placeholder(params, t::TY_EVENTLISTENER),
            "_SharedEventListener_destroy" => {
                self.take_foreign(rd(params, 0, 8)?, t::TY_EVENTLISTENER)?;
                // bump the generation so the guest's listener thread wakes up and exits
                self.events.pending.lock().unwrap().push((0, 0));
                Ok(())
            }
            "_SharedEventListener_start" => Ok(()),
            "_MTLSharedEvent_setWin32EventAtValue" => {
                let event = self.lookup(rd(params, 0, 8)?, t::TY_SHAREDEVENT, false)?;
                self.lookup(rd(params, 16, 8)?, t::TY_EVENTLISTENER, false)?;
                let slot = rd(params, 8, 8)?;
                if slot == 0 || slot >= p::EVENT_SLOTS as u64 {
                    return Err(Status::BadValue);
                }
                let ctx = Box::into_raw(Box::new((self.events.clone(), slot as u32)));
                crate::metal::event_notify_raw(event, rd(params, 24, 8)?, event_fired, ctx as *mut std::ffi::c_void);
                Ok(())
            }
            // DXMT's shader cache (SQLite, DXMT's own code). The guest's path only selects a
            // cache: it is hashed into a file name inside a host-chosen directory and is
            // never used as a path.
            "_CacheReader_alloc_init" | "_CacheWriter_alloc_init" => {
                let ty = if name.starts_with("_CacheReader") { t::TY_CACHEREADER } else { t::TY_CACHEWRITER };
                let (r, version, h) = (rd(params, 0, 8)?, rd(params, 8, 8)?, rd(params, 16, 8)?);
                self.check_new(h, ty)?;
                let avail = available(r, extra, arenas)?.min(1024);
                let src = self.resolve(r, avail, extra, arenas)?;
                // SAFETY: `avail` bytes resolved above.
                let bytes = unsafe { std::slice::from_raw_parts(src, avail as usize) };
                let n = bytes.iter().position(|b| *b == 0).ok_or(Status::BadValue)?;
                let path = std::ffi::CString::new(shader_cache_file(&bytes[..n])).map_err(|_| Status::BadValue)?;
                let mut p = [0u8; 24];
                wr(&mut p, 0, path.as_ptr() as u64)?;
                wr(&mut p, 8, version)?;
                self.dxmt.call(index, p.as_mut_ptr())?;
                let host = rd(&p, 16, 8)?;
                if host != 0 {
                    self.install(h, host, true);
                }
                let mut reply = params.to_vec();
                put(&mut reply, 0, 0)?;
                put(&mut reply, 16, if host != 0 { h } else { 0 })?;
                out.extend_from_slice(&reply);
                Ok(())
            }
            // Presentation: a host window with a CAMetalLayer per guest swapchain. The HWND is
            // only an opaque tag (window placement memory); DXMT's layer functions do the rest.
            "_CreateMetalViewFromHWND" => {
                let (tag, dev, vh, lh) = (rd(params, 0, 8)?, rd(params, 8, 8)?, rd(params, 16, 8)?, rd(params, 24, 8)?);
                let device = self.lookup(dev, t::TY_DEVICE, false)?;
                self.check_new(vh, t::TY_VIEW)?;
                self.check_new(lh, t::TY_LAYER)?;
                let mut reply = params.to_vec();
                put(&mut reply, 16, 0)?;
                put(&mut reply, 24, 0)?;
                if let Some((view, layer)) = crate::metal::window_create(device, tag) {
                    self.install(vh, view, true);
                    self.install(lh, layer, true);
                    // the view remembers its layer's handle for ReleaseMetalView
                    if let Some(o) = self.objs[t::TY_VIEW as usize][p::handle_index(vh) as usize].as_mut() {
                        o.aux = [p::handle_index(lh), p::handle_gen(lh)];
                    }
                    put(&mut reply, 16, vh)?;
                    put(&mut reply, 24, lh)?;
                }
                out.extend_from_slice(&reply);
                Ok(())
            }
            "_ReleaseMetalView" => {
                let vh = rd(params, 0, 8)?;
                let view = self.lookup(vh, t::TY_VIEW, false)?;
                let aux = self.obj(vh).ok_or(Status::BadHandle)?.aux;
                let lh = p::handle_make(t::TY_LAYER as u8, aux[1], aux[0]);
                let layer = self.lookup(lh, t::TY_LAYER, false)?;
                for h in [vh, lh] {
                    let (ty, idx) = (p::handle_type(h) as usize, p::handle_index(h) as usize);
                    if let Some(o) = self.objs[ty][idx].take() {
                        self.dxmt.release(o.host); // the executor's own reference
                    }
                }
                crate::metal::window_release(view, layer); // the creation references
                Ok(())
            }
            "_MTLCommandBuffer_logs" => Err(Status::Unsupported), // answered by the client (no logs)
            "_DeveloperHUDProperties_instance" | "_DeveloperHUDProperties_addLabel"
            | "_DeveloperHUDProperties_updateLabel" | "_DeveloperHUDProperties_remove" => Err(Status::Unsupported),
            "_WMTGetOSVersion" => {
                let mut p = params.to_vec();
                self.dxmt.call(index, p.as_mut_ptr())?;
                out.extend_from_slice(&p);
                Ok(())
            }
            "_MTLLogContainer_enumerate" => {
                // Diagnostic shader logs: report no entries (see winemetal_schema.py).
                out.extend_from_slice(params);
                let n = out.len();
                out[n - params.len()..].fill(0);
                Ok(())
            }
            "_DispatchData_alloc_init" => {
                let (r, size, h) = (rd(params, 0, 8)?, rd(params, 8, 8)?, rd(params, 16, 8)?);
                self.check_new(h, t::TY_DISPATCHDATA)?;
                let src = self.resolve(r, size, extra, arenas)?;
                // dispatch_data_create with the default destructor copies the bytes.
                let mut p = [0u8; 24];
                wr(&mut p, 0, src as u64)?;
                wr(&mut p, 8, size)?;
                self.dxmt.call(index, p.as_mut_ptr())?;
                let host = rd(&p, 16, 8)?;
                if host != 0 {
                    self.install(h, host, true);
                }
                let mut reply = params.to_vec();
                put(&mut reply, 16, if host != 0 { h } else { 0 })?;
                out.extend_from_slice(&reply);
                Ok(())
            }

            // Blocking waits: a helper queue waits, the reply is written later by the
            // executor thread (EventQueue::replies); other guest threads keep running.
            "_MTLCommandBuffer_waitUntilCompleted" => {
                let cb = self.lookup(rd(params, 0, 8)?, t::TY_COMMANDBUFFER, false)?;
                let ctx = self.defer(params, None, true)?;
                crate::metal::cmdbuf_wait_async(cb, wait_done, ctx);
                Ok(())
            }
            "_MTLSharedEvent_waitUntilSignaledValue" => {
                let ev = self.lookup(rd(params, 0, 8)?, t::TY_SHAREDEVENT, false)?;
                let (value, timeout) = (rd(params, 8, 8)?, rd(params, 16, 8)?);
                let ctx = self.defer(params, Some(24), false)?;
                crate::metal::event_wait_async(ev, value, timeout, wait_done, ctx);
                Ok(())
            }
            "thunk_SM50Initialize" => self.sm50_initialize(index, params, extra, arenas, out),
            "thunk_SM50Compile" => self.sm50_compile(index, params, extra, arenas, out, 1),
            "thunk_SM50CompileGeometryPipelineVertex"
            | "thunk_SM50CompileGeometryPipelineGeometry"
            | "thunk_SM50CompileTessellationPipelineHull"
            | "thunk_SM50CompileTessellationPipelineDomain" => self.sm50_compile(index, params, extra, arenas, out, 2),
            "thunk_SM50Destroy" => self.sm50_destroy(index, params, t::TY_SM50SHADER),
            "thunk_SM50DestroyBitcode" => self.sm50_destroy(index, params, t::TY_SM50BITCODE),
            "thunk_SM50FreeError" => self.sm50_destroy(index, params, t::TY_SM50ERROR),
            "thunk_SM50GetCompiledBitcode" => {
                let host = self.lookup(rd(params, 0, 8)?, t::TY_SM50BITCODE, false)?;
                let dst = rd(params, 8, 8)?;
                let capacity = rd(extra, 0, 8)?;
                let mut data = [0u8; off::SM50_COMPILED_BITCODE__SIZEOF];
                let mut p = [0u8; 16];
                wr(&mut p, 0, host)?;
                wr(&mut p, 8, data.as_mut_ptr() as u64)?;
                self.dxmt.call(index, p.as_mut_ptr())?;
                let ptr = rd(&data, off::SM50_COMPILED_BITCODE__DATA, 8)? as *const u8;
                let size = rd(&data, off::SM50_COMPILED_BITCODE__SIZE, 8)?;
                if dst != 0 && size <= capacity && !ptr.is_null() {
                    let to = self.resolve(dst, size, extra, arenas)?;
                    // SAFETY: airconv owns `size` bytes at `ptr`; `to` was resolved for `size` bytes.
                    unsafe { std::ptr::copy_nonoverlapping(ptr, to, size as usize) };
                }
                out.extend_from_slice(&size.to_le_bytes());
                Ok(())
            }
            "thunk_SM50GetErrorMessage" => {
                let host = self.lookup(rd(params, 0, 8)?, t::TY_SM50ERROR, false)?;
                let cap = rd(params, 16, 8)?.min(MAX_ERROR_TEXT) as usize;
                let want = rd(params, 8, 8)? != 0;
                let buf = self.private_zeroed(cap);
                let mut p = [0u8; 32];
                wr(&mut p, 0, host)?;
                wr(&mut p, 8, if want { buf as u64 } else { 0 })?;
                wr(&mut p, 16, if want { cap as u64 } else { 0 })?;
                self.dxmt.call(index, p.as_mut_ptr())?;
                let mut reply = params.to_vec();
                put(&mut reply, 24, rd(&p, 24, 8)?)?;
                out.extend_from_slice(&reply);
                if want {
                    // SAFETY: private buffer of `cap` bytes.
                    out.extend_from_slice(unsafe { std::slice::from_raw_parts(buf, cap) });
                }
                Ok(())
            }
            "thunk_SM50GetArgumentsInfo" => {
                let h = rd(params, 0, 8)?;
                let host = self.lookup(h, t::TY_SM50SHADER, false)?;
                let [ncb, nargs] = self.obj(h).ok_or(Status::BadHandle)?.aux;
                let es = off::MTL_SM50_SHADER_ARGUMENT__SIZEOF;
                let cb = self.private_zeroed(ncb as usize * es);
                let args = self.private_zeroed(nargs as usize * es);
                let mut p = [0u8; 24];
                wr(&mut p, 0, host)?;
                wr(&mut p, 8, cb as u64)?;
                wr(&mut p, 16, args as u64)?;
                self.dxmt.call(index, p.as_mut_ptr())?;
                out.extend_from_slice(&ncb.to_le_bytes());
                out.extend_from_slice(&nargs.to_le_bytes());
                // SAFETY: private buffers of the sizes allocated above.
                unsafe {
                    out.extend_from_slice(std::slice::from_raw_parts(cb, ncb as usize * es));
                    out.extend_from_slice(std::slice::from_raw_parts(args, nargs as usize * es));
                }
                Ok(())
            }
            _ => Err(Status::Unsupported),
        }
    }

    /// Prepare a deferred reply for the current (synchronous) message.
    fn defer(&mut self, params: &[u8], timeout_flag: Option<usize>, append_value: bool) -> Result<*mut std::ffi::c_void, Status> {
        let (slot, seq) = self.current.ok_or(Status::BadMessage)?; // waits must be SYNC
        self.deferred = true;
        let d = Box::new(Deferred { events: self.events.clone(), slot, seq, reply: params.to_vec(), timeout_flag, append_value });
        Ok(Box::into_raw(d) as *mut std::ffi::c_void)
    }

    /// Client-chosen handle for a host-side placeholder object.
    fn placeholder(&mut self, params: &[u8], ty: u16) -> Result<(), Status> {
        let h = rd(params, 0, 8)?;
        self.check_new(h, ty)?;
        self.install_foreign(h, 0, [0; 2]);
        Ok(())
    }

    fn sm50_destroy(&mut self, index: usize, params: &[u8], ty: u16) -> Result<(), Status> {
        let host = self.take_foreign(rd(params, 0, 8)?, ty)?;
        let mut p = host.to_le_bytes();
        self.dxmt.call(index, p.as_mut_ptr())?;
        Ok(())
    }

    /// Free an airconv error the guest did not ask for.
    fn sm50_drop_error(&self, err: u64) {
        if let Some(i) = t::CALL_TABLE.iter().position(|c| c.name == "thunk_SM50FreeError") {
            let mut p = err.to_le_bytes();
            let _ = self.dxmt.call(i, p.as_mut_ptr());
        }
    }

    /// Install an airconv result (shader/bitcode) and error under the guest's handles.
    fn sm50_results(&mut self, obj: (u64, u64, u16, [u32; 2]), err: (u64, u64), reply: &mut [u8], offs: (usize, usize)) -> Result<(), Status> {
        let (h, host, ty, aux) = obj;
        if host != 0 {
            let _ = ty;
            self.install_foreign(h, host, aux);
        }
        put(reply, offs.0, if host != 0 { h } else { 0 })?;
        let (eh, ehost) = err;
        if ehost != 0 {
            if eh != 0 {
                self.install_foreign(eh, ehost, [0; 2]);
            } else {
                self.sm50_drop_error(ehost);
            }
        }
        put(reply, offs.1, if ehost != 0 && eh != 0 { eh } else { 0 })?;
        Ok(())
    }

    fn sm50_initialize<A: Arenas>(&mut self, index: usize, params: &[u8], extra: &[u8], arenas: &A, out: &mut Vec<u8>) -> Result<(), Status> {
        let (r, size) = (rd(params, 0, 8)?, rd(params, 8, 8)?);
        let (sh, want_refl, eh) = (rd(params, 16, 8)?, rd(params, 24, 8)? != 0, rd(params, 32, 8)?);
        if size == 0 || size > MAX_BYTECODE {
            return Err(Status::BadValue);
        }
        self.check_new(sh, t::TY_SM50SHADER)?;
        if eh != 0 {
            self.check_new(eh, t::TY_SM50ERROR)?;
        }
        // airconv parses the bytecode: give it a private copy (no concurrent guest writes)
        let src = self.resolve(r, size, extra, arenas)?;
        let code = self.private_copy(src, size as usize);
        let refl = self.private_zeroed(REFLECTION_SIZE);
        let (mut shader, mut error) = (0u64, 0u64);
        let mut p = [0u8; 48];
        wr(&mut p, 0, code as u64)?;
        wr(&mut p, 8, size)?;
        wr(&mut p, 16, &mut shader as *mut u64 as u64)?;
        wr(&mut p, 24, refl as u64)?;
        wr(&mut p, 32, &mut error as *mut u64 as u64)?;
        self.dxmt.call(index, p.as_mut_ptr())?;
        // SAFETY: private reflection buffer of REFLECTION_SIZE bytes.
        let refl_bytes = unsafe { std::slice::from_raw_parts(refl, REFLECTION_SIZE) }.to_vec();
        let ncb = rd(&refl_bytes, 8, 4)? as u32;
        let nargs = rd(&refl_bytes, 12, 4)? as u32;
        if shader != 0 && (ncb > MAX_ARGUMENTS || nargs > MAX_ARGUMENTS) {
            return Err(Status::BadValue);
        }
        let mut reply = params.to_vec();
        self.sm50_results((sh, shader, t::TY_SM50SHADER, [ncb, nargs]), (eh, error), &mut reply, (16, 32))?;
        put(&mut reply, 0, 0)?;
        put(&mut reply, 40, rd(&p, 40, 8)?)?;
        out.extend_from_slice(&reply);
        if want_refl {
            out.extend_from_slice(&refl_bytes);
        }
        Ok(())
    }

    /// SM50Compile (one shader) and the pipeline variants (two shaders): params are
    /// [shader...][args][func_name][bitcode][error][ret].
    fn sm50_compile<A: Arenas>(&mut self, index: usize, params: &[u8], extra: &[u8], arenas: &A, out: &mut Vec<u8>, shaders: usize) -> Result<(), Status> {
        let base = shaders * 8;
        let (o_args, o_name, o_bc, o_err, o_ret) = (base, base + 8, base + 16, base + 24, base + 32);
        let mut p = params.to_vec();
        for i in 0..shaders {
            let host = self.lookup(rd(params, i * 8, 8)?, t::TY_SM50SHADER, false)?;
            wr(&mut p, i * 8, host)?;
        }
        let args = self.sm50_args(rd(params, o_args, 8)?, extra, arenas)?;
        wr(&mut p, o_args, args as u64)?;
        let name_ref = rd(params, o_name, 8)?;
        let name = if name_ref == 0 {
            std::ptr::null_mut()
        } else {
            let avail = available(name_ref, extra, arenas)?.min(256);
            let s = self.resolve(name_ref, avail, extra, arenas)?;
            // SAFETY: `avail` bytes resolved above.
            let bytes = unsafe { std::slice::from_raw_parts(s, avail as usize) };
            let n = bytes.iter().position(|b| *b == 0).ok_or(Status::BadValue)?;
            std::str::from_utf8(&bytes[..n]).map_err(|_| Status::BadValue)?;
            self.private_copy(s, n + 1)
        };
        wr(&mut p, o_name, name as u64)?;
        let (bh, eh) = (rd(params, o_bc, 8)?, rd(params, o_err, 8)?);
        self.check_new(bh, t::TY_SM50BITCODE)?;
        if eh != 0 {
            self.check_new(eh, t::TY_SM50ERROR)?;
        }
        let (mut bitcode, mut error) = (0u64, 0u64);
        wr(&mut p, o_bc, &mut bitcode as *mut u64 as u64)?;
        wr(&mut p, o_err, &mut error as *mut u64 as u64)?;
        self.dxmt.call(index, p.as_mut_ptr())?;
        let mut reply = params.to_vec();
        self.sm50_results((bh, bitcode, t::TY_SM50BITCODE, [0; 2]), (eh, error), &mut reply, (o_bc, o_err))?;
        put(&mut reply, o_ret, rd(&p, o_ret, 8)?)?;
        out.extend_from_slice(&reply);
        Ok(())
    }

    /// Rebuild a flattened SM50_SHADER_COMPILATION_ARGUMENT_DATA chain in private memory.
    ///
    /// Wire: [u32 node_count][u32 0] then per node [u32 type][u32 node_len] and
    /// node_len bytes: the argument struct (next = 0, inner pointer = 0) followed
    /// by its array (stream-output elements, input elements, root signature).
    fn sm50_args<A: Arenas>(&mut self, r: u64, extra: &[u8], arenas: &A) -> Result<*mut u8, Status> {
        if r == 0 {
            return Ok(std::ptr::null_mut());
        }
        let total = available(r, extra, arenas)?;
        let base = self.resolve(r, total, extra, arenas)?;
        // SAFETY: `total` bytes resolved above; copied before parsing.
        let wire = unsafe { std::slice::from_raw_parts(base, total as usize) }.to_vec();
        let count = rd(&wire, 0, 4)? as u32;
        if count > MAX_ARG_NODES {
            return Err(Status::BadValue);
        }
        let mut cur = 8usize;
        let mut head: *mut u8 = std::ptr::null_mut();
        let mut prev: *mut u8 = std::ptr::null_mut();
        for _ in 0..count {
            let ty = rd(&wire, cur, 4)? as u32;
            let len = rd(&wire, cur + 4, 4)? as usize;
            let body = wire.get(cur + 8..cur + 8 + len).ok_or(Status::BadMessage)?;
            cur += 8 + ((len + 7) & !7);
            // (struct size, array pointer offset, array byte length)
            let (size, array): (usize, Option<(usize, usize)>) = match ty {
                1 => {
                    let n = rd(body, off::SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA__NUM_ELEMENTS, 4)? as usize;
                    if n > 64 {
                        return Err(Status::BadValue);
                    }
                    (
                        off::SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA__SIZEOF,
                        Some((off::SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA__ELEMENTS, n * off::SM50_STREAM_OUTPUT_ELEMENT__SIZEOF)),
                    )
                }
                2 => (off::SM50_SHADER_COMMON_DATA__SIZEOF, None),
                3 => (off::SM50_SHADER_PSO_PIXEL_SHADER_DATA__SIZEOF, None),
                4 => {
                    let n = rd(body, off::SM50_SHADER_IA_INPUT_LAYOUT_DATA__NUM_ELEMENTS, 4)? as usize;
                    if n > 32 {
                        return Err(Status::BadValue);
                    }
                    (
                        off::SM50_SHADER_IA_INPUT_LAYOUT_DATA__SIZEOF,
                        Some((off::SM50_SHADER_IA_INPUT_LAYOUT_DATA__ELEMENTS, n * off::SM50_IA_INPUT_ELEMENT__SIZEOF)),
                    )
                }
                5 => (off::SM50_SHADER_GS_PASS_THROUGH_DATA__SIZEOF, None),
                6 => (off::SM50_SHADER_PSO_GEOMETRY_SHADER_DATA__SIZEOF, None),
                7 => (off::SM50_SHADER_PSO_TESSELLATOR_DATA__SIZEOF, None),
                8 | 9 => {
                    let n = rd(body, off::SM50_SHADER_ROOT_SIGNATURE_DATA__BYTECODE_LENGTH, 8)?;
                    if n > (1 << 20) {
                        return Err(Status::BadValue);
                    }
                    (off::SM50_SHADER_ROOT_SIGNATURE_DATA__SIZEOF, Some((off::SM50_SHADER_ROOT_SIGNATURE_DATA__BYTECODE, n as usize)))
                }
                _ => return Err(Status::BadValue),
            };
            let alen = array.map_or(0, |a| a.1);
            if len != size + alen || rd(body, 8, 4)? as u32 != ty {
                return Err(Status::BadMessage);
            }
            let node = self.private_copy(body.as_ptr(), size);
            // SAFETY: private node of `size` bytes.
            let ns = unsafe { std::slice::from_raw_parts_mut(node, size) };
            wr(ns, 0, 0)?; // next
            if let Some((poff, n)) = array {
                let arr = if n == 0 { std::ptr::null_mut() } else { self.private_copy(body[size..].as_ptr(), n) };
                wr(ns, poff, arr as u64)?;
            }
            if prev.is_null() {
                head = node;
            } else {
                // SAFETY: previous private node (≥ 8 bytes).
                unsafe { (prev as *mut u64).write_unaligned(node as u64) };
            }
            prev = node;
        }
        Ok(head)
    }

    /// encodeCommands: rebuild the guest's wmtcmd list in private memory.
    ///
    /// Wire: params {encoder, cmd_head (nonzero = commands follow)}; extra is a
    /// sequence of records [u32 record_len][u32 0][command struct][inline data],
    /// each 8-aligned. Pointer fields inside commands carry inline references
    /// relative to the start of the extra bytes.
    fn encode<A: Arenas>(&mut self, index: usize, params: &[u8], extra: &[u8], arenas: &A, enc_ty: u16, table: &[t::Cmd]) -> Result<(), Status> {
        let encoder = self.lookup(rd(params, 0, 8)?, enc_ty, false)?;
        let mut head: *mut u8 = std::ptr::null_mut();
        let mut prev: *mut u8 = std::ptr::null_mut();
        let mut cur = 0usize;
        let (mut outs, mut created) = (Vec::new(), Vec::new());
        while cur < extra.len() {
            // ring messages are padded to 16 bytes
            if extra.len() - cur < 16 && extra[cur..].iter().all(|b| *b == 0) {
                break;
            }
            let len = rd(extra, cur, 4)? as usize;
            if len < 8 + 16 || len % 8 != 0 || cur + len > extra.len() || rd(extra, cur + 4, 4)? != 0 {
                if crate::diag::debug() {
                    eprintln!("v1: encode: bad record at {cur}: len {len}, extra {}", extra.len());
                }
                return Err(Status::BadMessage);
            }
            let ty = rd(extra, cur + 8, 2)? as usize;
            let cmd = table.get(ty).ok_or(Status::BadValue)?;
            let size = cmd.size as usize;
            if size == 0 {
                cur += len; // nop
                continue;
            }
            if size > len - 8 {
                if crate::diag::debug() {
                    eprintln!("v1: encode: command {ty} needs {size} bytes, record has {}", len - 8);
                }
                return Err(Status::BadMessage);
            }
            let node = self.private_copy(extra[cur + 8..].as_ptr(), size);
            // SAFETY: private command of `size` bytes.
            let ns = unsafe { std::slice::from_raw_parts_mut(node, size) };
            wr(ns, t::CMD_NEXT_OFFSET, 0)?;
            self.translate(ns, cmd.desc, extra, arenas, &mut outs, &mut created)?;
            if !outs.is_empty() || !created.is_empty() {
                return Err(Status::BadValue);
            }
            if prev.is_null() {
                head = node;
            } else {
                // SAFETY: previous private command; `next` lies within it.
                unsafe { (prev.add(t::CMD_NEXT_OFFSET) as *mut u64).write_unaligned(node as u64) };
            }
            prev = node;
            cur += len;
        }
        if head.is_null() {
            return Ok(());
        }
        let mut p = [0u8; 16];
        wr(&mut p, 0, encoder)?;
        wr(&mut p, 8, head as u64)?;
        self.dxmt.call(index, p.as_mut_ptr())?;
        Ok(())
    }
}
