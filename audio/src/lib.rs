//! Core Audio queues for the VM audio service.
//!
//! SPDX-License-Identifier: MIT

mod bridge;
mod devices;
mod echo;
mod levels;
mod loudness;
mod reserve;
mod settings;
mod spectrum;
mod units;
mod voice;
mod volume;

pub use bridge::{Bridge, PORT};

use std::collections::VecDeque;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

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

/// Playback target, in periods, that the ring keeps ahead of Core Audio. The guest's graph
/// clock follows the pace of the host's acknowledgments, so the target is the output
/// latency the ring adds. It grows by a period each time playback runs dry. It shrinks by
/// one when, for a whole window, one period less would not have run dry either. The window
/// is longer after running dry, so the target does not see-saw around a recurring delay.
/// It starts high enough for the game's start-up and shrinks while the guest keeps up.
const PLAYBACK_PERIODS: Adapt = Adapt {
    min: 1,
    start: 4,
    max: 10,
    window: Duration::from_secs(60),
    after_dry: Duration::from_secs(180),
};
/// How long the guest's request for a period may wait for the microphone. The guest holds
/// between one and four periods, and Core Audio can deliver one more than 10 ms late.
const CAPTURE_WAIT: Duration = Duration::from_millis(60);

#[derive(Clone, Copy)]
struct Adapt {
    min: usize,
    start: usize,
    max: usize,
    window: Duration,
    after_dry: Duration,
}

struct QueueState {
    aq: AudioQueueRef,
    period: usize,
    /// For playback.
    ring: Mutex<Ring>,
    /// For capture.
    reserve: Mutex<reserve::Reserve>,
    changed: Condvar,
    /// Playback buffers that Core Audio had to pad with silence.
    underruns: AtomicU32,
    /// This queue's playback is the echo canceller's reference, or its capture is cancelled.
    echo: Option<echo::Claim>,
    /// Voice isolation, noise gate and gain, for capture.
    voice: Option<voice::Voice>,
    /// The game's volume, for playback.
    volume: Option<volume::Volume>,
}

struct Ring {
    samples: VecDeque<u8>,
    /// Playback holds silence until the ring reaches its target again, so that one late
    /// period costs one clean gap instead of a run of fragments.
    priming: bool,
    /// Bytes the ring holds before playback starts, and at most.
    target: usize,
    /// Start of the current observation window, and its length.
    since: Instant,
    window: Duration,
    /// The least the ring held when Core Audio asked for a buffer during the window.
    low: usize,
}

impl Ring {
    fn new(target: usize, priming: bool) -> Self {
        Self {
            samples: VecDeque::new(),
            priming,
            target,
            since: Instant::now(),
            window: Duration::ZERO,
            low: usize::MAX,
        }
    }

    /// Fills one playback buffer. Returns true if it had to pad with silence.
    fn play_into(&mut self, out: &mut [u8]) -> bool {
        if self.priming && self.samples.len() < self.target {
            out.fill(0);
            return false;
        }
        self.priming = false;
        self.low = self.low.min(self.samples.len());
        let n = self.samples.len().min(out.len());
        for (dst, src) in out.iter_mut().zip(self.samples.drain(..n)) {
            *dst = src;
        }
        out[n..].fill(0);
        self.priming = n < out.len();
        self.priming
    }

    /// Grows the playback target after it ran dry. At the end of each window, shrinks it
    /// if the ring always held a period more than the buffer Core Audio took.
    fn adapt(&mut self, ran_dry: bool, now: Instant, period: usize, limits: Adapt) {
        let periods = self.target / period;
        if ran_dry {
            self.target = (periods + 1).min(limits.max) * period;
            (self.since, self.window, self.low) = (now, limits.after_dry, usize::MAX);
        } else if now.duration_since(self.since) >= self.window.max(limits.window) {
            if periods > limits.min && self.low != usize::MAX && self.low >= 2 * period {
                self.target = (periods - 1) * period;
            }
            (self.since, self.window, self.low) = (now, limits.window, usize::MAX);
        }
    }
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
    let ran_dry = ring.play_into(out);
    ring.adapt(ran_dry, Instant::now(), s.period, PLAYBACK_PERIODS);
    drop(ring);
    if ran_dry {
        s.underruns.fetch_add(1, Ordering::Relaxed);
    }
    if let Some(volume) = &s.volume {
        volume.process(out);
    }
    if OUTPUT_MUTED.load(Ordering::Relaxed) {
        out.fill(0);
    }
    if let Some(claim) = &s.echo {
        echo::render(claim, out);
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
    // The buffer is ours until it is enqueued again.
    let data = unsafe { std::slice::from_raw_parts_mut(b.data as *mut u8, b.size as usize) };
    if let Some(claim) = &s.echo {
        echo::capture(claim, data);
    }
    if let Some(voice) = &s.voice {
        voice.process(data);
    }
    s.reserve.lock().unwrap().push(data);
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
        let mut queue = Self(Box::new(QueueState {
            aq: ptr::null_mut(),
            period,
            ring: Mutex::new(Ring::new(period * PLAYBACK_PERIODS.start, output)),
            reserve: Mutex::default(),
            changed: Condvar::new(),
            underruns: AtomicU32::new(0),
            echo: None,
            voice: (!output).then(voice::Voice::default),
            volume: output.then(volume::Volume::default),
        }));
        queue.prepare();
        let user = (&mut *queue.0 as *mut QueueState).cast();
        queue.0.echo = echo::Claim::new(output, user as usize);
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
                r.samples.len() + data.len() > r.target
            })
            .unwrap();
        if ring.samples.len() + data.len() > ring.target {
            return false;
        }
        ring.samples.extend(data);
        true
    }

    /// Loads what the current audio settings need. Call it from the thread that owns the
    /// queue, also while the queue runs.
    fn prepare(&self) {
        if let Some(voice) = &self.0.voice {
            voice.prepare();
        }
        if let Some(volume) = &self.0.volume {
            volume.prepare();
        }
    }

    /// Whether the echo canceller uses this queue.
    fn cancels_echo(&self) -> bool {
        self.0.echo.is_some()
    }

    /// Playback buffers padded with silence since the queue opened.
    fn underruns(&self) -> u32 {
        self.0.underruns.load(Ordering::Relaxed)
    }

    /// The current playback target in milliseconds.
    fn target_ms(&self) -> usize {
        let s = &self.0;
        s.ring.lock().unwrap().target / s.period * 10
    }

    fn capture(&self, period: &mut [u8; PERIOD_FRAMES * 2]) {
        let s = &self.0;
        let reserve = s.reserve.lock().unwrap();
        let (mut reserve, _) = s
            .changed
            .wait_timeout_while(reserve, CAPTURE_WAIT, |r| !r.ready())
            .unwrap();
        reserve.take(period);
    }

    /// Captured samples that the guest never got, and silence it got in place of sound, since
    /// the queue opened.
    fn gaps(&self) -> (u32, u32) {
        let reserve = self.0.reserve.lock().unwrap();
        (reserve.dropped, reserve.padded)
    }
}

fn check(status: i32) -> Result<(), i32> {
    if status == 0 { Ok(()) } else { Err(status) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ring(bytes: &[u8], priming: bool) -> Ring {
        let mut r = Ring::new(8, priming);
        r.samples.extend(bytes);
        r
    }

    #[test]
    fn playback_waits_for_a_full_ring_before_it_starts() {
        let mut r = ring(&[1; 4], true);
        let mut out = [9; 4];
        assert!(!r.play_into(&mut out));
        assert_eq!(out, [0; 4]);
        assert_eq!(r.samples.len(), 4, "priming keeps what has arrived");

        r.samples.extend([2; 4]);
        assert!(!r.play_into(&mut out));
        assert_eq!(out, [1; 4]);
        assert!(!r.play_into(&mut out));
        assert_eq!(out, [2; 4]);
    }

    #[test]
    fn an_underrun_pads_once_and_then_primes_again() {
        let mut r = ring(&[1; 2], false);
        let mut out = [9; 4];
        assert!(r.play_into(&mut out));
        assert_eq!(out, [1, 1, 0, 0]);
        assert!(r.priming);

        // A partial refill is held back instead of being played as another fragment.
        r.samples.extend([3; 4]);
        assert!(!r.play_into(&mut out));
        assert_eq!(out, [0; 4]);
        r.samples.extend([4; 4]);
        assert!(!r.play_into(&mut out));
        assert_eq!(out, [3; 4]);
    }

    #[test]
    fn the_playback_target_grows_when_dry_and_shrinks_only_with_spare_samples() {
        let limits = Adapt {
            min: 1,
            start: 2,
            max: 3,
            window: Duration::from_secs(60),
            after_dry: Duration::from_secs(180),
        };
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);
        let mut r = Ring::new(2 * 4, false);
        r.adapt(true, t0, 4, limits);
        assert_eq!(r.target, 12);
        r.adapt(true, t0, 4, limits);
        assert_eq!(r.target, 12, "capped at the maximum");

        // After running dry, the next window is longer.
        r.low = 8;
        r.adapt(false, at(60), 4, limits);
        assert_eq!(r.target, 12);
        r.adapt(false, at(180), 4, limits);
        assert_eq!(r.target, 8, "the ring always held two periods");

        // A window in which the ring dipped to one period keeps the target.
        r.low = 4;
        r.adapt(false, at(240), 4, limits);
        assert_eq!(r.target, 8);
        // A window without a single request proves nothing.
        r.adapt(false, at(300), 4, limits);
        assert_eq!(r.target, 8);
        r.low = 8;
        r.adapt(false, at(360), 4, limits);
        assert_eq!(r.target, 4);
        r.low = 8;
        r.adapt(false, at(420), 4, limits);
        assert_eq!(r.target, 4, "kept at the minimum");
    }

    #[test]
    fn playback_records_how_low_the_ring_ran() {
        let mut r = ring(&[1; 12], false);
        let mut out = [0; 4];
        r.play_into(&mut out);
        r.play_into(&mut out);
        assert_eq!(r.low, 8);
    }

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

    /// Records the default input as the game hears it, for tuning. `VFM_VOICE_SETTINGS` is a
    /// settings file, `VFM_VOICE_SECONDS` a length and `VFM_VOICE_OUT` takes the PCM.
    #[test]
    #[ignore = "records the Mac's default input"]
    fn record_the_microphone() {
        // guest/audio/vfm-audio.c: PipeWire takes a quantum from a reserve of three periods.
        const QUANTUM: usize = 1024 * 2;
        const RESERVE: usize = 3 * PERIOD_FRAMES * 2;
        let path = |name| std::env::var_os(name).unwrap_or_else(|| panic!("set {name}"));
        let seconds: usize = path("VFM_VOICE_SECONDS").to_str().unwrap().parse().unwrap();
        settings::load(path("VFM_VOICE_SETTINGS").as_ref());
        let devices = devices::inventory().expect("read Core Audio devices");
        let input = devices
            .iter()
            .find(|d| d.id == 0 && d.direction == devices::Direction::Input)
            .expect("default input");
        let queue = Queue::open(false, &input.uid).unwrap();
        let (mut reserve, mut pcm) = (Vec::new(), Vec::new());
        // Periods the Mac had no sound for, and quanta the guest had to fill up.
        let (mut empty, mut short) = (0, 0);
        let start = Instant::now();
        for quantum in 1..=seconds * RATE as usize * 2 / QUANTUM {
            while reserve.len() < RESERVE {
                let mut period = [0; PERIOD_FRAMES * 2];
                queue.capture(&mut period);
                empty += usize::from(period == [0; PERIOD_FRAMES * 2]);
                reserve.extend(period);
            }
            let due = Duration::from_secs_f64((quantum * QUANTUM / 2) as f64 / f64::from(RATE));
            std::thread::sleep(due.saturating_sub(start.elapsed()));
            short += usize::from(start.elapsed() > due + Duration::from_millis(10));
            pcm.extend(reserve.drain(..QUANTUM));
        }
        eprintln!("{empty} silent periods, {short} late quanta in {seconds} s");
        std::fs::write(path("VFM_VOICE_OUT"), pcm).unwrap();
    }

    /// Takes the default input's sound as the guest does (guest/audio/vfm-audio.c) and counts
    /// gaps. Keeps no sound.
    #[test]
    #[ignore = "records the Mac's default input"]
    fn the_microphone_has_no_gaps() {
        let devices = devices::inventory().expect("read Core Audio devices");
        let input = devices
            .iter()
            .find(|d| d.id == 0 && d.direction == devices::Direction::Input)
            .expect("default input");
        let queue = Queue::open(false, &input.uid).unwrap();
        let mut held = 0usize; // samples in the guest's ring
        let start = Instant::now();
        let (mut quanta, mut short, mut loudest) = (0u64, 0usize, 0u16);
        for second in 0..60u64 {
            while start.elapsed() < Duration::from_secs(second + 1) {
                if start.elapsed().as_secs_f64() >= (quanta + 1) as f64 * 1024.0 / 48000.0 {
                    quanta += 1;
                    short += 1024usize.saturating_sub(held);
                    held = held.saturating_sub(1024);
                }
                if held < 3 * PERIOD_FRAMES {
                    let mut period = [0; PERIOD_FRAMES * 2];
                    queue.capture(&mut period);
                    for bytes in period.as_chunks::<2>().0 {
                        loudest = loudest.max(i16::from_le_bytes(*bytes).unsigned_abs());
                    }
                    held += PERIOD_FRAMES;
                }
                std::thread::sleep(Duration::from_millis(2));
            }
            if second % 5 == 4 || second == 0 {
                let (dropped, padded) = queue.gaps();
                eprintln!(
                    "{:2} s: host padded {padded}, dropped {dropped}, guest short {short} samples; loudest {loudest}",
                    second + 1
                );
            }
        }
    }

    #[test]
    #[ignore = "plays noise on the Mac's default output and records the default input"]
    fn the_microphone_queue_hears_less_of_the_speaker() {
        use std::sync::Arc;
        use std::thread;
        // The queue's state is shared with Core Audio's threads already; its rings lock.
        struct Shared(Queue);
        unsafe impl Send for Shared {}
        unsafe impl Sync for Shared {}
        let devices = devices::inventory().expect("read Core Audio devices");
        let default = |direction| {
            devices
                .iter()
                .find(|d| d.id == 0 && d.direction == direction)
                .expect("default device")
                .uid
                .clone()
        };
        // The first input queue is cancelled; the second hears the raw microphone.
        let input = || {
            Arc::new(Shared(
                Queue::open(false, &default(devices::Direction::Input)).unwrap(),
            ))
        };
        let (cancelled, raw) = (input(), input());
        assert!(cancelled.0.cancels_echo() && !raw.0.cancels_echo());
        let speaker = Queue::open(true, &default(devices::Direction::Output)).unwrap();
        assert!(speaker.cancels_echo());

        const QUIET: usize = 200; // periods of silence, for each queue's noise floor
        const PERIODS: usize = QUIET + 1500;
        let record = |queue: Arc<Shared>| {
            thread::spawn(move || {
                let mut energy = Vec::with_capacity(PERIODS);
                let mut period = [0u8; PERIOD_FRAMES * 2];
                for _ in 0..PERIODS {
                    queue.0.capture(&mut period);
                    energy.push(
                        period
                            .as_chunks::<2>()
                            .0
                            .iter()
                            .map(|b| f64::from(i16::from_le_bytes(*b)).powi(2))
                            .sum::<f64>(),
                    );
                }
                energy
            })
        };
        let (a, b) = (record(cancelled.clone()), record(raw.clone()));
        // Bursts of noise, like a game's sound: 300 ms on, 200 ms off.
        let mut seed = 1u32;
        for n in 0..PERIODS + 20 {
            let on = n >= QUIET && (n - QUIET) % 50 < 30;
            let mut samples = [0u8; PERIOD_FRAMES * 4];
            for stereo in samples.as_chunks_mut::<4>().0 {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                let v = if on { ((seed >> 16) as i16) / 3 } else { 0 };
                stereo[..2].copy_from_slice(&v.to_le_bytes());
                stereo[2..].copy_from_slice(&v.to_le_bytes());
            }
            assert!(speaker.play(&samples));
        }
        let (a, b) = (a.join().unwrap(), b.join().unwrap());
        let mean = |e: &[f64]| e.iter().sum::<f64>() / e.len() as f64;
        let db = |x: f64| 10.0 * x.max(1e-9).log10() - 10.0 * (PERIOD_FRAMES as f64).log10();
        // Floor from the quiet start (minus start-up), echo from the last 5 s.
        let (fa, fb) = (mean(&a[50..QUIET]), mean(&b[50..QUIET]));
        let (ea, eb) = (mean(&a[PERIODS - 500..]), mean(&b[PERIODS - 500..]));
        // While the speaker plays, how much quieter the cancelled microphone is. The room's
        // own noise remains in both, so this understates the echo's reduction.
        let reduction = 10.0 * (eb / ea).log10();
        eprintln!(
            "raw: floor {:.1} dBFS, with speaker {:.1} dBFS; cancelled: floor {:.1} dBFS, \
             with speaker {:.1} dBFS; {reduction:.1} dB quieter",
            db(fb) - 90.3,
            db(eb) - 90.3,
            db(fa) - 90.3,
            db(ea) - 90.3
        );
        assert!(eb > 4.0 * fb, "the raw microphone barely heard the speaker");
        assert!(reduction > 10.0, "only {reduction:.1} dB quieter");
    }
}
