//! Protocol v1 special and host-implemented calls (hand-written marshalling;
//! the client side is gpu/client/vfmg_special.c).
//!
//! Wire formats: the params struct keeps DXMT's size and layout; pointer
//! fields carry references (inline / arena) or client-chosen handles; data
//! that has no field travels in the extra bytes. Placeholders (guest autorelease
//! pools, event listeners) live in the object table as foreign entries.
//! Shader translation (airconv) is not here: it runs in the guest (ADR-0014).
//!
//! SPDX-License-Identifier: MIT

use super::*;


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
                    if let Some(o) = self.objs[t::TY_VIEW as usize].get_mut(&p::handle_index(vh)) {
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
                    let (ty, idx) = (p::handle_type(h) as usize, p::handle_index(h));
                    if let Some(o) = self.objs[ty].remove(&idx) {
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
                self.enc.check(name, rd(params, 0, 8)?)?;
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

    /// encodeCommands: rebuild the guest's wmtcmd list in private memory.
    ///
    /// Wire: params {encoder, cmd_head (nonzero = commands follow)}; extra is a
    /// sequence of records [u32 record_len][u32 0][command struct][inline data],
    /// each 8-aligned. Pointer fields inside commands carry inline references
    /// relative to the start of the extra bytes.
    fn encode<A: Arenas>(&mut self, index: usize, params: &[u8], extra: &[u8], arenas: &A, enc_ty: u16, table: &[t::Cmd]) -> Result<(), Status> {
        let encoder = self.lookup(rd(params, 0, 8)?, enc_ty, false)?;
        self.enc.check("_MTLRenderCommandEncoder_encodeCommands", rd(params, 0, 8)?)?;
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
