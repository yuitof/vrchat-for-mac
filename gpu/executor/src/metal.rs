//! Safe-ish wrappers over metal_shim.m and window.m.
//!
//! SPDX-License-Identifier: MIT
use std::ffi::{c_char, c_void};

#[repr(transparent)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Obj(*mut c_void);
unsafe impl Send for Obj {}
impl Obj {
    pub fn is_null(self) -> bool {
        self.0.is_null()
    }
}

pub type EventCb = extern "C" fn(*mut c_void, u64);

unsafe extern "C" {
    fn vfmx_release(o: Obj);
    fn vfmx_device() -> Obj;
    fn vfmx_device_allocated() -> u64;
    fn vfmx_device_info(d: Obj, name: *mut c_char, name_len: usize, registry: *mut u64, max_buffer: *mut u64,
                        working_set: *mut u64, unified: *mut u32, ab_tier: *mut u32, families: *mut u64) -> i32;
    fn vfmx_event_notify(e: Obj, value: u64, cb: EventCb, ctx: *mut c_void);
    fn vfmx_on_dealloc(obj: *mut c_void, f: EventCb, ctx: *mut c_void);
    fn vfmx_window_create(device: *mut c_void, view: *mut *mut c_void, layer: *mut *mut c_void) -> i32;
    fn vfmx_window_release(view: *mut c_void, layer: *mut c_void);
    fn vfmx_layer_refresh_rate(layer: *mut c_void) -> f64;
    fn vfmx_layer_window_pixels(layer: *mut c_void) -> u64;
    fn vfmx_layer_guest_desktop(layer: *mut c_void) -> u64;
    fn vfmx_layer_window_state(layer: *mut c_void, guest_pixels: u64, guest_fullscreen: u32) -> u32;
    fn vfmx_layer_pace(layer: *mut c_void);
    fn vfmx_cmdbuf_wait_async(cb: *mut c_void, f: EventCb, ctx: *mut c_void);
    fn vfmx_event_wait_async(e: *mut c_void, value: u64, timeout_ms: u64, f: EventCb, ctx: *mut c_void);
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
pub fn window_create(device: u64) -> Option<(u64, u64)> {
    let (mut v, mut l) = (std::ptr::null_mut(), std::ptr::null_mut());
    let r = unsafe { vfmx_window_create(device as *mut c_void, &mut v, &mut l) };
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
