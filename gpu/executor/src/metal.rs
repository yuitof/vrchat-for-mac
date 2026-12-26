//! Safe-ish wrappers over metal_shim.m. Objects are +1 retained opaque
//! pointers owned by the executor's handle tables.
//!
//! SPDX-License-Identifier: MIT
use std::ffi::{c_char, c_void};
use std::sync::atomic::{AtomicU64, Ordering};

#[repr(transparent)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Obj(*mut c_void);
unsafe impl Send for Obj {}
impl Obj {
    pub const NULL: Obj = Obj(std::ptr::null_mut());
    pub fn is_null(self) -> bool {
        self.0.is_null()
    }
    /// The object's address, as `on_dealloc` takes it.
    pub fn addr(self) -> u64 {
        self.0 as u64
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Color {
    pub texture: Obj,
    pub load: u32,
    pub store: u32,
    pub clear: [f64; 4],
}
impl Default for Color {
    fn default() -> Self {
        Color { texture: Obj::NULL, load: 0, store: 0, clear: [0.0; 4] }
    }
}

pub type EventCb = extern "C" fn(*mut c_void, u64);

unsafe extern "C" {
    fn vfmx_release(o: Obj);
    fn vfmx_device() -> Obj;
    fn vfmx_device_allocated() -> u64;
    fn vfmx_device_info(d: Obj, name: *mut c_char, name_len: usize, registry: *mut u64, max_buffer: *mut u64,
                        working_set: *mut u64, unified: *mut u32, ab_tier: *mut u32, families: *mut u64) -> i32;
    fn vfmx_queue(d: Obj, max: u64) -> Obj;
    fn vfmx_buffer_nocopy(d: Obj, ptr: *mut c_void, len: u64, gpu: *mut u64) -> Obj;
    fn vfmx_buffer_private(d: Obj, len: u64, gpu: *mut u64) -> Obj;
    fn vfmx_texture(d: Obj, fmt: u32, w: u32, h: u32, usage: u32, storage: u32, rid: *mut u64) -> Obj;
    fn vfmx_library(d: Obj, kind: u32, bytes: *const c_void, len: u64, err: *mut c_char, err_len: usize) -> Obj;
    fn vfmx_function(lib: Obj, name: *const c_char, len: u32) -> Obj;
    fn vfmx_render_pipeline(d: Obj, v: Obj, f: Obj, colors: *const u32, depth: u32, samples: u32, err: *mut c_char, err_len: usize) -> Obj;
    fn vfmx_shared_event(d: Obj) -> Obj;
    fn vfmx_event_notify(e: Obj, value: u64, cb: EventCb, ctx: *mut c_void);
    fn vfmx_event_wait(e: Obj, value: u64, timeout_ms: u64) -> i32;
    fn vfmx_on_dealloc(obj: *mut c_void, f: EventCb, ctx: *mut c_void);
    fn vfmx_window_create(device: *mut c_void, tag: u64, view: *mut *mut c_void, layer: *mut *mut c_void) -> i32;
    fn vfmx_window_release(view: *mut c_void, layer: *mut c_void);
    fn vfmx_layer_refresh_rate(layer: *mut c_void) -> f64;
    fn vfmx_layer_window_pixels(layer: *mut c_void) -> u64;
    fn vfmx_layer_guest_desktop(layer: *mut c_void) -> u64;
    fn vfmx_layer_window_state(layer: *mut c_void, guest_pixels: u64, guest_fullscreen: u32) -> u32;
    fn vfmx_layer_pace(layer: *mut c_void);
    fn vfmx_blur_corner(command_buffer: *mut c_void, drawable: *mut c_void);
    fn vfmx_cmdbuf_wait_async(cb: *mut c_void, f: EventCb, ctx: *mut c_void);
    fn vfmx_event_wait_async(e: *mut c_void, value: u64, timeout_ms: u64, f: EventCb, ctx: *mut c_void);
    fn vfmx_command_buffer(q: Obj) -> Obj;
    fn vfmx_render_encoder(cb: Obj, colors: *const Color, n: i32) -> Obj;
    fn vfmx_enc_pipeline(e: Obj, p: Obj);
    fn vfmx_enc_vertex_buffer(e: Obj, b: Obj, off: u64, idx: u32);
    fn vfmx_enc_vertex_bytes(e: Obj, bytes: *const c_void, len: u32, idx: u32);
    fn vfmx_enc_viewport(e: Obj, v: *const f64);
    fn vfmx_enc_draw(e: Obj, prim: u32, start: u64, count: u64, inst: u32, base: u32);
    fn vfmx_enc_end(e: Obj);
    fn vfmx_encode_signal(cb: Obj, e: Obj, value: u64);
    fn vfmx_commit(cb: Obj);
    fn vfmx_texture_read(t: Obj, x: u32, y: u32, w: u32, h: u32, dst: *mut c_void, bpr: u32);
}

pub fn release(o: Obj) {
    if !o.is_null() {
        unsafe { vfmx_release(o) }
    }
}
/// GPU memory allocated by this process (bytes).
pub fn device_allocated() -> u64 {
    unsafe { vfmx_device_allocated() }
}
pub fn device() -> Option<Obj> {
    let d = unsafe { vfmx_device() };
    (!d.is_null()).then_some(d)
}

pub struct DeviceInfo {
    pub name: String,
    pub registry_id: u64,
    pub max_buffer: u64,
    pub working_set: u64,
    pub unified: u32,
    pub ab_tier: u32,
    pub families: u64,
}

pub fn device_info(d: Obj) -> DeviceInfo {
    let mut name = [0 as c_char; 64];
    let mut i = DeviceInfo { name: String::new(), registry_id: 0, max_buffer: 0, working_set: 0, unified: 0, ab_tier: 0, families: 0 };
    unsafe {
        vfmx_device_info(d, name.as_mut_ptr(), name.len(), &mut i.registry_id, &mut i.max_buffer, &mut i.working_set,
                         &mut i.unified, &mut i.ab_tier, &mut i.families);
        i.name = std::ffi::CStr::from_ptr(name.as_ptr()).to_string_lossy().into_owned();
    }
    i
}
pub fn queue(d: Obj, max: u64) -> Obj { unsafe { vfmx_queue(d, max) } }
pub fn buffer_nocopy(d: Obj, ptr: *mut u8, len: u64) -> (Obj, u64) {
    let mut g = 0;
    (unsafe { vfmx_buffer_nocopy(d, ptr as *mut c_void, len, &mut g) }, g)
}
pub fn buffer_private(d: Obj, len: u64) -> (Obj, u64) {
    let mut g = 0;
    (unsafe { vfmx_buffer_private(d, len, &mut g) }, g)
}
pub fn texture(d: Obj, fmt: u32, w: u32, h: u32, usage: u32, storage: u32) -> (Obj, u64) {
    let mut r = 0;
    (unsafe { vfmx_texture(d, fmt, w, h, usage, storage, &mut r) }, r)
}
fn error_text(buf: &[c_char]) -> String {
    unsafe { std::ffi::CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().into_owned()
}
pub fn library(d: Obj, kind: u32, code: &[u8]) -> Result<Obj, String> {
    let mut err = [0 as c_char; 1024];
    let o = unsafe { vfmx_library(d, kind, code.as_ptr() as *const c_void, code.len() as u64, err.as_mut_ptr(), err.len()) };
    if o.is_null() { Err(error_text(&err)) } else { Ok(o) }
}
pub fn function(lib: Obj, name: &[u8]) -> Obj {
    unsafe { vfmx_function(lib, name.as_ptr() as *const c_char, name.len() as u32) }
}
pub fn render_pipeline(d: Obj, v: Obj, f: Obj, colors: &[u32; 8], depth: u32, samples: u32) -> Result<Obj, String> {
    let mut err = [0 as c_char; 1024];
    let o = unsafe { vfmx_render_pipeline(d, v, f, colors.as_ptr(), depth, samples, err.as_mut_ptr(), err.len()) };
    if o.is_null() { Err(error_text(&err)) } else { Ok(o) }
}
pub fn shared_event(d: Obj) -> Obj { unsafe { vfmx_shared_event(d) } }

extern "C" fn mirror_update(ctx: *mut c_void, value: u64) {
    // SAFETY: ctx is an AtomicU64 in the control blob, which the transport keeps
    // mapped for the life of the executor.
    let slot = unsafe { &*(ctx as *const AtomicU64) };
    slot.fetch_max(value, Ordering::AcqRel);
}
/// Mirror the event's value into the shared event table once it reaches `value`.
pub fn event_notify(e: Obj, value: u64, mirror: *mut AtomicU64) {
    unsafe { vfmx_event_notify(e, value, mirror_update, mirror as *mut c_void) }
}
/// Call `cb(ctx, value)` once, from a Metal queue, when the event reaches `value`.
/// `e` is a host MTLSharedEvent (protocol v1 object table).
pub fn event_notify_raw(e: u64, value: u64, cb: extern "C" fn(*mut c_void, u64), ctx: *mut c_void) {
    unsafe { vfmx_event_notify(Obj(e as *mut c_void), value, cb, ctx) }
}
/// `f(ctx, 0)` when the object is deallocated (any thread).
pub fn on_dealloc(obj: u64, f: EventCb, ctx: *mut c_void) {
    unsafe { vfmx_on_dealloc(obj as *mut c_void, f, ctx) }
}

/// A host window with a CAMetalLayer for a guest swapchain: (view, layer), each +1.
pub fn window_create(device: u64, tag: u64) -> Option<(u64, u64)> {
    let (mut v, mut l) = (std::ptr::null_mut(), std::ptr::null_mut());
    let r = unsafe { vfmx_window_create(device as *mut c_void, tag, &mut v, &mut l) };
    (r == 0 && !v.is_null() && !l.is_null()).then_some((v as u64, l as u64))
}
/// Refresh rate in Hz for a host window's Metal layer, or zero for layers without a window.
pub fn layer_refresh_rate(layer: u64) -> f64 {
    unsafe { vfmx_layer_refresh_rate(layer as *mut c_void) }
}
/// Width and height in backing pixels, packed in the low and high 32 bits.
pub fn layer_window_pixels(layer: u64) -> u64 {
    unsafe { vfmx_layer_window_pixels(layer as *mut c_void) }
}
pub fn layer_window_state(layer: u64, guest_pixels: u64, guest_fullscreen: u32) -> u32 {
    unsafe { vfmx_layer_window_state(layer as *mut c_void, guest_pixels, guest_fullscreen) }
}
pub fn layer_guest_desktop(layer: u64) -> u64 {
    unsafe { vfmx_layer_guest_desktop(layer as *mut c_void) }
}
/// Before a drawable for a layer: pace it while its window is hidden (window.m).
pub fn layer_pace(layer: u64) {
    unsafe { vfmx_layer_pace(layer as *mut c_void) }
}
/// Before a present: blur the frame's corner while the sidebar wants it (window.m).
pub fn blur_corner(command_buffer: u64, drawable: u64) {
    unsafe { vfmx_blur_corner(command_buffer as *mut c_void, drawable as *mut c_void) }
}
/// Close the window and drop the references window_create returned.
pub fn window_release(view: u64, layer: u64) {
    unsafe { vfmx_window_release(view as *mut c_void, layer as *mut c_void) }
}

/// `f(ctx, 0)` on a helper queue once the command buffer has completed.
pub fn cmdbuf_wait_async(cmdbuf: u64, f: EventCb, ctx: *mut c_void) {
    unsafe { vfmx_cmdbuf_wait_async(cmdbuf as *mut c_void, f, ctx) }
}
/// `f(ctx, reached)` on a helper queue after waiting for the event value.
pub fn event_wait_async(e: u64, value: u64, timeout_ms: u64, f: EventCb, ctx: *mut c_void) {
    unsafe { vfmx_event_wait_async(e as *mut c_void, value, timeout_ms, f, ctx) }
}
pub fn event_wait(e: Obj, value: u64, timeout_ms: u64) -> bool { unsafe { vfmx_event_wait(e, value, timeout_ms) == 0 } }
pub fn command_buffer(q: Obj) -> Obj { unsafe { vfmx_command_buffer(q) } }
pub fn render_encoder(cb: Obj, colors: &[Color; 8]) -> Obj { unsafe { vfmx_render_encoder(cb, colors.as_ptr(), 8) } }
pub fn enc_pipeline(e: Obj, pso: Obj) { unsafe { vfmx_enc_pipeline(e, pso) } }
pub fn enc_vertex_buffer(e: Obj, b: Obj, off: u64, idx: u32) { unsafe { vfmx_enc_vertex_buffer(e, b, off, idx) } }
pub fn enc_vertex_bytes(e: Obj, bytes: &[u8], idx: u32) {
    unsafe { vfmx_enc_vertex_bytes(e, bytes.as_ptr() as *const c_void, bytes.len() as u32, idx) }
}
pub fn enc_viewport(e: Obj, v: &[f64; 6]) { unsafe { vfmx_enc_viewport(e, v.as_ptr()) } }
pub fn enc_draw(e: Obj, prim: u32, start: u64, count: u64, inst: u32, base: u32) {
    unsafe { vfmx_enc_draw(e, prim, start, count, inst, base) }
}
pub fn enc_end(e: Obj) { unsafe { vfmx_enc_end(e) } }
pub fn encode_signal(cb: Obj, e: Obj, value: u64) { unsafe { vfmx_encode_signal(cb, e, value) } }
pub fn commit(cb: Obj) { unsafe { vfmx_commit(cb) } }
pub fn texture_read(t: Obj, x: u32, y: u32, w: u32, h: u32, dst: *mut u8, bpr: u32) {
    unsafe { vfmx_texture_read(t, x, y, w, h, dst as *mut c_void, bpr) }
}
