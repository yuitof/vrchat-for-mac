//! Deferred creation of render and mesh pipelines using DXMT's existing thunks.
//! SPDX-License-Identifier: MIT

use super::{Arenas, Dxmt, EventQueue, OP_BASE, V1, p, rd, restore, t, wr};
use p::Status;
use std::collections::HashSet;
use std::ffi::c_void;
use std::sync::Arc;
use std::time::Instant;

unsafe extern "C" {
    fn vfmx_pipeline_compile_async(work: extern "C" fn(*mut c_void), ctx: *mut c_void);
}

#[derive(Default)]
pub(super) struct PendingPipelines {
    outputs: HashSet<(u16, u32)>,
}

fn handle_key(h: u64) -> (u16, u32) {
    (u16::from(p::handle_type(h)), p::handle_index(h))
}

impl PendingPipelines {
    pub(super) fn reserves(&self, ty: u16, index: u32) -> bool {
        self.outputs.contains(&(ty, index))
    }

    pub(super) fn at_quota(&self, ty: u16, live: usize) -> bool {
        live + self.outputs.len() >= super::MAX_OBJECTS
            && live
                + self
                    .outputs
                    .iter()
                    .filter(|(reserved, _)| *reserved == ty)
                    .count()
                >= super::MAX_OBJECTS
    }
}

struct PipelineCall {
    dxmt: Dxmt,
    index: usize,
    params: Vec<u8>,
    original: Vec<u8>,
    // The translated descriptor and its arrays point into these allocations.
    _scratch: Vec<Box<[u8]>>,
    inputs: Vec<u64>,
    // Output offsets in params and the corresponding guest handles, in wire order.
    outputs: Vec<(usize, u64)>,
}

impl Drop for PipelineCall {
    fn drop(&mut self) {
        for &obj in &self.inputs {
            self.dxmt.release(obj);
        }
        // The two thunks return owned objects. Release any result the context
        // has not installed, including a late result after guest teardown.
        for &(offset, _) in &self.outputs {
            let obj = rd(&self.params, offset, 8).expect("validated pipeline output offset");
            if obj != 0 {
                self.dxmt.release(obj);
            }
        }
    }
}

struct Work {
    events: Arc<EventQueue>,
    call: PipelineCall,
    slot: u32,
    seq: u64,
}

pub(super) struct CompletedPipeline {
    call: PipelineCall,
    result: Result<i32, Status>,
    slot: u32,
    seq: u64,
}

pub(crate) struct PipelineReply {
    pub slot: u32,
    pub seq: u64,
    pub opcode: u16,
    pub status: Status,
    pub body: Vec<u8>,
}

extern "C" fn compile(ctx: *mut c_void) {
    // SAFETY: this is the Box allocated in compile_pipeline. GCD runs it once.
    let Work {
        events,
        mut call,
        slot,
        seq,
    } = *unsafe { Box::from_raw(ctx.cast::<Work>()) };
    let start = Instant::now();
    let result = call.dxmt.call(call.index, call.params.as_mut_ptr());
    let elapsed = start.elapsed();
    if crate::diag::stats() && elapsed.as_millis() >= 50 {
        eprintln!(
            "vfmg-stats: [{}] {} compiled in {:.1} ms (seq {seq})",
            super::clock(),
            t::CALL_TABLE[call.index].name,
            elapsed.as_secs_f64() * 1000.0
        );
    }
    events.pipelines.lock().unwrap().push(CompletedPipeline {
        call,
        result,
        slot,
        seq,
    });
    events.wake();
}

impl V1 {
    pub(super) fn compile_pipeline<A: Arenas>(
        &mut self,
        index: usize,
        original: &[u8],
        extra: &[u8],
        arenas: &A,
        out: &mut Vec<u8>,
    ) -> Result<(), Status> {
        let (slot, seq) = self.current.ok_or(Status::BadMessage)?;
        let call = &t::CALL_TABLE[index];
        let mut params = original.to_vec();
        let mut outs = Vec::new();
        let mut handles = Vec::new();
        self.scratch.clear();
        let translated = self.translate(
            &mut params,
            call.desc,
            extra,
            arenas,
            &mut outs,
            &mut handles,
        );
        let scratch = std::mem::take(&mut self.scratch);
        translated?;
        // These thunks only write owned handles at the top level. Preserve
        // the generic marshaller's reply layout and handle bitmap.
        let output_offsets: Vec<_> = call
            .desc
            .iter()
            .filter(|d| d.kind == t::K_HANDLE_OUT)
            .map(|d| d.offset as usize)
            .collect();
        if !outs.is_empty()
            || call.flags & t::CF_OWNED == 0
            || output_offsets.len() != handles.len()
        {
            return Err(Status::Unsupported);
        }
        let outputs: Vec<_> = output_offsets
            .into_iter()
            .zip(handles)
            .map(|(offset, (_, handle))| (offset, handle))
            .collect();
        let mut inputs = Vec::new();
        let may_defer = collect_inputs(&params, call.desc, &scratch, &mut inputs)?;
        if may_defer {
            for &obj in &inputs {
                self.dxmt.retain(obj);
            }
        } else {
            inputs.clear();
        }
        let mut work = PipelineCall {
            dxmt: self.dxmt.clone(),
            index,
            params,
            original: original.to_vec(),
            _scratch: scratch,
            inputs,
            outputs,
        };
        if !may_defer {
            // Serialize explicit binary archive access with other executor calls.
            let result = work.dxmt.call(index, work.params.as_mut_ptr());
            return self.finish_pipeline(work, result, out);
        }
        self.pipelines
            .outputs
            .extend(work.outputs.iter().map(|&(_, h)| handle_key(h)));
        self.deferred = true;
        let ctx = Box::into_raw(Box::new(Work {
            events: self.events.clone(),
            call: work,
            slot,
            seq,
        }));
        unsafe { vfmx_pipeline_compile_async(compile, ctx.cast()) };
        Ok(())
    }

    fn finish_pipeline(
        &mut self,
        mut call: PipelineCall,
        result: Result<i32, Status>,
        out: &mut Vec<u8>,
    ) -> Result<(), Status> {
        let status = result?;
        let mut created = 0u64;
        for (i, &(offset, handle)) in call.outputs.iter().enumerate() {
            let host = rd(&call.params, offset, 8)?;
            if host != 0 {
                wr(&mut call.params, offset, 0)?;
                self.install(handle, host, true);
                created |= 1 << i;
            }
        }
        let mut reply = call.params.clone();
        restore(&mut reply, &call.original, t::CALL_TABLE[call.index].desc);
        out.extend_from_slice(&reply);
        out.extend_from_slice(&created.to_le_bytes());
        if status == 0 {
            Ok(())
        } else {
            Err(Status::MetalError)
        }
    }

    pub(crate) fn take_pipeline_replies(&mut self) -> Vec<PipelineReply> {
        let completed = std::mem::take(&mut *self.events.pipelines.lock().unwrap());
        completed
            .into_iter()
            .map(|done| {
                for &(_, handle) in &done.call.outputs {
                    self.pipelines.outputs.remove(&handle_key(handle));
                }
                let mut body = Vec::new();
                let opcode = OP_BASE + done.call.index as u16;
                let status = self
                    .finish_pipeline(done.call, done.result, &mut body)
                    .err()
                    .unwrap_or(Status::Ok);
                PipelineReply {
                    slot: done.slot,
                    seq: done.seq,
                    opcode,
                    status,
                    body,
                }
            })
            .collect()
    }
}

/// Collect only retained Metal inputs from already-validated private data.
/// The worker handles immutable shader functions and device references. Calls
/// involving caller-provided archives stay on the executor to preserve ordering.
fn collect_inputs(
    bytes: &[u8],
    descs: &[t::Desc],
    scratch: &[Box<[u8]>],
    inputs: &mut Vec<u64>,
) -> Result<bool, Status> {
    for d in descs {
        let offset = d.offset as usize;
        match d.kind {
            t::K_HANDLE_IN | t::K_HANDLE_IN_OPT => {
                let host = rd(bytes, offset, 8)?;
                if host != 0 {
                    if d.arg == t::TY_BINARYARCHIVE {
                        return Ok(false);
                    }
                    if !matches!(d.arg, t::TY_DEVICE | t::TY_FUNCTION) {
                        return Err(Status::Unsupported);
                    }
                    inputs.push(host);
                }
            }
            t::K_PTR_IN => {
                let ptr = rd(bytes, offset, 8)?;
                let desc = &t::STRUCTS[d.arg as usize];
                let data = scratch
                    .iter()
                    .find(|data| data.as_ptr() as u64 == ptr)
                    .ok_or(Status::BadMemory)?;
                if !collect_inputs(data, desc.desc, scratch, inputs)? {
                    return Ok(false);
                }
            }
            t::K_HANDLE_ARRAY_IN if d.arg == t::TY_BINARYARCHIVE => {
                if rd(bytes, d.len_offset as usize, d.len_width as usize)? != 0 {
                    return Ok(false);
                }
            }
            t::K_HANDLE_OUT | t::K_ENUM | t::K_RANGE | t::K_MUST_BE_ZERO => {}
            _ => return Err(Status::Unsupported),
        }
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Blobs, Context, Region, shm};
    use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
    use std::time::Duration;

    const DEVICE: u64 = 0x1000;
    const FUNCTION: u64 = 0x2000;
    const PIPELINE: u64 = 0x3000;
    const ERROR: u64 = 0x4000;
    const LATENCY: Duration = Duration::from_millis(300);

    static FUNCTIONS: AtomicI64 = AtomicI64::new(0);
    static COMPILING: AtomicBool = AtomicBool::new(false);
    static SUCCEED: AtomicBool = AtomicBool::new(true);

    unsafe extern "C" fn retain(obj: *mut c_void) -> i32 {
        if unsafe { obj.cast::<u64>().read_unaligned() } == FUNCTION {
            FUNCTIONS.fetch_add(1, Ordering::Relaxed);
        }
        0
    }

    unsafe extern "C" fn release(obj: *mut c_void) -> i32 {
        if unsafe { obj.cast::<u64>().read_unaligned() } == FUNCTION {
            FUNCTIONS.fetch_sub(1, Ordering::Relaxed);
        }
        0
    }

    unsafe extern "C" fn slow_compile(params: *mut c_void) -> i32 {
        COMPILING.store(true, Ordering::Release);
        std::thread::sleep(LATENCY);
        let args = unsafe { std::slice::from_raw_parts_mut(params.cast::<u8>(), 32) };
        if SUCCEED.load(Ordering::Relaxed) {
            args[24..32].copy_from_slice(&PIPELINE.to_le_bytes());
        } else {
            args[16..24].copy_from_slice(&ERROR.to_le_bytes());
        }
        0
    }

    struct NoBlobs;
    impl Blobs for NoBlobs {
        fn resolve(&self, _: u32) -> Option<Region> {
            None
        }
    }

    fn submit(ctx: &mut Context<NoBlobs>, op: u16, slot: u32, seq: u64, body: &[u8]) {
        let hdr = p::Msg {
            size: (size_of::<p::Msg>() + body.len()) as u32,
            opcode: op,
            flags: p::F_SYNC,
            reply_slot: slot,
            seq,
            reserved: 0,
        };
        ctx.dispatch(&hdr, body);
    }

    fn reply(ctrl: &Region, slot: u32) -> &p::ReplySlot {
        // This test reads replies on the executor thread after dispatching.
        unsafe {
            &*ctrl
                .ptr
                .add(p::OFF_SLOTS + slot as usize * size_of::<p::ReplySlot>())
                .cast()
        }
    }

    #[test]
    fn pipeline_compile_leaves_other_replies_unblocked() {
        let index = t::CALL_TABLE
            .iter()
            .position(|c| c.name == "_MTLDevice_newRenderPipelineState")
            .unwrap();
        let mut table: Vec<Option<super::super::UnixFn>> = vec![None; t::CALLS];
        table[0] = Some(retain);
        table[1] = Some(release);
        table[index] = Some(slow_compile);
        let dxmt = Dxmt {
            funcs: table.as_ptr(),
        };
        let name = format!("/vfm-compile-{}", std::process::id());
        let ctrl = shm::map(&name, p::CONTROL_BLOB_BYTES as usize, true).unwrap();
        shm::unlink(&name);
        let _mapping = shm::Mapping(ctrl);
        let mut ctx = Context::new(ctrl, NoBlobs).unwrap();
        ctx.enable_v1(dxmt, None);
        let device = p::handle_make(t::TY_DEVICE as u8, 1, 1);
        let function = p::handle_make(t::TY_FUNCTION as u8, 1, 1);
        let pipeline = p::handle_make(t::TY_RENDERPIPELINE as u8, 1, 1);
        let error = p::handle_make(t::TY_ERROR as u8, 1, 1);
        let v = ctx.v1.as_mut().unwrap();
        FUNCTIONS.store(1, Ordering::Relaxed);
        v.install(device, DEVICE, true);
        v.install(function, FUNCTION, true);

        let call = &t::CALL_TABLE[index];
        let desc = &t::STRUCTS[call.desc[1].arg as usize];
        let mut body = vec![0u8; call.params_size as usize + desc.size as usize];
        for (offset, value) in [
            (0, device),
            (8, super::super::REF_INLINE),
            (16, error),
            (24, pipeline),
        ] {
            wr(&mut body, offset, value).unwrap();
        }
        let info = &mut body[call.params_size as usize..];
        for d in desc.desc {
            let value = match d.kind {
                t::K_HANDLE_IN => function,
                t::K_ENUM => t::ENUMS[d.arg as usize].values[0],
                t::K_RANGE => t::RANGES[d.arg as usize].0,
                _ => continue,
            };
            let width = usize::from(d.len_width.max(1));
            let width = if d.kind == t::K_HANDLE_IN { 8 } else { width };
            let offset = d.offset as usize;
            info[offset..offset + width].copy_from_slice(&value.to_le_bytes()[..width]);
        }

        let opcode = OP_BASE + index as u16;
        let start = Instant::now();
        submit(&mut ctx, opcode, 0, 1, &body);
        while !COMPILING.load(Ordering::Acquire) {
            assert!(
                start.elapsed() < Duration::from_secs(3),
                "compiler did not start"
            );
            std::thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(reply(&ctrl, 0).done_seq, 0);
        assert!(
            ctx.v1
                .as_ref()
                .unwrap()
                .pipelines
                .reserves(t::TY_RENDERPIPELINE, 1)
        );
        // Unrelated work and release of an input can pass the pending compile.
        submit(&mut ctx, p::op::NOP, 1, 2, &[]);
        assert_eq!(reply(&ctrl, 1).done_seq, 2);
        assert_eq!(reply(&ctrl, 0).done_seq, 0);
        println!(
            "unrelated reply completed in {:.2} ms during a 300 ms pipeline compile",
            start.elapsed().as_secs_f64() * 1000.0
        );
        submit(&mut ctx, OP_BASE + 1, 1, 3, &function.to_le_bytes());
        assert_eq!(FUNCTIONS.load(Ordering::Relaxed), 1);

        while reply(&ctrl, 0).done_seq == 0 {
            assert!(
                start.elapsed() < Duration::from_secs(3),
                "no pipeline reply"
            );
            ctx.flush_events();
            std::thread::sleep(Duration::from_millis(1));
        }
        let result = reply(&ctrl, 0);
        assert_eq!(result.done_seq, 1);
        assert_eq!(result.status, Status::Ok as u32);
        assert_eq!(&result.data[..32], &body[..32]);
        assert_eq!(rd(&result.data, 32, 8), Ok(2));
        assert_eq!(
            ctx.v1
                .as_ref()
                .unwrap()
                .lookup(pipeline, t::TY_RENDERPIPELINE, false),
            Ok(PIPELINE)
        );
        assert_eq!(FUNCTIONS.load(Ordering::Relaxed), 0);

        // An unsuccessful Metal compile returns the error handle through the
        // same deferred wire reply, while the failed pipeline slot stays free.
        ctx.v1.as_mut().unwrap().install(function, FUNCTION, true);
        submit(&mut ctx, OP_BASE + 1, 1, 4, &pipeline.to_le_bytes());
        SUCCEED.store(false, Ordering::Relaxed);
        submit(&mut ctx, opcode, 0, 5, &body);
        let start = Instant::now();
        while reply(&ctrl, 0).done_seq < 5 {
            assert!(
                start.elapsed() < Duration::from_secs(3),
                "no pipeline error reply"
            );
            ctx.flush_events();
            std::thread::sleep(Duration::from_millis(1));
        }
        let result = reply(&ctrl, 0);
        assert_eq!(result.status, Status::Ok as u32);
        assert_eq!(rd(&result.data, 32, 8), Ok(1));
        let v = ctx.v1.as_ref().unwrap();
        assert_eq!(v.lookup(error, t::TY_ERROR, false), Ok(ERROR));
        assert_eq!(v.check_new(pipeline, t::TY_RENDERPIPELINE), Ok(()));
    }
}
