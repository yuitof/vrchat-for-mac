//! Command buffer and encoder state: Metal does not check its own usage rules on
//! release builds, and breaking them crashes the driver (found by the F2 fuzzer:
//! `encodeWaitForEvent` on a committed command buffer dereferences null in IOGPU).
//! The executor refuses calls that a well-behaved client never makes:
//!
//! - a command buffer accepts encoders, event signals and waits, presents, MetalFX
//!   encodes and `commit` only while it is not committed and has no active encoder;
//! - `waitUntilCompleted` only after `commit` (it would never return otherwise);
//! - an encoder accepts commands and `endEncoding` only while it is active;
//! - a queue hands out a command buffer only while fewer than its
//!   `maxCommandBufferCount` are uncommitted (Metal would block forever: an
//!   uncommitted buffer never completes);
//! - draws and dispatches in an encoder's command stream need a pipeline of the
//!   right kind bound before them (`encodeCommands` streams are checked by
//!   special.rs with `pipeline_kind`/`encoder_pipeline`): Metal dereferences the
//!   missing pipeline (SIGSEGV), and tile dispatch with a render pipeline crashes.
//!
//! SPDX-License-Identifier: MIT

use std::collections::{HashMap, HashSet};

use vfm_gpu_proto::Status;

#[derive(Default, Clone, Copy)]
struct CommandBuffer {
    committed: bool,
    active_encoder: Option<u64>,
    queue: Option<u64>,
}

#[derive(Default, Clone, Copy)]
struct Queue {
    max: u64,
    uncommitted: u64,
}

#[derive(Clone, Copy)]
struct Encoder {
    command_buffer: u64,
    active: bool,
    pipeline: Pipeline,
}

/// What an encoder has bound.
#[derive(Clone, Copy, PartialEq, Debug, Default)]
pub enum Pipeline {
    #[default]
    None,
    /// compute, or render (vertex or mesh)
    Regular,
    /// render pipeline with a tile function only
    Tile,
}

/// What a call requires of its receiver (the handle in its first field).
#[derive(Clone, Copy, PartialEq)]
pub enum Rule {
    None,
    /// command buffer: not committed, no active encoder
    Open,
    /// command buffer: committed
    Committed,
    /// encoder: active
    EncoderActive,
    /// command queue: a free command buffer slot
    QueueSlot,
}

pub fn rule(call: &str) -> Rule {
    match call {
        "_MTLCommandBuffer_commit"
        | "_MTLCommandBuffer_encodeSignalEvent"
        | "_MTLCommandBuffer_encodeWaitForEvent"
        | "_MTLCommandBuffer_presentDrawable"
        | "_MTLCommandBuffer_presentDrawableAfterMinimumDuration"
        | "_MTLCommandBuffer_encodeTemporalScale"
        | "_MTLCommandBuffer_encodeSpatialScale"
        | "_MTLCommandBuffer_blitCommandEncoder"
        | "_MTLCommandBuffer_computeCommandEncoder"
        | "_MTLCommandBuffer_renderCommandEncoder"
        | "_MTLCommandBuffer_blitCommandEncoderWithSampleBuffers" => Rule::Open,
        "_MTLCommandBuffer_waitUntilCompleted" => Rule::Committed,
        "_MTLCommandQueue_commandBuffer" => Rule::QueueSlot,
        "_MTLCommandEncoder_endEncoding"
        | "_MTLBlitCommandEncoder_encodeCommands"
        | "_MTLComputeCommandEncoder_encodeCommands"
        | "_MTLRenderCommandEncoder_encodeCommands" => Rule::EncoderActive,
        _ => Rule::None,
    }
}

#[derive(Default)]
pub struct Encoding {
    command_buffers: HashMap<u64, CommandBuffer>,
    encoders: HashMap<u64, Encoder>,
    queues: HashMap<u64, Queue>,
    tile_pipelines: HashSet<u64>,
}

impl Encoding {
    /// Refuse a call its receiver's state does not allow.
    pub fn check(&self, call: &str, receiver: u64) -> Result<(), Status> {
        let ok = match rule(call) {
            Rule::None => true,
            Rule::Open => {
                let c = self.command_buffers.get(&receiver).copied().unwrap_or_default();
                !c.committed && c.active_encoder.is_none()
            }
            Rule::Committed => self.command_buffers.get(&receiver).is_some_and(|c| c.committed),
            Rule::EncoderActive => self.encoders.get(&receiver).is_some_and(|e| e.active),
            Rule::QueueSlot => self.queues.get(&receiver).is_none_or(|q| q.uncommitted < q.max),
        };
        if ok { Ok(()) } else { Err(Status::BadValue) }
    }

    /// Record the effect of a call that succeeded; `created` is the new object, if any,
    /// and `arg` the call's second field (a queue's command buffer count).
    pub fn after(&mut self, call: &str, receiver: u64, created: Option<u64>, arg: u64) {
        match call {
            "_MTLDevice_newTileRenderPipelineState" => {
                if let Some(p) = created {
                    self.tile_pipelines.insert(p);
                }
            }
            "_MTLDevice_newCommandQueue" => {
                if let Some(q) = created {
                    self.queues.insert(q, Queue { max: arg, uncommitted: 0 });
                }
            }
            "_MTLCommandQueue_commandBuffer" => {
                if let Some(c) = created {
                    self.command_buffers.insert(c, CommandBuffer { queue: Some(receiver), ..Default::default() });
                    if let Some(q) = self.queues.get_mut(&receiver) {
                        q.uncommitted += 1;
                    }
                }
            }
            "_MTLCommandBuffer_commit" => {
                let c = self.command_buffers.entry(receiver).or_default();
                c.committed = true;
                if let Some(q) = c.queue.and_then(|q| self.queues.get_mut(&q)) {
                    q.uncommitted = q.uncommitted.saturating_sub(1);
                }
            }
            "_MTLCommandBuffer_blitCommandEncoder"
            | "_MTLCommandBuffer_computeCommandEncoder"
            | "_MTLCommandBuffer_renderCommandEncoder"
            | "_MTLCommandBuffer_blitCommandEncoderWithSampleBuffers" => {
                if let Some(e) = created {
                    self.command_buffers.entry(receiver).or_default().active_encoder = Some(e);
                    self.encoders.insert(e, Encoder { command_buffer: receiver, active: true, pipeline: Pipeline::None });
                }
            }
            "_MTLCommandEncoder_endEncoding" => {
                if let Some(e) = self.encoders.get_mut(&receiver) {
                    e.active = false;
                    let cb = e.command_buffer;
                    if let Some(c) = self.command_buffers.get_mut(&cb) {
                        if c.active_encoder == Some(receiver) {
                            c.active_encoder = None;
                        }
                    }
                }
            }
            _ => {}
        }
    }

    /// The guest's object is gone from the table.
    pub fn forget(&mut self, h: u64) {
        // an uncommitted buffer gives its slot back when freed
        if let Some(c) = self.command_buffers.remove(&h) {
            if let Some(q) = c.queue.filter(|_| !c.committed).and_then(|q| self.queues.get_mut(&q)) {
                q.uncommitted = q.uncommitted.saturating_sub(1);
            }
        }
        self.encoders.remove(&h);
        self.queues.remove(&h);
        self.tile_pipelines.remove(&h);
    }

    /// The kind of a pipeline handle (as the guest names it).
    pub fn pipeline_kind(&self, h: u64) -> Pipeline {
        if self.tile_pipelines.contains(&h) { Pipeline::Tile } else { Pipeline::Regular }
    }

    /// What `encoder` has bound so far (from earlier `encodeCommands` streams).
    pub fn encoder_pipeline(&self, encoder: u64) -> Pipeline {
        self.encoders.get(&encoder).map_or(Pipeline::None, |e| e.pipeline)
    }

    /// Record what a stream left bound, once DXMT has encoded it.
    pub fn set_encoder_pipeline(&mut self, encoder: u64, p: Pipeline) {
        if let Some(e) = self.encoders.get_mut(&encoder) {
            e.pipeline = p;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn queue_slots() {
        let mut e = Encoding::default();
        e.after("_MTLDevice_newCommandQueue", 1, Some(10), 2);
        let get = "_MTLCommandQueue_commandBuffer";
        assert!(e.check(get, 10).is_ok());
        e.after(get, 10, Some(20), 0);
        e.after(get, 10, Some(21), 0);
        assert!(e.check(get, 10).is_err(), "two uncommitted buffers fill a queue of two");
        e.after("_MTLCommandBuffer_commit", 20, None, 0);
        assert!(e.check(get, 10).is_ok(), "commit frees the slot");
        e.after(get, 10, Some(22), 0);
        assert!(e.check(get, 10).is_err());
        e.forget(21);
        assert!(e.check(get, 10).is_ok(), "freeing an uncommitted buffer frees its slot");
        e.forget(20); // committed: no second release
        e.after(get, 10, Some(23), 0);
        assert!(e.check(get, 10).is_err());
        assert!(e.check(get, 99).is_ok(), "unknown queues are not limited");
    }

    #[test]
    fn pipelines() {
        let mut e = Encoding::default();
        e.after("_MTLCommandQueue_commandBuffer", 10, Some(20), 0);
        e.after("_MTLCommandBuffer_renderCommandEncoder", 20, Some(30), 0);
        e.after("_MTLDevice_newTileRenderPipelineState", 1, Some(40), 0);
        assert_eq!(e.encoder_pipeline(30), Pipeline::None);
        assert_eq!(e.pipeline_kind(40), Pipeline::Tile);
        assert_eq!(e.pipeline_kind(41), Pipeline::Regular);
        e.set_encoder_pipeline(30, Pipeline::Tile);
        assert_eq!(e.encoder_pipeline(30), Pipeline::Tile);
        e.forget(40);
        assert_eq!(e.pipeline_kind(40), Pipeline::Regular);
    }

    #[test]
    fn encoders() {
        let mut e = Encoding::default();
        e.after("_MTLCommandQueue_commandBuffer", 10, Some(20), 0);
        e.after("_MTLCommandBuffer_renderCommandEncoder", 20, Some(30), 0);
        assert!(e.check("_MTLCommandBuffer_commit", 20).is_err(), "encoder still active");
        assert!(e.check("_MTLRenderCommandEncoder_encodeCommands", 30).is_ok());
        e.after("_MTLCommandEncoder_endEncoding", 30, None, 0);
        assert!(e.check("_MTLRenderCommandEncoder_encodeCommands", 30).is_err());
        assert!(e.check("_MTLCommandBuffer_waitUntilCompleted", 20).is_err(), "not committed");
        e.after("_MTLCommandBuffer_commit", 20, None, 0);
        assert!(e.check("_MTLCommandBuffer_waitUntilCompleted", 20).is_ok());
        assert!(e.check("_MTLCommandBuffer_encodeWaitForEvent", 20).is_err(), "committed");
    }
}
