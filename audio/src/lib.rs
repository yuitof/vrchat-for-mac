//! Core Audio queues for the VM audio service.
//!
//! SPDX-License-Identifier: MIT

mod bridge;
mod devices;

pub use bridge::{Bridge, PORT};

use std::collections::VecDeque;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Condvar, Mutex};
use std::time::Duration;

static OUTPUT_MUTED: AtomicBool = AtomicBool::new(false);

/// Plays silence on the Mac instead of the VM's output. The VM's audio keeps its pace.
pub fn set_output_muted(muted: bool) {
    OUTPUT_MUTED.store(muted, Ordering::Relaxed);
}

// ---- AudioToolbox -------------------------------------------------------------------------

#[repr(C)]
struct AudioStreamBasicDescription {
    sample_rate: f64,
    format_id: u32,
    format_flags: u32,
    bytes_per_packet: u32,
    frames_per_packet: u32,
    bytes_per_frame: u32,
    channels_per_frame: u32,
    bits_per_channel: u32,
    reserved: u32,
}

#[repr(C)]
struct AudioQueueBuffer {
    capacity: u32,
    data: *mut c_void,
    size: u32,
    user_data: *mut c_void,
    packet_desc_capacity: u32,
    packet_descs: *mut c_void,
    packet_desc_count: u32,
}

type AudioQueueRef = *mut c_void;
type AudioQueueBufferRef = *mut AudioQueueBuffer;
type OutputCallback = extern "C" fn(user: *mut c_void, aq: AudioQueueRef, buf: AudioQueueBufferRef);
type InputCallback = extern "C" fn(
    user: *mut c_void,
    aq: AudioQueueRef,
    buf: AudioQueueBufferRef,
    start_time: *const c_void,
    packets: u32,
    descs: *const c_void,
);

#[link(name = "AudioToolbox", kind = "framework")]
unsafe extern "C" {
    fn AudioQueueNewOutput(
        format: *const AudioStreamBasicDescription,
        callback: OutputCallback,
        user: *mut c_void,
        run_loop: *const c_void,
        run_loop_mode: *const c_void,
        flags: u32,
        out: *mut AudioQueueRef,
    ) -> i32;
    fn AudioQueueNewInput(
        format: *const AudioStreamBasicDescription,
        callback: InputCallback,
        user: *mut c_void,
        run_loop: *const c_void,
        run_loop_mode: *const c_void,
        flags: u32,
        out: *mut AudioQueueRef,
    ) -> i32;
    fn AudioQueueAllocateBuffer(aq: AudioQueueRef, size: u32, out: *mut AudioQueueBufferRef)
    -> i32;
    fn AudioQueueEnqueueBuffer(
        aq: AudioQueueRef,
        buf: AudioQueueBufferRef,
        descs: u32,
        desc: *const c_void,
    ) -> i32;
    fn AudioQueueStart(aq: AudioQueueRef, start_time: *const c_void) -> i32;
    fn AudioQueueSetProperty(
        aq: AudioQueueRef,
        property: u32,
        data: *const c_void,
        bytes: u32,
    ) -> i32;
    fn AudioQueueDispose(aq: AudioQueueRef, immediate: u8) -> i32;
}

const LINEAR_PCM: u32 = u32::from_be_bytes(*b"lpcm");
const FLAG_SIGNED_INTEGER: u32 = 1 << 2;
const FLAG_PACKED: u32 = 1 << 3;

const QUEUE_BUFFERS: usize = 3;
const RATE: u32 = 48_000;
const PERIOD_FRAMES: usize = 480;

struct QueueState {
    aq: AudioQueueRef,
    capacity: usize,
    ring: Mutex<VecDeque<u8>>,
    changed: Condvar,
}

// Core Audio can call back until immediate disposal returns. The queue stays at a
// stable address for that whole time. Each client thread owns its queue.
struct Queue(Box<QueueState>);

impl Drop for Queue {
    fn drop(&mut self) {
        if !self.0.aq.is_null() {
            unsafe { AudioQueueDispose(self.0.aq, 1) };
        }
    }
}

extern "C" fn output_callback(user: *mut c_void, aq: AudioQueueRef, buf: AudioQueueBufferRef) {
    // SAFETY: `user` is the QueueState registered with this queue; it outlives the queue.
    let s = unsafe { &*(user as *const QueueState) };
    let b = unsafe { &mut *buf };
    let out = unsafe { std::slice::from_raw_parts_mut(b.data as *mut u8, b.capacity as usize) };
    let mut ring = s.ring.lock().unwrap();
    let n = ring.len().min(out.len());
    for (dst, src) in out.iter_mut().zip(ring.drain(..n)) {
        *dst = src;
    }
    drop(ring);
    if OUTPUT_MUTED.load(Ordering::Relaxed) {
        out.fill(0);
    } else {
        out[n..].fill(0); // underrun: silence
    }
    b.size = b.capacity;
    s.changed.notify_all();
    unsafe { AudioQueueEnqueueBuffer(aq, buf, 0, ptr::null()) };
}

extern "C" fn input_callback(
    user: *mut c_void,
    aq: AudioQueueRef,
    buf: AudioQueueBufferRef,
    _start: *const c_void,
    _packets: u32,
    _descs: *const c_void,
) {
    // SAFETY: as in output_callback.
    let s = unsafe { &*(user as *const QueueState) };
    let b = unsafe { &*buf };
    let data = unsafe { std::slice::from_raw_parts(b.data as *const u8, b.size as usize) };
    let mut ring = s.ring.lock().unwrap();
    let data = &data[data.len().saturating_sub(s.capacity)..];
    let excess = (ring.len() + data.len()).saturating_sub(s.capacity);
    ring.drain(..excess); // keep the newest audio
    ring.extend(data);
    drop(ring);
    s.changed.notify_all();
    unsafe { AudioQueueEnqueueBuffer(aq, buf, 0, ptr::null()) };
}

impl Queue {
    fn open(output: bool, device_uid: &str) -> Result<Self, i32> {
        let channels = if output { 2 } else { 1 };
        let frame = 2 * channels;
        let period = PERIOD_FRAMES * frame as usize;
        let asbd = AudioStreamBasicDescription {
            sample_rate: f64::from(RATE),
            format_id: LINEAR_PCM,
            format_flags: FLAG_SIGNED_INTEGER | FLAG_PACKED,
            bytes_per_packet: frame,
            frames_per_packet: 1,
            bytes_per_frame: frame,
            channels_per_frame: channels,
            bits_per_channel: 16,
            reserved: 0,
        };
        let capacity = if output { 2 * period } else { 3 * period };
        let mut queue = Self(Box::new(QueueState {
            aq: ptr::null_mut(),
            capacity,
            ring: Mutex::new(VecDeque::with_capacity(capacity)),
            changed: Condvar::new(),
        }));
        let user = (&mut *queue.0 as *mut QueueState).cast();
        let mut aq = ptr::null_mut();
        let status = unsafe {
            if output {
                AudioQueueNewOutput(
                    &asbd,
                    output_callback,
                    user,
                    ptr::null(),
                    ptr::null(),
                    0,
                    &mut aq,
                )
            } else {
                AudioQueueNewInput(
                    &asbd,
                    input_callback,
                    user,
                    ptr::null(),
                    ptr::null(),
                    0,
                    &mut aq,
                )
            }
        };
        check(status)?;
        queue.0.aq = aq;
        let uid = devices::CfString::new(device_uid).ok_or(-1)?;
        check(unsafe {
            AudioQueueSetProperty(
                aq,
                u32::from_be_bytes(*b"aqcd"), // kAudioQueueProperty_CurrentDevice
                (&uid.0 as *const *const c_void).cast(),
                size_of::<*const c_void>() as u32,
            )
        })?;
        for _ in 0..QUEUE_BUFFERS {
            let mut buf = ptr::null_mut();
            check(unsafe { AudioQueueAllocateBuffer(aq, period as u32, &mut buf) })?;
            if output {
                let b = unsafe { &mut *buf };
                unsafe { ptr::write_bytes(b.data.cast::<u8>(), 0, b.capacity as usize) };
                b.size = b.capacity;
            }
            check(unsafe { AudioQueueEnqueueBuffer(aq, buf, 0, ptr::null()) })?;
        }
        // Each connection runs on its own bounded worker. A macOS microphone
        // permission prompt can block this worker without blocking other devices.
        check(unsafe { AudioQueueStart(aq, ptr::null()) })?;
        Ok(queue)
    }

    fn play(&self, data: &[u8]) -> bool {
        let s = &self.0;
        let ring = s.ring.lock().unwrap();
        let (mut ring, _) = s
            .changed
            .wait_timeout_while(ring, Duration::from_millis(60), |r| {
                r.len() + data.len() > s.capacity
            })
            .unwrap();
        if ring.len() + data.len() > s.capacity {
            return false;
        }
        ring.extend(data);
        true
    }

    fn capture(&self, data: &mut [u8]) {
        let s = &self.0;
        let ring = s.ring.lock().unwrap();
        let (mut ring, _) = s
            .changed
            .wait_timeout_while(ring, Duration::from_millis(12), |r| r.len() < data.len())
            .unwrap();
        let n = ring.len().min(data.len()) & !1;
        for (dst, src) in data.iter_mut().zip(ring.drain(..n)) {
            *dst = src;
        }
        data[n..].fill(0);
    }
}

fn check(status: i32) -> Result<(), i32> {
    if status == 0 { Ok(()) } else { Err(status) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "plays an audible tone on the Mac's default output"]
    fn playback_queue_keeps_pace() {
        let devices = devices::inventory().expect("read Core Audio devices");
        let device = devices
            .iter()
            .find(|device| device.id == 0 && device.direction == devices::Direction::Output)
            .expect("default output");
        let queue = Queue::open(true, &device.uid).expect("open Core Audio device");
        let start = std::time::Instant::now();
        for period in 0..100 {
            let mut samples = [0u8; PERIOD_FRAMES * 4];
            for (frame, stereo) in samples.chunks_exact_mut(4).enumerate() {
                let phase = (period * PERIOD_FRAMES + frame) as f64 * 440.0 * std::f64::consts::TAU
                    / f64::from(RATE);
                let sample = (phase.sin() * 1024.0) as i16;
                stereo[..2].copy_from_slice(&sample.to_le_bytes());
                stereo[2..].copy_from_slice(&sample.to_le_bytes());
            }
            assert!(queue.play(&samples));
        }
        let elapsed = start.elapsed();
        assert!(
            (Duration::from_millis(850)..=Duration::from_millis(1250)).contains(&elapsed),
            "{elapsed:?}"
        );
    }
}
