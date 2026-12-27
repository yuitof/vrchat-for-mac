//! Voice isolation, gain and a noise gate for the guest's microphones (ADR-0050).
//!
//! Three of Apple's effect units run in order on each captured period, after the echo
//! canceller: AUSoundIsolation keeps voices and removes other sound, AUPeakLimiter applies
//! the gain without clipping, and AUDynamicsProcessor's expander is the gate. The gain is
//! fixed, or follows how loud the voice is (see `loudness`, ADR-0055). Each can be
//! off, and all can change while a microphone is in use. The units own no audio device, so
//! unlike Apple's voice-processing I/O unit they do not change other apps' audio.
//!
//! SPDX-License-Identifier: MIT

use crate::PERIOD_FRAMES;
use crate::levels::{self, Levels, Source, level_db, peak_db};
use crate::loudness::Loudness;
use crate::settings::{self, Settings};
use crate::spectrum::{self, Spectrum};
use crate::units::{PEAK_LIMITER, PRE_GAIN, Samples, Unit, from_pcm, to_pcm};
use std::sync::{Mutex, PoisonError};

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
    limiter: Step,
    gate: Step,
    /// What the gate's and limiter's units were last set to.
    threshold: f32,
    gain: f32,
    loudness: Loudness,
    /// Periods until the gate closes.
    hold: u32,
    levels: Levels,
    spectrum: Spectrum,
    reported: bool,
}

/// One microphone's processing.
#[derive(Default)]
pub(super) struct Voice(Mutex<Chain>);

impl Voice {
    /// Creates the units that the current settings need. Loading the isolation model takes
    /// about 80 ms, so this must not run on the queue's thread.
    pub(super) fn prepare(&self) {
        levels::prepare();
        spectrum::prepare();
        let settings = settings::current();
        let chain = || self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let create = |name: &str, subtype, parameters: &[(u32, f32)]| {
            Unit::new(subtype, 1, parameters).map_or_else(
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
        if settings.gain != Some(0.0) && chain().limiter.unused() {
            let gain = settings.gain.unwrap_or(0.0);
            let step = create("microphone gain", PEAK_LIMITER, &[(PRE_GAIN, gain)]);
            let mut chain = chain();
            (chain.limiter, chain.gain) = (step, gain);
        }
    }

    /// Processes captured mono PCM in place, on the queue's thread.
    pub(super) fn process(&self, captured: &mut [u8]) {
        let settings = settings::current();
        let mut chain = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let mut samples = [[0.0; PERIOD_FRAMES]];
        for period in captured.chunks_mut(PERIOD_FRAMES * 2) {
            let pcm = period.as_chunks_mut::<2>().0;
            for (sample, bytes) in samples[0].iter_mut().zip(&*pcm) {
                *sample = from_pcm(*bytes);
            }
            chain.run(settings, &mut samples, pcm.len());
            if settings.raw_microphone() {
                continue; // leave the microphone's own samples
            }
            for (bytes, sample) in pcm.iter_mut().zip(samples[0]) {
                *bytes = to_pcm(sample);
            }
        }
    }
}

impl Chain {
    fn run(&mut self, settings: Settings, samples: &mut [Samples; 1], frames: usize) {
        let mut status = 0;
        if let Some(unit) = self.isolation.active(settings.isolation) {
            status = unit.run(samples, frames);
        }
        // Also while the gain is fixed, so that it is right as soon as it follows the voice.
        let level = level_db(&samples[0][..frames]);
        let peak = peak_db(&samples[0][..frames]);
        let followed = self.loudness.follow(level, peak, settings.target);
        if let Some(unit) = self.limiter.active(settings.gain != Some(0.0)) {
            let gain = settings.gain.unwrap_or(followed);
            if gain != self.gain {
                unit.set(PRE_GAIN, gain);
                self.gain = gain;
            }
            status = status.min(unit.run(samples, frames));
        }
        let input = level_db(&samples[0][..frames]);
        self.spectrum.follow(&samples[0][..frames]);
        if let Some(unit) = self.gate.active(settings.gate.is_some()) {
            let above = settings.gate.is_some_and(|gate| input > gate);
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
            status = status.min(unit.run(samples, frames));
        }
        let output = level_db(&samples[0][..frames]);
        levels::show(&self.spectrum.bands);
        self.levels.update(Source::Microphone, input, output);
        if status != 0 && !self.reported {
            self.reported = true;
            eprintln!("vfm-audio: microphone processing failed (OSStatus {status})");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::RATE;
    use crate::settings::tests::OFF;

    /// Tests a microphone that starts with the given settings.
    fn with<T>(settings: Settings, test: impl FnOnce(&Voice) -> T) -> T {
        settings::tests::with(settings, || {
            let voice = Voice::default();
            voice.prepare();
            test(&voice)
        })
    }

    fn change(voice: &Voice, settings: Settings) {
        settings::tests::change(settings);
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
    fn the_gate_follows_the_gain_which_does_not_clip() {
        let boost = Settings {
            gate: Some(-40.0),
            gain: Some(12.0),
            ..OFF
        };
        with(boost, |voice| {
            let (levels, _) = play(voice, 50, tone(-30.0));
            assert!((levels[40] + 18.0).abs() < 0.5, "{levels:?}");
            let (loud, peak) = play(voice, 50, tone(-6.0));
            assert!(loud[40] > -6.0 && peak < i16::MAX, "{} {peak}", loud[40]);
            // Only with the gain is this above the gate's level.
            let (raised, _) = play(voice, 50, tone(-46.0));
            assert!((raised[40] + 34.0).abs() < 0.5, "{raised:?}");
            let (quiet, _) = play(voice, 50, tone(-56.0));
            assert!(quiet[40] < -90.0, "{quiet:?}");
            // The spectrum still shows what the gate silences.
            let bands = voice.0.lock().unwrap().spectrum.bands;
            let loudest = bands.into_iter().fold(f32::MIN, f32::max);
            assert!((loudest + 44.0).abs() < 2.0, "{loudest}");
            // Changes while the microphone is in use.
            change(
                voice,
                Settings {
                    gain: Some(-10.0),
                    ..OFF
                },
            );
            let (levels, _) = play(voice, 50, tone(-30.0));
            assert!((levels[40] + 40.0).abs() < 0.5, "{levels:?}");
        });
    }

    #[test]
    fn automatic_gain_evens_out_voices_without_clipping() {
        let loudest = |level: f32| {
            let settings = Settings {
                isolation: true,
                gate: Some(-50.0),
                gain: None,
                ..OFF
            };
            with(settings, |voice| {
                let (levels, peak) = play(voice, 2000, voice_like(level));
                assert!(peak < i16::MAX);
                levels[1700..].iter().copied().fold(f32::MIN, f32::max)
            })
        };
        // Made with the same signal, 12 dB apart.
        let (quiet, loud) = (loudest(-26.0), loudest(-14.0));
        eprintln!("quiet {quiet:.1} dBFS, loud {loud:.1} dBFS");
        assert!((quiet - loud).abs() < 2.0, "{quiet:.1} {loud:.1}");
    }

    #[test]
    fn automatic_gain_brings_a_quiet_voice_over_the_gate() {
        let settings = Settings {
            gate: Some(-30.0),
            gain: None,
            target: -18.0,
            ..OFF
        };
        with(settings, |voice| {
            let (levels, _) = play(voice, 800, tone(-36.0));
            assert!(levels[100] < -90.0, "{}", levels[100]);
            assert!((levels[799] + 18.0).abs() < 0.5, "{}", levels[799]);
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
    /// With `VFM_AUDIO_LEVELS` it takes as long as the recording, to watch the levels.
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
                if std::env::var_os("VFM_AUDIO_LEVELS").is_some() {
                    std::thread::sleep(
                        std::time::Duration::from_millis(10).saturating_sub(t.elapsed()),
                    );
                }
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
