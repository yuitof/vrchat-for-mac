//! Voice isolation, a noise gate and gain for the guest's microphones (ADR-0050).
//!
//! Three of Apple's effect units run in order on each captured period, after the echo
//! canceller: AUSoundIsolation keeps voices and removes other sound, AUDynamicsProcessor's
//! expander is the gate, and AUPeakLimiter applies the gain without clipping. Each can be
//! off, and all can change while a microphone is in use. The units own no audio device, so
//! unlike Apple's voice-processing I/O unit they do not change other apps' audio.
//!
//! SPDX-License-Identifier: MIT

use crate::{AudioStreamBasicDescription, LINEAR_PCM, PERIOD_FRAMES, RATE, check};
use std::ffi::c_void;
use std::fs::File;
use std::io::Read;
use std::path::Path;
use std::ptr;
use std::sync::{Mutex, PoisonError};

// ---- Settings -----------------------------------------------------------------------------

/// The launcher's sliders have the same ranges (app/Microphone.swift).
const GATE_RANGE: std::ops::RangeInclusive<f32> = -70.0..=-20.0;
const GAIN_RANGE: std::ops::RangeInclusive<f32> = -20.0..=20.0;

#[derive(Clone, Copy, Debug, PartialEq)]
struct Settings {
    isolation: bool,
    /// The level in dBFS below which the microphone is silent; `None` turns the gate off.
    gate: Option<f32>,
    /// In dB. Applied after the gate, so it does not move the gate's level.
    gain: f32,
}

/// Used until the launcher's file is read. Keep in step with app/Microphone.swift.
static SETTINGS: Mutex<Settings> = Mutex::new(Settings {
    isolation: true,
    gate: Some(-50.0),
    gain: 0.0,
});

fn settings() -> Settings {
    *SETTINGS.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Settings {
    /// Three lines: `isolation on|off`, `gate DB|off` and `gain DB`. `None` if any is missing
    /// or out of range.
    fn parse(text: &str) -> Option<Self> {
        let (mut isolation, mut gate, mut gain) = (None, None, None);
        for line in text.lines() {
            match line.split_once(' ')? {
                ("isolation", "on") => isolation = Some(true),
                ("isolation", "off") => isolation = Some(false),
                ("gate", "off") => gate = Some(None),
                ("gate", db) => gate = Some(Some(db.parse().ok()?)),
                ("gain", db) => gain = Some(db.parse().ok()?),
                _ => return None,
            }
        }
        let settings = Self {
            isolation: isolation?,
            gate: gate?,
            gain: gain?,
        };
        (settings.gate.is_none_or(|db| GATE_RANGE.contains(&db))
            && GAIN_RANGE.contains(&settings.gain))
        .then_some(settings)
    }

    fn process_nothing(&self) -> bool {
        !self.isolation && self.gate.is_none() && self.gain == 0.0
    }
}

/// Reads the launcher's settings file. A missing or malformed file changes nothing.
pub(super) fn load(file: &Path) {
    let mut text = String::new();
    let read = File::open(file).and_then(|f| f.take(128).read_to_string(&mut text));
    let Some(new) = read.ok().and_then(|_| Settings::parse(&text)) else {
        return;
    };
    let mut current = SETTINGS.lock().unwrap_or_else(PoisonError::into_inner);
    if *current != new {
        *current = new;
        drop(current);
        let gate = new.gate.map_or("off".into(), |db| format!("{db} dB"));
        eprintln!(
            "vfm-audio: microphone: voice isolation {}, noise gate {gate}, gain {} dB",
            if new.isolation { "on" } else { "off" },
            new.gain
        );
    }
}

// ---- Audio units --------------------------------------------------------------------------

#[repr(C)]
struct AudioComponentDescription {
    kind: u32,
    subtype: u32,
    manufacturer: u32,
    flags: u32,
    flags_mask: u32,
}

#[repr(C)]
struct AudioTimeStamp {
    sample_time: f64,
    host_time: u64,
    rate_scalar: f64,
    word_clock_time: u64,
    smpte_time: [u64; 3],
    flags: u32,
    reserved: u32,
}

#[repr(C)]
struct AudioBuffer {
    channels: u32,
    bytes: u32,
    data: *mut c_void,
}

/// With one buffer: every unit here is mono.
#[repr(C)]
struct AudioBufferList {
    count: u32,
    buffer: AudioBuffer,
}

type AudioUnit = *mut c_void;
type RenderCallback = extern "C" fn(
    user: *mut c_void,
    flags: *mut u32,
    time: *const AudioTimeStamp,
    bus: u32,
    frames: u32,
    data: *mut AudioBufferList,
) -> i32;

#[repr(C)]
struct RenderCallbackStruct {
    callback: RenderCallback,
    user: *mut c_void,
}

#[link(name = "AudioToolbox", kind = "framework")]
unsafe extern "C" {
    fn AudioComponentFindNext(
        after: *mut c_void,
        description: *const AudioComponentDescription,
    ) -> *mut c_void;
    fn AudioComponentInstanceNew(component: *mut c_void, out: *mut AudioUnit) -> i32;
    fn AudioComponentInstanceDispose(unit: AudioUnit) -> i32;
    fn AudioUnitInitialize(unit: AudioUnit) -> i32;
    fn AudioUnitGetProperty(
        unit: AudioUnit,
        property: u32,
        scope: u32,
        element: u32,
        data: *mut c_void,
        bytes: *mut u32,
    ) -> i32;
    fn AudioUnitSetProperty(
        unit: AudioUnit,
        property: u32,
        scope: u32,
        element: u32,
        data: *const c_void,
        bytes: u32,
    ) -> i32;
    fn AudioUnitSetParameter(
        unit: AudioUnit,
        parameter: u32,
        scope: u32,
        element: u32,
        value: f32,
        offset: u32,
    ) -> i32;
    fn AudioUnitRender(
        unit: AudioUnit,
        flags: *mut u32,
        time: *const AudioTimeStamp,
        bus: u32,
        frames: u32,
        data: *mut AudioBufferList,
    ) -> i32;
}

// <AudioToolbox/AudioUnitProperties.h> and <AudioToolbox/AudioUnitParameters.h>
const STREAM_FORMAT: u32 = 8;
const LATENCY: u32 = 12;
const MAXIMUM_FRAMES_PER_SLICE: u32 = 14;
const SET_RENDER_CALLBACK: u32 = 23;
const GLOBAL: u32 = 0;
const INPUT: u32 = 1;
const OUTPUT: u32 = 2;
const FLOAT_PACKED_NON_INTERLEAVED: u32 = 1 | 1 << 3 | 1 << 5;
const SAMPLE_TIME_VALID: u32 = 1;

const SOUND_ISOLATION: &[u8; 4] = b"vois";
const SOUND_TO_ISOLATE: u32 = 1;
/// The standard model. The "high quality" one adds 36 ms and keeps more of a distant voice.
const VOICE: f32 = 1.0;

const DYNAMICS_PROCESSOR: &[u8; 4] = b"dcmp";
const COMPRESSION_THRESHOLD: u32 = 0;
const EXPANSION_RATIO: u32 = 2;
const EXPANSION_THRESHOLD: u32 = 3;
/// The highest threshold there is, above full scale: no compression.
const NO_COMPRESSION: f32 = 20.0;
const GATE_RATIO: f32 = 10.0;
/// The gate opens and closes by moving the expander's threshold between its limits: all
/// sound is above the one and below the other. The expander looks 5 ms ahead, opens at once
/// and closes over about 100 ms. Its own detector follows peaks and has no hold, so with the
/// threshold at the gate's level it would cut the quiet parts out of words.
const GATE_OPEN: f32 = -120.0;
const GATE_CLOSED: f32 = 0.0;
/// How long the gate stays open after the last period above its level.
const GATE_HOLD_PERIODS: u32 = 20;

const PEAK_LIMITER: &[u8; 4] = b"lmtr";
const PRE_GAIN: u32 = 2;

type Samples = [f32; PERIOD_FRAMES];

/// One of Apple's effects, mono at 48 kHz.
struct Unit {
    unit: AudioUnit,
    /// Heap-allocated: the render callback reads it by address.
    input: *mut Samples,
    sample_time: f64,
    /// The unit's delay, in whole periods.
    delay: u32,
    /// Periods to keep silent: after a pause the unit first returns the audio it still holds.
    /// AudioUnitReset does not clear all of it from AUSoundIsolation.
    stale: u32,
}

// A unit may move between threads. `Voice` uses it from one at a time.
unsafe impl Send for Unit {}

impl Drop for Unit {
    fn drop(&mut self) {
        // SAFETY: both were created in `new`; no render is in progress.
        unsafe {
            AudioComponentInstanceDispose(self.unit);
            drop(Box::from_raw(self.input));
        }
    }
}

extern "C" fn supply(
    user: *mut c_void,
    _flags: *mut u32,
    _time: *const AudioTimeStamp,
    _bus: u32,
    frames: u32,
    data: *mut AudioBufferList,
) -> i32 {
    // SAFETY: called within `Unit::run`, which has filled the first `frames` of the input.
    // The unit provides one mono buffer for as many samples, or takes the input's address.
    unsafe {
        let buffer = &mut (*data).buffer;
        let frames = (frames as usize).min(PERIOD_FRAMES);
        if buffer.data.is_null() {
            buffer.data = user;
        } else {
            ptr::copy_nonoverlapping(user.cast::<f32>(), buffer.data.cast(), frames);
        }
        buffer.bytes = (frames * size_of::<f32>()) as u32;
    }
    0
}

impl Unit {
    fn new(subtype: &[u8; 4], parameters: &[(u32, f32)]) -> Result<Self, i32> {
        let description = AudioComponentDescription {
            kind: u32::from_be_bytes(*b"aufx"),
            subtype: u32::from_be_bytes(*subtype),
            manufacturer: u32::from_be_bytes(*b"appl"),
            flags: 0,
            flags_mask: 0,
        };
        let format = AudioStreamBasicDescription {
            sample_rate: f64::from(RATE),
            format_id: LINEAR_PCM,
            format_flags: FLOAT_PACKED_NON_INTERLEAVED,
            bytes_per_packet: 4,
            frames_per_packet: 1,
            bytes_per_frame: 4,
            channels_per_frame: 1,
            bits_per_channel: 32,
            reserved: 0,
        };
        let mut unit = ptr::null_mut();
        // SAFETY: the description and `unit` outlive the calls.
        check(unsafe {
            let component = AudioComponentFindNext(ptr::null_mut(), &description);
            if component.is_null() {
                -1
            } else {
                AudioComponentInstanceNew(component, &mut unit)
            }
        })?;
        let mut unit = Self {
            unit,
            input: Box::into_raw(Box::new([0.0; PERIOD_FRAMES])),
            sample_time: 0.0,
            delay: 0,
            stale: 0,
        };
        unit.set_property(STREAM_FORMAT, INPUT, &format)?;
        unit.set_property(STREAM_FORMAT, OUTPUT, &format)?;
        unit.set_property(MAXIMUM_FRAMES_PER_SLICE, GLOBAL, &(PERIOD_FRAMES as u32))?;
        let source = RenderCallbackStruct {
            callback: supply,
            user: unit.input.cast(),
        };
        unit.set_property(SET_RENDER_CALLBACK, INPUT, &source)?;
        for &(parameter, value) in parameters {
            check(unit.set(parameter, value))?;
        }
        let (mut seconds, mut bytes) = (0.0f64, size_of::<f64>() as u32);
        // SAFETY: the unit writes at most `bytes` to `seconds`.
        check(unsafe {
            match AudioUnitInitialize(unit.unit) {
                0 => AudioUnitGetProperty(
                    unit.unit,
                    LATENCY,
                    GLOBAL,
                    0,
                    (&raw mut seconds).cast(),
                    &mut bytes,
                ),
                status => status,
            }
        })?;
        unit.delay = (seconds * f64::from(RATE) / PERIOD_FRAMES as f64).ceil() as u32;
        Ok(unit)
    }

    fn set_property<T>(&self, property: u32, scope: u32, value: &T) -> Result<(), i32> {
        // SAFETY: the unit copies `size_of::<T>()` bytes during the call.
        check(unsafe {
            AudioUnitSetProperty(
                self.unit,
                property,
                scope,
                0,
                (value as *const T).cast(),
                size_of::<T>() as u32,
            )
        })
    }

    fn set(&self, parameter: u32, value: f32) -> i32 {
        // SAFETY: the unit is valid until dropped.
        unsafe { AudioUnitSetParameter(self.unit, parameter, GLOBAL, 0, value, 0) }
    }

    /// Processes up to a period in place. The samples are unchanged on error.
    fn run(&mut self, samples: &mut [f32]) -> i32 {
        let time = AudioTimeStamp {
            sample_time: self.sample_time,
            host_time: 0,
            rate_scalar: 0.0,
            word_clock_time: 0,
            smpte_time: [0; 3],
            flags: SAMPLE_TIME_VALID,
            reserved: 0,
        };
        let mut output: Samples = [0.0; PERIOD_FRAMES];
        let mut list = AudioBufferList {
            count: 1,
            buffer: AudioBuffer {
                channels: 1,
                bytes: size_of_val(samples) as u32,
                data: output.as_mut_ptr().cast(),
            },
        };
        let mut flags = 0;
        // SAFETY: `samples` is at most a period long. The unit calls `supply` on this thread,
        // then writes to `output` or points the list at a buffer it owns until its next call.
        let status = unsafe {
            ptr::copy_nonoverlapping(samples.as_ptr(), self.input.cast(), samples.len());
            let frames = samples.len() as u32;
            let status = AudioUnitRender(self.unit, &mut flags, &time, 0, frames, &mut list);
            if status == 0 {
                ptr::copy_nonoverlapping(
                    list.buffer.data.cast(),
                    samples.as_mut_ptr(),
                    samples.len(),
                );
            }
            status
        };
        self.sample_time += samples.len() as f64;
        if self.stale > 0 {
            self.stale -= 1;
            samples.fill(0.0);
        }
        status
    }
}

// ---- The chain ----------------------------------------------------------------------------

/// A step's unit, created when the step is first turned on.
#[derive(Default)]
enum Step {
    #[default]
    Unused,
    Ready(Unit),
    Failed,
}

impl Step {
    fn unused(&self) -> bool {
        matches!(self, Self::Unused)
    }

    /// The unit if the step is on.
    fn active(&mut self, on: bool) -> Option<&mut Unit> {
        let Self::Ready(unit) = self else { return None };
        if !on {
            unit.stale = unit.delay;
        }
        on.then_some(unit)
    }
}

#[derive(Default)]
struct Chain {
    isolation: Step,
    gate: Step,
    limiter: Step,
    /// What the gate's and limiter's units were last set to.
    threshold: f32,
    gain: f32,
    /// Periods until the gate closes.
    hold: u32,
    reported: bool,
}

/// One microphone's processing.
#[derive(Default)]
pub(super) struct Voice(Mutex<Chain>);

impl Voice {
    /// Creates the units that the current settings need. Loading the isolation model takes
    /// about 80 ms, so this must not run on the queue's thread.
    pub(super) fn prepare(&self) {
        let settings = settings();
        let chain = || self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let create = |name: &str, subtype, parameters: &[(u32, f32)]| {
            Unit::new(subtype, parameters).map_or_else(
                |status| {
                    eprintln!("vfm-audio: cannot start the {name} (OSStatus {status})");
                    Step::Failed
                },
                Step::Ready,
            )
        };
        // The queue's thread holds the lock while it processes, so create units without it.
        // Only the thread that owns the queue prepares it: no unit is created twice.
        if settings.isolation && chain().isolation.unused() {
            let step = create(
                "voice isolation",
                SOUND_ISOLATION,
                &[(SOUND_TO_ISOLATE, VOICE)],
            );
            chain().isolation = step;
        }
        if settings.gate.is_some() && chain().gate.unused() {
            let parameters = [
                (COMPRESSION_THRESHOLD, NO_COMPRESSION),
                (EXPANSION_RATIO, GATE_RATIO),
                (EXPANSION_THRESHOLD, GATE_CLOSED),
            ];
            let step = create("noise gate", DYNAMICS_PROCESSOR, &parameters);
            let mut chain = chain();
            (chain.gate, chain.threshold) = (step, GATE_CLOSED);
        }
        if settings.gain != 0.0 && chain().limiter.unused() {
            let step = create(
                "microphone gain",
                PEAK_LIMITER,
                &[(PRE_GAIN, settings.gain)],
            );
            let mut chain = chain();
            (chain.limiter, chain.gain) = (step, settings.gain);
        }
    }

    /// Processes captured mono PCM in place, on the queue's thread.
    pub(super) fn process(&self, captured: &mut [u8]) {
        let settings = settings();
        let mut chain = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let mut buffer: Samples = [0.0; PERIOD_FRAMES];
        for period in captured.chunks_mut(PERIOD_FRAMES * 2) {
            let pcm = period.as_chunks_mut::<2>().0;
            let samples = &mut buffer[..pcm.len()];
            for (sample, bytes) in samples.iter_mut().zip(&*pcm) {
                *sample = f32::from(i16::from_le_bytes(*bytes)) / 32768.0;
            }
            chain.run(settings, samples);
            if settings.process_nothing() {
                continue; // leave the microphone's own samples
            }
            for (bytes, sample) in pcm.iter_mut().zip(&*samples) {
                // `as` saturates, and turns NaN into silence.
                *bytes = ((sample * 32768.0).round() as i16).to_le_bytes();
            }
        }
    }
}

impl Chain {
    fn run(&mut self, settings: Settings, samples: &mut [f32]) {
        let mut status = 0;
        if let Some(unit) = self.isolation.active(settings.isolation) {
            status = unit.run(samples);
        }
        if let Some(unit) = self.gate.active(settings.gate.is_some()) {
            let above = settings.gate.is_some_and(|gate| level_db(samples) > gate);
            self.hold = if above {
                GATE_HOLD_PERIODS
            } else {
                self.hold.saturating_sub(1)
            };
            let threshold = if self.hold > 0 {
                GATE_OPEN
            } else {
                GATE_CLOSED
            };
            if threshold != self.threshold {
                unit.set(EXPANSION_THRESHOLD, threshold);
                self.threshold = threshold;
            }
            status = status.min(unit.run(samples));
        }
        if let Some(unit) = self.limiter.active(settings.gain != 0.0) {
            if settings.gain != self.gain {
                unit.set(PRE_GAIN, settings.gain);
                self.gain = settings.gain;
            }
            status = status.min(unit.run(samples));
        }
        if status != 0 && !self.reported {
            self.reported = true;
            eprintln!("vfm-audio: microphone processing failed (OSStatus {status})");
        }
    }
}

/// RMS level relative to full scale.
fn level_db(samples: &[f32]) -> f32 {
    let power = samples.iter().map(|s| s * s).sum::<f32>() / samples.len().max(1) as f32;
    10.0 * power.max(1e-12).log10()
}

#[cfg(test)]
mod tests {
    use super::*;

    const OFF: Settings = Settings {
        isolation: false,
        gate: None,
        gain: 0.0,
    };

    /// The settings are global, so tests that change them take turns.
    fn with<T>(settings: Settings, test: impl FnOnce(&Voice) -> T) -> T {
        static TURN: Mutex<()> = Mutex::new(());
        let _turn = TURN.lock().unwrap_or_else(PoisonError::into_inner);
        *SETTINGS.lock().unwrap() = settings;
        let voice = Voice::default();
        voice.prepare();
        test(&voice)
    }

    fn change(voice: &Voice, settings: Settings) {
        *SETTINGS.lock().unwrap() = settings;
        voice.prepare();
    }

    /// Processes `periods` periods of a signal; returns each one's level in dBFS and the peak.
    fn play(voice: &Voice, periods: usize, mut signal: impl FnMut() -> f32) -> (Vec<f32>, i16) {
        let mut peak = 0;
        let levels = (0..periods)
            .map(|_| {
                let mut pcm: Vec<u8> = (0..PERIOD_FRAMES)
                    .flat_map(|_| ((signal() * 32768.0) as i16).to_le_bytes())
                    .collect();
                voice.process(&mut pcm);
                let out: Vec<i16> = pcm
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .map(|b| i16::from_le_bytes(*b))
                    .collect();
                peak = out
                    .iter()
                    .map(|s| s.saturating_abs())
                    .max()
                    .unwrap()
                    .max(peak);
                let samples: Vec<f32> = out.iter().map(|s| f32::from(*s) / 32768.0).collect();
                level_db(&samples)
            })
            .collect();
        (levels, peak)
    }

    /// A 500 Hz sine with the given RMS level.
    fn tone(db: f32) -> impl FnMut() -> f32 {
        let amplitude = 10f32.powf(db / 20.0) * std::f32::consts::SQRT_2;
        let mut n = 0u32;
        move || {
            n = (n + 1) % 96;
            amplitude * (n as f32 * std::f32::consts::TAU / 96.0).sin()
        }
    }

    fn noise(db: f32) -> impl FnMut() -> f32 {
        let amplitude = 10f32.powf(db / 20.0) * 3f32.sqrt();
        let mut seed = 1u32;
        move || {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            amplitude * ((seed >> 16) as f32 / 32768.0 - 1.0)
        }
    }

    /// Buzzes at a speaking pitch through three vowel resonances, three syllables a second.
    /// The isolation model takes it for a voice.
    fn voice_like(db: f32) -> impl FnMut() -> f32 {
        let rate = RATE as f32;
        let mut filters = [(700.0, 90.0), (1200.0, 110.0), (2600.0, 160.0)].map(|(f, width)| {
            let r = (-std::f32::consts::PI * width / rate).exp();
            let feedback = 2.0 * r * (std::f32::consts::TAU * f / rate).cos();
            (feedback, r * r, 0.0f32, 0.0f32)
        });
        let (mut phase, mut n) = (0.0f32, 0u32);
        move || {
            n += 1;
            let t = n as f32 / rate;
            phase += (130.0 + 20.0 * (t * 9.0).sin()) / rate;
            let mut x = if phase >= 1.0 { 1.0 } else { 0.0 };
            phase = phase.fract();
            for (a, b, y1, y2) in &mut filters {
                let y = x + *a * *y1 - *b * *y2;
                (*y2, *y1) = (*y1, y);
                x = y;
            }
            let syllable = (t * 3.0 * std::f32::consts::PI).sin().abs();
            10f32.powf(db / 20.0) * syllable * x / 2000.0
        }
    }

    #[test]
    fn settings_need_every_line_within_range() {
        assert_eq!(
            Settings::parse("isolation on\ngate -42\ngain 6\n"),
            Some(Settings {
                isolation: true,
                gate: Some(-42.0),
                gain: 6.0
            })
        );
        assert_eq!(
            Settings::parse("isolation off\ngate off\ngain 0"),
            Some(OFF)
        );
        for bad in [
            "",
            "isolation on\ngate -42",
            "isolation on\ngate -42\ngain 60",
            "isolation on\ngate 0\ngain 6",
            "isolation on\ngate NaN\ngain 6",
            "isolation maybe\ngate off\ngain 6",
        ] {
            assert_eq!(Settings::parse(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn with_everything_off_samples_pass_unchanged() {
        with(OFF, |voice| {
            let pcm: Vec<u8> = (0..PERIOD_FRAMES * 2).map(|n| (n * 7) as u8).collect();
            let mut out = pcm.clone();
            voice.process(&mut out);
            assert_eq!(out, pcm);
        });
    }

    #[test]
    fn isolation_removes_steady_noise() {
        let settings = Settings {
            isolation: true,
            ..OFF
        };
        with(settings, |voice| {
            let (levels, _) = play(voice, 300, noise(-40.0));
            let after = levels[200..].iter().copied().fold(f32::MIN, f32::max);
            assert!(after < -60.0, "noise at -40 dBFS left at {after:.1} dBFS");
        });
    }

    #[test]
    fn isolation_keeps_a_voice() {
        let loudest = |settings| {
            with(settings, |voice| {
                let (levels, _) = play(voice, 300, voice_like(-20.0));
                levels[100..].iter().copied().fold(f32::MIN, f32::max)
            })
        };
        let before = loudest(OFF);
        let after = loudest(Settings {
            isolation: true,
            ..OFF
        });
        assert!(
            (after - before).abs() < 3.0,
            "{before:.1} -> {after:.1} dBFS"
        );
    }

    #[test]
    fn the_gate_silences_only_what_stays_below_its_level() {
        let settings = Settings {
            gate: Some(-40.0),
            ..OFF
        };
        with(settings, |voice| {
            let (quiet, _) = play(voice, 50, tone(-46.0));
            assert!(quiet[15..].iter().all(|&l| l < -90.0), "{quiet:?}");
            let (loud, _) = play(voice, 50, tone(-30.0));
            assert!(loud[1..].iter().all(|l| (l + 30.0).abs() < 0.5), "{loud:?}");
            // The end of a word passes until the hold ends.
            let (tail, _) = play(voice, 50, tone(-46.0));
            assert!(
                tail[1..18].iter().all(|l| (l + 46.0).abs() < 0.5),
                "{tail:?}"
            );
            assert!(tail[35..].iter().all(|&l| l < -90.0), "{tail:?}");
        });
    }

    #[test]
    fn gain_changes_the_level_without_clipping_or_moving_the_gate() {
        let boost = Settings {
            gate: Some(-40.0),
            gain: 12.0,
            ..OFF
        };
        with(boost, |voice| {
            let (levels, _) = play(voice, 50, tone(-30.0));
            assert!((levels[40] + 18.0).abs() < 0.5, "{levels:?}");
            let (loud, peak) = play(voice, 50, tone(-6.0));
            assert!(loud[40] > -6.0 && peak < i16::MAX, "{} {peak}", loud[40]);
            // 12 dB louder this would be above the gate's level.
            let (quiet, _) = play(voice, 50, tone(-46.0));
            assert!(quiet[40] < -90.0, "{quiet:?}");
            // Changes while the microphone is in use.
            change(voice, Settings { gain: -10.0, ..OFF });
            let (levels, _) = play(voice, 50, tone(-30.0));
            assert!((levels[40] + 40.0).abs() < 0.5, "{levels:?}");
        });
    }

    #[test]
    fn a_step_turned_on_again_does_not_replay_old_audio() {
        let on = Settings {
            isolation: true,
            ..OFF
        };
        with(on, |voice| {
            let (levels, _) = play(voice, 149, voice_like(-20.0));
            assert!(levels[148] > -40.0, "{levels:?}");
            change(voice, OFF);
            play(voice, 5, || 0.0);
            change(voice, on);
            let (levels, _) = play(voice, 20, || 0.0);
            assert!(levels.iter().all(|&l| l < -90.0), "{levels:?}");
        });
    }

    /// Runs a recording (mono, signed 16-bit, 48 kHz, no header) through the chain, for
    /// tuning. `VFM_VOICE_SETTINGS` is a settings file; `VFM_VOICE_IN` and `_OUT` are PCM.
    #[test]
    #[ignore = "needs a recording"]
    fn process_a_recording() {
        let path = |name| std::env::var_os(name).unwrap_or_else(|| panic!("set {name}"));
        let settings = std::fs::read_to_string(path("VFM_VOICE_SETTINGS")).unwrap();
        let mut pcm = std::fs::read(path("VFM_VOICE_IN")).unwrap();
        with(Settings::parse(&settings).expect("settings"), |voice| {
            let mut slowest = std::time::Duration::ZERO;
            let start = std::time::Instant::now();
            for period in pcm.chunks_mut(PERIOD_FRAMES * 2) {
                let t = std::time::Instant::now();
                voice.process(period);
                slowest = slowest.max(t.elapsed());
            }
            let audio = pcm.len() as f64 / 2.0 / f64::from(RATE);
            eprintln!(
                "{audio:.0} s in {:.2} s; slowest period {slowest:?}",
                start.elapsed().as_secs_f64()
            );
        });
        std::fs::write(path("VFM_VOICE_OUT"), pcm).unwrap();
    }
}
