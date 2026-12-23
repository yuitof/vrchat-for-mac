//! Software echo cancellation (WebRTC AEC3) for the guest's microphone.
//!
//! One Mac output queue supplies the reference: each period it plays, after muting, as
//! Core Audio takes it. One Mac input queue is cancelled: each period it captures, before
//! it reaches the ring. Further queues pass through unchanged. AEC3 estimates the delay
//! between the two itself, so the devices need not be the defaults or a pair. Nothing
//! else in the Mac's audio changes; other apps are not ducked.
//!
//! SPDX-License-Identifier: MIT

use crate::{PERIOD_FRAMES, RATE};
use std::ffi::c_void;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

unsafe extern "C" {
    fn vfm_aec3_new(rate: i32, render_channels: i32, capture_channels: i32) -> *mut c_void;
    fn vfm_aec3_render(aec: *mut c_void, frame: *const i16) -> i32;
    fn vfm_aec3_capture(aec: *mut c_void, frame: *mut i16, delay_ms: i32) -> i32;
}

const RENDER_CHANNELS: usize = 2;
const CAPTURE_CHANNELS: usize = 1;
/// Time from a period's render call to its echo's capture call: two queued 10 ms output
/// buffers, a captured 10 ms buffer, and device latency. A hint; AEC3 measures it.
const DELAY_MS: i32 = 50;

/// Turned off with `VFM_ECHO_CANCELLATION=0`, which leaves every queue unchanged.
fn enabled() -> bool {
    std::env::var_os("VFM_ECHO_CANCELLATION").is_none_or(|v| v != "0")
}

// WebRTC's audio processing module takes render and capture calls from one thread each,
// concurrently. One queue at a time holds each direction (`Claim`).
struct Canceller(*mut c_void);
unsafe impl Send for Canceller {}
unsafe impl Sync for Canceller {}

fn canceller() -> Option<&'static Canceller> {
    static CANCELLER: OnceLock<Option<Canceller>> = OnceLock::new();
    CANCELLER
        .get_or_init(|| {
            if !enabled() {
                return None;
            }
            let aec = unsafe {
                vfm_aec3_new(RATE as i32, RENDER_CHANNELS as i32, CAPTURE_CHANNELS as i32)
            };
            if aec.is_null() {
                eprintln!("vfm-audio: cannot create the echo canceller");
            }
            (!aec.is_null()).then_some(Canceller(aec))
        })
        .as_ref()
}

/// The queue that holds each direction, by its state's address; 0 if none.
static RENDER: AtomicUsize = AtomicUsize::new(0);
static CAPTURE: AtomicUsize = AtomicUsize::new(0);
static REPORTED: AtomicBool = AtomicBool::new(false);

/// A queue's hold on one direction of the canceller.
pub(super) struct Claim {
    slot: &'static AtomicUsize,
    owner: usize,
}

impl Claim {
    /// `None` if cancellation is off or another queue holds the direction.
    pub(super) fn new(output: bool, owner: usize) -> Option<Self> {
        canceller()?;
        let slot = if output { &RENDER } else { &CAPTURE };
        slot.compare_exchange(0, owner, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
            .then_some(Self { slot, owner })
    }
}

impl Drop for Claim {
    fn drop(&mut self) {
        let _ = self
            .slot
            .compare_exchange(self.owner, 0, Ordering::AcqRel, Ordering::Acquire);
    }
}

fn report(what: &str, status: i32) {
    if status != 0 && !REPORTED.swap(true, Ordering::Relaxed) {
        eprintln!("vfm-audio: echo canceller rejected a {what} period (error {status})");
    }
}

/// Feeds what the reference queue plays: interleaved stereo, whole 10 ms periods.
/// Skipped while no microphone is cancelled.
pub(super) fn render(_claim: &Claim, played: &[u8]) {
    let Some(aec) = canceller() else { return };
    if CAPTURE.load(Ordering::Acquire) == 0 {
        return;
    }
    let mut frame = [0i16; PERIOD_FRAMES * RENDER_CHANNELS];
    for period in played.chunks_exact(frame.len() * 2) {
        for (sample, bytes) in frame.iter_mut().zip(period.as_chunks::<2>().0) {
            *sample = i16::from_le_bytes(*bytes);
        }
        report("playback", unsafe {
            vfm_aec3_render(aec.0, frame.as_ptr())
        });
    }
}

/// Cancels the echo in place in what the microphone queue captured: mono, whole 10 ms
/// periods. A trailing partial period passes through.
pub(super) fn capture(_claim: &Claim, captured: &mut [u8]) {
    let Some(aec) = canceller() else { return };
    let mut frame = [0i16; PERIOD_FRAMES * CAPTURE_CHANNELS];
    for period in captured.chunks_exact_mut(frame.len() * 2) {
        for (sample, bytes) in frame.iter_mut().zip(period.as_chunks::<2>().0) {
            *sample = i16::from_le_bytes(*bytes);
        }
        report("microphone", unsafe {
            vfm_aec3_capture(aec.0, frame.as_mut_ptr(), DELAY_MS)
        });
        for (bytes, sample) in period.as_chunks_mut::<2>().0.iter_mut().zip(frame) {
            *bytes = sample.to_le_bytes();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A periodic noise burst, standing in for the game's sound.
    fn game(period: usize) -> [i16; PERIOD_FRAMES] {
        let mut seed = 0x1234_5678u32.wrapping_add(period as u32 * 7919);
        std::array::from_fn(|_| {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            ((seed >> 16) as i16) / 4
        })
    }

    fn energy(samples: &[u8]) -> f64 {
        samples
            .as_chunks::<2>()
            .0
            .iter()
            .map(|b| f64::from(i16::from_le_bytes(*b)).powi(2))
            .sum()
    }

    #[test]
    fn the_canceller_removes_a_delayed_echo_of_the_reference() {
        let render_claim = Claim::new(true, 1).expect("render");
        let capture_claim = Claim::new(false, 2).expect("capture");
        assert!(Claim::new(false, 3).is_none(), "one microphone at a time");
        // The microphone hears the speaker 60 ms later at half the level.
        const DELAY: usize = 6;
        let (mut before, mut after) = (0.0, 0.0);
        for period in 0..1000 {
            let played: Vec<u8> = game(period)
                .iter()
                .flat_map(|s| [s.to_le_bytes(), s.to_le_bytes()].concat())
                .collect();
            render(&render_claim, &played);
            let mut heard: Vec<u8> = match period.checked_sub(DELAY) {
                Some(p) => game(p).iter().flat_map(|s| (s / 2).to_le_bytes()).collect(),
                None => vec![0; PERIOD_FRAMES * 2],
            };
            if period >= 800 {
                before += energy(&heard);
            }
            capture(&capture_claim, &mut heard);
            if period >= 800 {
                after += energy(&heard);
            }
        }
        let db = 10.0 * (after / before).log10();
        eprintln!("echo reduced by {:.1} dB", -db);
        assert!(db < -20.0, "echo reduced by only {:.1} dB", -db);
        drop(capture_claim);
        assert!(Claim::new(false, 3).is_some(), "released");
    }
}
