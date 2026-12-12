//! CoreAudio backend for libkrun's virtio-snd device (patches/libkrun/0002): the
//! `krun_snd_backend_v1` ABI, loaded by libkrun from KRUN_SND_BACKEND.
//!
//! Each stream is an AudioQueue on the default output or input device:
//! - playback: the device writes the guest's PCM into a ring of at most two periods;
//!   the queue's callback (an AudioToolbox thread) drains it into three buffers and
//!   plays silence on underrun. `write` blocks only while the ring is full, which
//!   paces the guest's sound card at the host's playback rate;
//! - capture: the queue's callback appends recorded PCM to a ring (oldest dropped on
//!   overflow) that `read` drains.
//!
//! Recording needs the user's microphone permission for the process that runs the VM
//! (macOS asks on first use); without it the queue records silence.
//!
//! SPDX-License-Identifier: MIT

use std::collections::VecDeque;
use std::ffi::c_void;
use std::ptr;
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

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
    fn AudioQueueAllocateBuffer(aq: AudioQueueRef, size: u32, out: *mut AudioQueueBufferRef) -> i32;
    fn AudioQueueEnqueueBuffer(aq: AudioQueueRef, buf: AudioQueueBufferRef, descs: u32, desc: *const c_void) -> i32;
    fn AudioQueueStart(aq: AudioQueueRef, start_time: *const c_void) -> i32;
    fn AudioQueuePause(aq: AudioQueueRef) -> i32;
    fn AudioQueueDispose(aq: AudioQueueRef, immediate: u8) -> i32;
}

const LINEAR_PCM: u32 = u32::from_be_bytes(*b"lpcm");
const FLAG_FLOAT: u32 = 1 << 0;
const FLAG_SIGNED_INTEGER: u32 = 1 << 2;
const FLAG_PACKED: u32 = 1 << 3;

// virtio-snd format codes (virtio 1.2, 5.14.6.6.3)
const FMT_S16: u8 = 5;
const FMT_S32: u8 = 17;
const FMT_FLOAT: u8 = 19;
const D_OUTPUT: u8 = 0;

const QUEUE_BUFFERS: usize = 3;

// ---- streams --------------------------------------------------------------------------

struct Stream {
    aq: AudioQueueRef,
    output: bool,
    period: usize,
    capacity: usize,
    byte_rate: u64,
    ring: Mutex<VecDeque<u8>>,
    changed: Condvar,
    /// When the input queue last delivered audio (capture falls back to silence).
    last_input: Mutex<Instant>,
    /// An input queue's start may wait minutes for the user's microphone permission;
    /// a stream closed meanwhile is disposed by the starting thread when it returns.
    lifecycle: Mutex<Lifecycle>,
}

#[derive(Default)]
struct Lifecycle {
    starting: bool,
    stop_requested: bool,
    close_requested: bool,
}

/// Dispose the queue and free the stream. No callback runs after an immediate dispose.
unsafe fn dispose(stream: *mut Stream) {
    let s = unsafe { Box::from_raw(stream) };
    unsafe { AudioQueueDispose(s.aq, 1) };
}

/// Capture without audio from the queue for this long (no microphone permission, no
/// input device) delivers silence instead, so that the guest's recording never stalls.
const INPUT_SILENCE_AFTER: Duration = Duration::from_millis(250);

extern "C" fn output_callback(user: *mut c_void, aq: AudioQueueRef, buf: AudioQueueBufferRef) {
    // SAFETY: `user` is the Stream registered with this queue; it outlives the queue.
    let s = unsafe { &*(user as *const Stream) };
    let b = unsafe { &mut *buf };
    let out = unsafe { std::slice::from_raw_parts_mut(b.data as *mut u8, b.capacity as usize) };
    let mut ring = s.ring.lock().unwrap();
    let n = ring.len().min(out.len());
    for (dst, src) in out.iter_mut().zip(ring.drain(..n)) {
        *dst = src;
    }
    drop(ring);
    out[n..].fill(0); // underrun: silence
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
    let s = unsafe { &*(user as *const Stream) };
    let b = unsafe { &*buf };
    let data = unsafe { std::slice::from_raw_parts(b.data as *const u8, b.size as usize) };
    *s.last_input.lock().unwrap() = Instant::now();
    let mut ring = s.ring.lock().unwrap();
    ring.extend(data);
    let excess = ring.len().saturating_sub(s.capacity);
    ring.drain(..excess); // overflow: the guest reads too slowly; keep the newest audio
    drop(ring);
    s.changed.notify_all();
    unsafe { AudioQueueEnqueueBuffer(aq, buf, 0, ptr::null()) };
}

unsafe extern "C" fn open(
    direction: u8,
    rate: u32,
    channels: u32,
    format: u8,
    period_bytes: u32,
    buffer_bytes: u32,
) -> *mut c_void {
    let (bits, flags) = match format {
        FMT_S16 => (16, FLAG_SIGNED_INTEGER | FLAG_PACKED),
        FMT_S32 => (32, FLAG_SIGNED_INTEGER | FLAG_PACKED),
        FMT_FLOAT => (32, FLAG_FLOAT | FLAG_PACKED),
        _ => return ptr::null_mut(),
    };
    if !(1..=2).contains(&channels) || period_bytes == 0 {
        return ptr::null_mut();
    }
    let frame = bits / 8 * channels;
    let asbd = AudioStreamBasicDescription {
        sample_rate: rate as f64,
        format_id: LINEAR_PCM,
        format_flags: flags,
        bytes_per_packet: frame,
        frames_per_packet: 1,
        bytes_per_frame: frame,
        channels_per_frame: channels,
        bits_per_channel: bits,
        reserved: 0,
    };
    let output = direction == D_OUTPUT;
    let period = period_bytes as usize;
    // Playback latency stays at two periods however large the guest's buffer is.
    let capacity = if output { (2 * period).min(buffer_bytes as usize).max(period) } else { buffer_bytes as usize };
    let stream = Box::into_raw(Box::new(Stream {
        aq: ptr::null_mut(),
        output,
        period,
        capacity,
        byte_rate: rate as u64 * frame as u64,
        ring: Mutex::new(VecDeque::with_capacity(capacity)),
        changed: Condvar::new(),
        last_input: Mutex::new(Instant::now()),
        lifecycle: Mutex::new(Lifecycle::default()),
    }));
    let mut aq: AudioQueueRef = ptr::null_mut();
    let status = unsafe {
        if output {
            AudioQueueNewOutput(&asbd, output_callback, stream as *mut c_void, ptr::null(), ptr::null(), 0, &mut aq)
        } else {
            AudioQueueNewInput(&asbd, input_callback, stream as *mut c_void, ptr::null(), ptr::null(), 0, &mut aq)
        }
    };
    if status != 0 {
        eprintln!("vfm-audio: cannot open {} queue (OSStatus {status})", if output { "output" } else { "input" });
        drop(unsafe { Box::from_raw(stream) });
        return ptr::null_mut();
    }
    unsafe { (*stream).aq = aq };
    for _ in 0..QUEUE_BUFFERS {
        let mut buf: AudioQueueBufferRef = ptr::null_mut();
        if unsafe { AudioQueueAllocateBuffer(aq, period_bytes, &mut buf) } != 0 {
            continue;
        }
        if output {
            // primed with silence: the first callbacks then find the guest's audio
            let b = unsafe { &mut *buf };
            unsafe { ptr::write_bytes(b.data as *mut u8, 0, b.capacity as usize) };
            b.size = b.capacity;
        }
        unsafe { AudioQueueEnqueueBuffer(aq, buf, 0, ptr::null()) };
    }
    stream as *mut c_void
}

unsafe extern "C" fn start(stream: *mut c_void) -> i32 {
    let s = unsafe { &*(stream as *const Stream) };
    if s.output {
        return unsafe { AudioQueueStart(s.aq, ptr::null()) };
    }
    // Starting an input queue waits while macOS asks for microphone permission (the
    // first time): do it off the caller's thread, which serves all of the guest's
    // sound control requests. Until audio arrives, capture delivers silence.
    *s.last_input.lock().unwrap() = Instant::now();
    {
        let mut l = s.lifecycle.lock().unwrap();
        l.starting = true;
        l.stop_requested = false;
    }
    let addr = stream as usize;
    std::thread::spawn(move || {
        // SAFETY: while `starting` is set, `close` leaves the stream to this thread.
        let s = unsafe { &*(addr as *const Stream) };
        let status = unsafe { AudioQueueStart(s.aq, ptr::null()) };
        if status != 0 {
            eprintln!("vfm-audio: cannot start the input queue (OSStatus {status}); capture is silent");
        }
        let mut l = s.lifecycle.lock().unwrap();
        l.starting = false;
        if l.close_requested {
            drop(l);
            unsafe { dispose(addr as *mut Stream) };
        } else if l.stop_requested {
            unsafe { AudioQueuePause(s.aq) };
        }
    });
    0
}

unsafe extern "C" fn stop(stream: *mut c_void) -> i32 {
    let s = unsafe { &*(stream as *const Stream) };
    let mut l = s.lifecycle.lock().unwrap();
    // pausing waits for a pending start: let the starting thread pause instead
    let r = if l.starting {
        l.stop_requested = true;
        0
    } else {
        unsafe { AudioQueuePause(s.aq) }
    };
    drop(l);
    s.ring.lock().unwrap().clear();
    s.changed.notify_all();
    r
}

unsafe extern "C" fn close(stream: *mut c_void) {
    let s = unsafe { &*(stream as *const Stream) };
    let mut l = s.lifecycle.lock().unwrap();
    if l.starting {
        l.close_requested = true; // the starting thread disposes it
        return;
    }
    drop(l);
    unsafe { dispose(stream as *mut Stream) };
}

unsafe extern "C" fn write(stream: *mut c_void, data: *const u8, len: u64, timeout_ms: u32) -> u64 {
    let s = unsafe { &*(stream as *const Stream) };
    debug_assert!(s.output);
    let data = unsafe { std::slice::from_raw_parts(data, len as usize) };
    let deadline = Instant::now() + Duration::from_millis(timeout_ms as u64);
    let mut ring = s.ring.lock().unwrap();
    let mut done = 0;
    while done < data.len() {
        let room = s.capacity.saturating_sub(ring.len());
        if room > 0 {
            let n = room.min(data.len() - done);
            ring.extend(&data[done..done + n]);
            done += n;
            continue;
        }
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        ring = s.changed.wait_timeout(ring, deadline - now).unwrap().0;
    }
    done as u64
}

unsafe extern "C" fn read(stream: *mut c_void, data: *mut u8, len: u64, timeout_ms: u32) -> u64 {
    let s = unsafe { &*(stream as *const Stream) };
    debug_assert!(!s.output);
    let out = unsafe { std::slice::from_raw_parts_mut(data, len as usize) };
    let deadline = Instant::now() + Duration::from_millis(timeout_ms as u64);
    let mut ring = s.ring.lock().unwrap();
    // wait for a full request or a period, whichever is smaller, then take what is there
    let want = out.len().min(s.period);
    while ring.len() < want {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        ring = s.changed.wait_timeout(ring, deadline - now).unwrap().0;
    }
    let n = ring.len().min(out.len());
    if n == 0 && s.last_input.lock().unwrap().elapsed() >= INPUT_SILENCE_AFTER {
        // no audio from the queue: silence for the time this call waited
        let frames_bytes = (s.byte_rate * timeout_ms as u64 / 1000) as usize;
        let silence = frames_bytes.min(out.len());
        out[..silence].fill(0);
        return silence as u64;
    }
    for (dst, src) in out.iter_mut().zip(ring.drain(..n)) {
        *dst = src;
    }
    n as u64
}

// ---- export ------------------------------------------------------------------------------

/// The table libkrun loads (libkrun's devices/src/virtio/snd/backend.rs: BackendV1).
#[repr(C)]
pub struct BackendV1 {
    abi_version: u32,
    reserved: u32,
    open: unsafe extern "C" fn(u8, u32, u32, u8, u32, u32) -> *mut c_void,
    start: unsafe extern "C" fn(*mut c_void) -> i32,
    stop: unsafe extern "C" fn(*mut c_void) -> i32,
    close: unsafe extern "C" fn(*mut c_void),
    write: unsafe extern "C" fn(*mut c_void, *const u8, u64, u32) -> u64,
    read: unsafe extern "C" fn(*mut c_void, *mut u8, u64, u32) -> u64,
}

static TABLE: BackendV1 = BackendV1 { abi_version: 1, reserved: 0, open, start, stop, close, write, read };

#[unsafe(no_mangle)]
pub extern "C" fn krun_snd_backend_v1() -> *const BackendV1 {
    &TABLE
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Plays one second of a 440 Hz tone on the default output (audible when run by hand:
    /// `cargo test -p vfm-audio -- --ignored --nocapture`), paced by `write`.
    #[test]
    #[ignore]
    fn tone_plays_in_real_time() {
        let (rate, period) = (48000u32, 960u32 * 4); // 20 ms of stereo S16
        let s = unsafe { open(D_OUTPUT, rate, 2, FMT_S16, period, period * 4) };
        assert!(!s.is_null());
        assert_eq!(unsafe { start(s) }, 0);
        let t0 = Instant::now();
        let mut phase = 0f32;
        for _ in 0..50 {
            let mut pcm = Vec::with_capacity(period as usize);
            for _ in 0..period / 4 {
                let v = ((phase.sin() * 0.05) * i16::MAX as f32) as i16;
                phase += 2.0 * std::f32::consts::PI * 440.0 / rate as f32;
                pcm.extend_from_slice(&v.to_le_bytes());
                pcm.extend_from_slice(&v.to_le_bytes());
            }
            let mut done = 0;
            while done < pcm.len() {
                done += unsafe { write(s, pcm[done..].as_ptr(), (pcm.len() - done) as u64, 100) } as usize;
            }
        }
        let took = t0.elapsed();
        unsafe { stop(s) };
        unsafe { close(s) };
        // 50 periods of 20 ms, minus what the ring and queue buffers absorbed up front
        assert!(took >= Duration::from_millis(850) && took <= Duration::from_millis(1200), "{took:?}");
    }

    /// Records one second from the default input (`cargo test -p vfm-audio -- --ignored`);
    /// needs the microphone permission of the process running the test.
    #[test]
    #[ignore]
    fn capture_delivers_audio() {
        let period = 960u32 * 4;
        let s = unsafe { open(1, 48000, 2, FMT_S16, period, period * 8) };
        assert!(!s.is_null());
        assert_eq!(unsafe { start(s) }, 0);
        let mut pcm = vec![0u8; 48000 * 4];
        let t0 = Instant::now();
        let mut got = 0;
        while got < pcm.len() && t0.elapsed() < Duration::from_secs(3) {
            got += unsafe { read(s, pcm[got..].as_mut_ptr(), (pcm.len() - got) as u64, 100) } as usize;
        }
        unsafe { stop(s) };
        unsafe { close(s) };
        let peak = pcm.chunks_exact(2).map(|c| i16::from_le_bytes([c[0], c[1]]).unsigned_abs()).max().unwrap_or(0);
        eprintln!("captured {got} bytes in {:?}, peak {peak}", t0.elapsed());
        assert_eq!(got, pcm.len(), "capture stalled (it should fall back to silence)");
    }
}
