//! vfm-gpu wire protocol: Rust mirror of `vfm_gpu_proto.h` (the canonical
//! layout). Sizes are asserted at compile time here and field offsets are
//! compared with the C header by `tests/layout.rs` (L1).
//!
//! SPDX-License-Identifier: MIT
#![no_std]
#![allow(non_camel_case_types)]

use core::mem::size_of;

pub const MAGIC: u32 = 0x474d_4656; // "VFMG"
pub const PROTO_MAJOR: u16 = 0;
pub const PROTO_MINOR: u16 = 1;
pub const CAPSET_ID: u32 = 29;

pub const PAGE: u32 = 16384;
pub const CONTROL_BLOB_BYTES: u32 = 4 << 20;
pub const RING_BYTES: u32 = 1 << 20;
pub const REPLY_SLOTS: u32 = 32;
pub const REPLY_SLOT_DATA: usize = 16384;
pub const EVENT_SLOTS: u32 = 4096;
pub const MSG_ALIGN: u32 = 16;
pub const MAX_MSG: u32 = RING_BYTES / 2;
pub const MAX_ARENAS: u32 = 256;
pub const MAX_NAME: u32 = 256;
pub const MAX_INLINE_BYTES: u32 = 4096;

pub const OFF_HEADER: usize = 0;
pub const OFF_RING_CTRL: usize = PAGE as usize;
pub const OFF_RING_DATA: usize = 2 * PAGE as usize;
pub const OFF_SLOTS: usize = OFF_RING_DATA + RING_BYTES as usize;
pub const OFF_EVENTS: usize = OFF_SLOTS + REPLY_SLOTS as usize * size_of::<ReplySlot>();
pub const OFF_ERROR: usize = OFF_EVENTS + EVENT_SLOTS as usize * size_of::<u64>();
pub const OFF_CAPS: usize = OFF_ERROR + PAGE as usize;

pub type Handle = u64;

pub const fn handle_type(h: Handle) -> u8 { (h >> 56) as u8 }
pub const fn handle_gen(h: Handle) -> u32 { ((h >> 32) & 0xff_ffff) as u32 }
pub const fn handle_index(h: Handle) -> u32 { h as u32 }
pub const fn handle_make(ty: u8, generation: u32, index: u32) -> Handle {
    ((ty as u64) << 56) | (((generation & 0xff_ffff) as u64) << 32) | index as u64
}

#[repr(C)] #[derive(Clone, Copy, Debug, Default)]
pub struct Header { pub magic: u32, pub proto_major: u16, pub proto_minor: u16, pub ring_bytes: u32,
    pub slot_count: u32, pub slot_data_bytes: u32, pub event_slots: u32, pub client_features: u64,
    pub reserved: [u64; 4] }

#[repr(C)] #[derive(Clone, Copy)]
pub struct RingCtrl { pub head: u64, pub pad0: [u8; 120], pub tail: u64, pub host_idle: u32,
    pub reserved0: u32, pub pad1: [u8; 112] }

#[repr(C)] #[derive(Clone, Copy)]
pub struct ReplySlot { pub done_seq: u64, pub status: u32, pub out_len: u32, pub waiting: u32,
    pub reserved: [u32; 11], pub data: [u8; REPLY_SLOT_DATA] }

#[repr(C)] #[derive(Clone, Copy, Debug, Default)]
pub struct ErrorRecord { pub sticky_status: u32, pub context_lost: u32, pub failing_seq: u64,
    pub failing_opcode: u16, pub reserved0: u16, pub error_count: u32, pub reserved: [u64; 5] }

#[repr(u32)] #[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status { Ok = 0, BadMessage = 1, BadHandle = 2, BadMemory = 3, BadValue = 4, Unsupported = 5,
    OutOfMemory = 6, MetalError = 7, Timeout = 8, DeviceLost = 9 }

pub const F_SYNC: u16 = 1 << 0;
pub const F_PAD: u16 = 1 << 1;
pub const F_KNOWN: u16 = F_SYNC | F_PAD;

#[repr(C)] #[derive(Clone, Copy, Debug, Default)]
pub struct Msg { pub size: u32, pub opcode: u16, pub flags: u16, pub seq: u64, pub reply_slot: u32, pub reserved: u32 }

#[repr(u8)] #[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Type { None = 0, Queue = 1, Buffer = 2, Texture = 3, Library = 4, Function = 5, RenderPipeline = 6,
    SharedEvent = 7, CommandBuffer = 8, RenderEncoder = 9 }
pub const TYPE_COUNT: usize = 10;

#[repr(C)] #[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MemRef { pub arena: u32, pub reserved: u32, pub offset: u64, pub length: u64 }

pub mod op {
    pub const HELLO: u16 = 0x0001; pub const ARENA_REGISTER: u16 = 0x0002; pub const ARENA_UNREGISTER: u16 = 0x0003;
    pub const NOP: u16 = 0x0004; pub const RETAIN: u16 = 0x0010; pub const RELEASE: u16 = 0x0011;
    pub const NEW_COMMAND_QUEUE: u16 = 0x0100; pub const NEW_BUFFER: u16 = 0x0101; pub const NEW_TEXTURE: u16 = 0x0102;
    pub const NEW_LIBRARY: u16 = 0x0103; pub const NEW_FUNCTION: u16 = 0x0104; pub const NEW_RENDER_PIPELINE: u16 = 0x0105;
    pub const NEW_SHARED_EVENT: u16 = 0x0106; pub const COMMAND_BUFFER: u16 = 0x0200; pub const RENDER_ENCODER: u16 = 0x0201;
    pub const RENDER_ENCODE: u16 = 0x0202; pub const END_ENCODING: u16 = 0x0203; pub const ENCODE_SIGNAL_EVENT: u16 = 0x0204;
    pub const COMMIT: u16 = 0x0205; pub const WAIT_EVENT: u16 = 0x0206; pub const TEXTURE_READ: u16 = 0x0300;
}

#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct Hello { pub proto_major: u16, pub proto_minor: u16, pub reserved: u32, pub client_features: u64 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct HelloReply { pub proto_major: u16, pub proto_minor: u16, pub caps_offset: u32, pub features: u64 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct ArenaRegister { pub arena: u32, pub blob: u32, pub size: u64 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct ArenaUnregister { pub arena: u32, pub reserved: u32 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct HandleOp { pub handle: Handle }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct NewCommandQueue { pub handle: Handle, pub max_command_buffers: u64 }
pub const STORAGE_SHARED: u32 = 0;
pub const STORAGE_PRIVATE: u32 = 2;
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct NewBuffer { pub handle: Handle, pub length: u64, pub storage: u32, pub reserved: u32, pub memory: MemRef }
pub mod pixel { pub const RGBA8_UNORM: u32 = 70; pub const BGRA8_UNORM: u32 = 80; pub const RGBA16_FLOAT: u32 = 115; pub const RGBA32_FLOAT: u32 = 125; pub const DEPTH32_FLOAT: u32 = 252; }
pub const USAGE_SHADER_READ: u32 = 1; pub const USAGE_SHADER_WRITE: u32 = 2; pub const USAGE_RENDER_TARGET: u32 = 4;
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct NewTexture { pub handle: Handle, pub pixel_format: u32, pub width: u32, pub height: u32, pub usage: u32, pub storage: u32, pub reserved: u32 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct NewLibrary { pub handle: Handle, pub kind: u32, pub reserved: u32, pub code: MemRef }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct NewFunction { pub handle: Handle, pub library: Handle, pub name_len: u32, pub reserved: u32 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct NewRenderPipeline { pub handle: Handle, pub vertex_function: Handle, pub fragment_function: Handle, pub color_formats: [u32; 8], pub depth_format: u32, pub sample_count: u32 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct NewSharedEvent { pub handle: Handle, pub mirror_slot: u32, pub reserved: u32 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct CommandBuffer { pub handle: Handle, pub queue: Handle }
pub const LOAD_DONT_CARE: u32 = 0; pub const LOAD_LOAD: u32 = 1; pub const LOAD_CLEAR: u32 = 2;
pub const STORE_DONT_CARE: u32 = 0; pub const STORE_STORE: u32 = 1;
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct ColorAttachment { pub texture: Handle, pub load_action: u32, pub store_action: u32, pub clear: [f64; 4] }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct RenderEncoder { pub handle: Handle, pub command_buffer: Handle, pub color: [ColorAttachment; 8] }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct RenderEncode { pub encoder: Handle, pub record_count: u32, pub record_bytes: u32 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct EncodeSignalEvent { pub command_buffer: Handle, pub event: Handle, pub value: u64 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct WaitEvent { pub event: Handle, pub value: u64, pub timeout_ns: u64 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct TextureRead { pub texture: Handle, pub x: u32, pub y: u32, pub width: u32, pub height: u32, pub bytes_per_row: u32, pub reserved: u32, pub destination: MemRef }

#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct Rec { pub ty: u16, pub size: u16, pub reserved: u32 }
pub mod rec { pub const SET_PIPELINE: u16 = 1; pub const SET_VERTEX_BUFFER: u16 = 2; pub const SET_VERTEX_BYTES: u16 = 3; pub const SET_VIEWPORT: u16 = 4; pub const DRAW: u16 = 5; }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct RecSetPipeline { pub rec: Rec, pub pipeline: Handle }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct RecSetVertexBuffer { pub rec: Rec, pub buffer: Handle, pub offset: u64, pub index: u32, pub reserved: u32 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct RecSetVertexBytes { pub rec: Rec, pub index: u32, pub length: u32 }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct RecSetViewport { pub rec: Rec, pub origin_x: f64, pub origin_y: f64, pub width: f64, pub height: f64, pub znear: f64, pub zfar: f64 }
pub mod prim { pub const POINT: u32 = 0; pub const LINE: u32 = 1; pub const LINE_STRIP: u32 = 2; pub const TRIANGLE: u32 = 3; pub const TRIANGLE_STRIP: u32 = 4; }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct RecDraw { pub rec: Rec, pub primitive: u32, pub instance_count: u32, pub vertex_start: u64, pub vertex_count: u64, pub base_instance: u32, pub reserved: u32 }

#[repr(C)] #[derive(Clone, Copy)]
pub struct Caps { pub magic: u32, pub size: u32, pub macos_major: u32, pub macos_minor: u32, pub macos_patch: u32,
    pub unified_memory: u32, pub gpu_families: u64, pub registry_id: u64, pub max_buffer_length: u64,
    pub recommended_working_set: u64, pub argument_buffers_tier: u32, pub reserved0: u32,
    pub device_name: [u8; 64], pub reserved: [u64; 8] }
pub mod family { pub const APPLE7: u32 = 0; pub const APPLE8: u32 = 1; pub const APPLE9: u32 = 2; pub const APPLE10: u32 = 3; pub const MAC2: u32 = 8; pub const METAL3: u32 = 16; pub const METAL4: u32 = 17; }

pub const VGPU_RING_KICK: u32 = 0;
pub const VGPU_RING_WAIT: u32 = 1;
pub mod vgpu { pub const KICK: u32 = 1; pub const WAIT_REPLY: u32 = 2; pub const WAIT_EVENT: u32 = 3; pub const WAIT_SPACE: u32 = 4; }
#[repr(C)] #[derive(Clone, Copy, Debug, Default)] pub struct VgpuCmd { pub ty: u32, pub index: u32, pub value: u64, pub reserved: u64 }

const _: () = {
    assert!(size_of::<VgpuCmd>() == 24);
    assert!(size_of::<Header>() == 64);
    assert!(size_of::<RingCtrl>() == 256);
    assert!(size_of::<ReplySlot>() == 64 + REPLY_SLOT_DATA);
    assert!(size_of::<ErrorRecord>() == 64);
    assert!(size_of::<Msg>() == 24);
    assert!(size_of::<MemRef>() == 24);
    assert!(size_of::<NewBuffer>() == 48);
    assert!(size_of::<NewTexture>() == 32);
    assert!(size_of::<NewLibrary>() == 40);
    assert!(size_of::<NewRenderPipeline>() == 64);
    assert!(size_of::<ColorAttachment>() == 48);
    assert!(size_of::<RenderEncoder>() == 16 + 8 * 48);
    assert!(size_of::<TextureRead>() == 56);
    assert!(size_of::<RecDraw>() == 40);
    assert!(size_of::<RecSetViewport>() == 56);
    assert!(size_of::<Caps>() == 192);
    assert!(OFF_CAPS + size_of::<Caps>() <= CONTROL_BLOB_BYTES as usize);
};
