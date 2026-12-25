//! The game's volume on the Mac's outputs, with Apple's AUPeakLimiter (ADR-0050).
//!
//! It is applied to what the guest sent, before the echo canceller takes its reference, so
//! the reference has the level that the speaker plays. The Mac's own output volume and other
//! apps stay as they are.
//!
//! SPDX-License-Identifier: MIT

use crate::PERIOD_FRAMES;
use crate::levels::{self, Levels, Source, level_db};
use crate::settings;
use crate::units::{PEAK_LIMITER, PRE_GAIN, Samples, Unit, from_pcm, to_pcm};
use std::sync::{Mutex, PoisonError};

/// One output's volume. The limiter is created when the volume first differs from 0 dB, and
/// stays in use from then on, so that returning to 0 dB does not interrupt the sound.
#[derive(Default)]
pub(super) struct Volume(Mutex<State>);

#[derive(Default)]
struct State {
    limiter: Option<Unit>,
    /// What the limiter was last set to, in dB.
    volume: f32,
    levels: Levels,
    failed: bool,
}

impl Volume {
    /// Creates the limiter if the current volume needs it, off the queue's thread.
    pub(super) fn prepare(&self) {
        levels::prepare();
        let volume = settings::current().volume;
        let state = || self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let needed = {
            let state = state();
            volume != 0.0 && state.limiter.is_none() && !state.failed
        };
        if !needed {
            return;
        }
        let limiter = Unit::new(PEAK_LIMITER, 2, &[(PRE_GAIN, volume)]);
        let mut state = state();
        match limiter {
            Ok(unit) => (state.limiter, state.volume) = (Some(unit), volume),
            Err(status) => {
                state.failed = true;
                eprintln!("vfm-audio: cannot start the game volume (OSStatus {status})");
            }
        }
    }

    /// Applies the volume to interleaved stereo PCM in place, on the queue's thread.
    pub(super) fn process(&self, playback: &mut [u8]) {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let State {
            limiter,
            volume,
            levels,
            failed,
        } = &mut *state;
        let wanted = settings::current().volume;
        if let Some(limiter) = limiter
            && wanted != *volume
        {
            limiter.set(PRE_GAIN, wanted);
            *volume = wanted;
        }
        let level = |channels: &[Samples; 2], frames: usize| {
            level_db(&channels[0][..frames]).max(level_db(&channels[1][..frames]))
        };
        let mut channels = [[0.0; PERIOD_FRAMES]; 2];
        for period in playback.chunks_mut(PERIOD_FRAMES * 4) {
            let pcm = period.as_chunks_mut::<4>().0;
            for (n, [a, b, c, d]) in pcm.iter().enumerate() {
                channels[0][n] = from_pcm([*a, *b]);
                channels[1][n] = from_pcm([*c, *d]);
            }
            let input = level(&channels, pcm.len());
            if let Some(limiter) = limiter {
                let status = limiter.run(&mut channels, pcm.len());
                if status != 0 && !*failed {
                    *failed = true;
                    eprintln!("vfm-audio: the game volume failed (OSStatus {status})");
                }
                for (n, frame) in pcm.iter_mut().enumerate() {
                    let ([a, b], [c, d]) = (to_pcm(channels[0][n]), to_pcm(channels[1][n]));
                    *frame = [a, b, c, d];
                }
            }
            levels.update(Source::Game, input, level(&channels, pcm.len()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::settings::Settings;
    use crate::settings::tests::{OFF, change, with};

    /// Plays 200 ms of a 500 Hz sine, at `peak` on the left and half that on the right.
    /// Returns the peaks of the last 100 ms and the largest step between left samples.
    fn play(output: &Volume, peak: f32) -> (f32, f32, f32) {
        let (mut left, mut right, mut step, mut last) = (0f32, 0f32, 0f32, None);
        for period in 0..20 {
            let mut pcm: Vec<u8> = (0..PERIOD_FRAMES)
                .flat_map(|n| {
                    let sine = (n as f32 * std::f32::consts::TAU / 96.0).sin();
                    [to_pcm(peak * sine), to_pcm(peak / 2.0 * sine)].concat()
                })
                .collect();
            output.process(&mut pcm);
            for [a, b, c, d] in pcm.as_chunks::<4>().0 {
                let sample = from_pcm([*a, *b]);
                if period >= 10 {
                    left = left.max(sample.abs());
                    right = right.max(from_pcm([*c, *d]).abs());
                }
                step = step.max(last.map_or(0.0, |last: f32| (sample - last).abs()));
                last = Some(sample);
            }
        }
        (left, right, step)
    }

    fn close(a: f32, b: f32) -> bool {
        (20.0 * (a / b).log10()).abs() < 0.2
    }

    #[test]
    fn the_volume_scales_both_channels_and_follows_changes() {
        with(OFF, || {
            let output = Volume::default();
            let set = |volume| {
                change(Settings { volume, ..OFF });
                output.prepare();
            };
            set(0.0);
            assert!(output.0.lock().unwrap().limiter.is_none());
            let (left, right, _) = play(&output, 0.2);
            assert!(close(left, 0.2) && close(right, 0.1), "{left} {right}");
            set(-20.0);
            let (left, right, _) = play(&output, 0.2);
            assert!(close(left, 0.02) && close(right, 0.01), "{left} {right}");
            set(6.0);
            let (left, right, _) = play(&output, 0.2);
            assert!(close(left, 0.399) && close(right, 0.1995), "{left} {right}");
            // Back to 0 dB without a click: no step larger than the sine's own at +6 dB.
            set(0.0);
            let (left, right, step) = play(&output, 0.2);
            assert!(close(left, 0.2) && close(right, 0.1), "{left} {right}");
            assert!(step < 0.027, "{step}");
        });
    }

    #[test]
    fn a_boost_keeps_the_balance_and_does_not_clip() {
        let loud = Settings {
            volume: 20.0,
            ..OFF
        };
        with(loud, || {
            let output = Volume::default();
            output.prepare();
            let (left, right, _) = play(&output, 0.5);
            assert!(left > 0.8 && left < 0.99997, "{left}");
            assert!(close(left, right * 2.0), "{left} {right}");
        });
    }
}
