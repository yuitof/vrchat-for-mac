//! How loud each pitch of the microphone's sound is, which the game window shows (ADR-0056).
//!
//! SPDX-License-Identifier: MIT

use crate::RATE;
use crate::levels::SILENCE;
use std::ffi::c_void;
use std::sync::OnceLock;

/// Bands of the same musical width between the two frequencies, lowest first.
/// Keep in step with app/AudioLevels.swift.
pub(super) const BANDS: usize = 40;
const LOWEST: f32 = 80.0;
const HIGHEST: f32 = 10_000.0;
/// Samples that are looked at together, 43 ms.
const LENGTH: usize = 2048;
/// In a period of 10 ms a band comes up by half of the way, and down by at most this, in dB.
const RISE: f32 = 0.5;
const FALL: f32 = 0.6;

const FORWARD: i32 = 1;

#[link(name = "Accelerate", kind = "framework")]
unsafe extern "C" {
    fn vDSP_DFT_zop_CreateSetup(
        previous: *const c_void,
        length: usize,
        direction: i32,
    ) -> *mut c_void;
    fn vDSP_DFT_Execute(
        setup: *const c_void,
        real: *const f32,
        imaginary: *const f32,
        real_out: *mut f32,
        imaginary_out: *mut f32,
    );
}

/// What all transforms share.
struct Plan {
    setup: *mut c_void,
    window: [f32; LENGTH],
}

// SAFETY: the setup is never changed or freed, and Accelerate only reads it.
unsafe impl Send for Plan {}
unsafe impl Sync for Plan {}

fn plan() -> Option<&'static Plan> {
    static PLAN: OnceLock<Plan> = OnceLock::new();
    let plan = PLAN.get_or_init(|| Plan {
        // SAFETY: 2048 is a length that it takes. A failure gives null.
        setup: unsafe { vDSP_DFT_zop_CreateSetup(std::ptr::null(), LENGTH, FORWARD) },
        window: std::array::from_fn(|n| {
            0.5 - 0.5 * (std::f32::consts::TAU * n as f32 / LENGTH as f32).cos()
        }),
    });
    (!plan.setup.is_null()).then_some(plan)
}

/// Makes what all transforms share, which must not wait until a queue's thread needs it.
pub(super) fn prepare() {
    plan();
}

/// Where a band starts, in bins of the transform.
fn edge(band: f32) -> f32 {
    LOWEST * (HIGHEST / LOWEST).powf(band / BANDS as f32) * LENGTH as f32 / RATE as f32
}

/// Follows one microphone.
pub(super) struct Spectrum {
    /// The last samples, oldest first.
    samples: [f32; LENGTH],
    /// In dBFS.
    pub(super) bands: [f32; BANDS],
}

impl Default for Spectrum {
    fn default() -> Self {
        Self {
            samples: [0.0; LENGTH],
            bands: [SILENCE; BANDS],
        }
    }
}

impl Spectrum {
    /// Takes one more period, which is shorter than `LENGTH`.
    pub(super) fn follow(&mut self, period: &[f32]) {
        let Some(plan) = plan() else { return };
        self.samples.copy_within(period.len().., 0);
        self.samples[LENGTH - period.len()..].copy_from_slice(period);

        let real: [f32; LENGTH] = std::array::from_fn(|n| self.samples[n] * plan.window[n]);
        let imaginary = [0.0; LENGTH];
        let (mut real_out, mut imaginary_out) = ([0.0; LENGTH], [0.0; LENGTH]);
        // SAFETY: the setup is for LENGTH values, which all four have.
        unsafe {
            vDSP_DFT_Execute(
                plan.setup,
                real.as_ptr(),
                imaginary.as_ptr(),
                real_out.as_mut_ptr(),
                imaginary_out.as_mut_ptr(),
            );
        }
        // Scaled so that a sine has its RMS level.
        let scale = 8.0 / (LENGTH * LENGTH) as f32;
        let power = |bin: usize| (real_out[bin].powi(2) + imaginary_out[bin].powi(2)) * scale;
        for (n, band) in self.bands.iter_mut().enumerate() {
            let (start, end) = (edge(n as f32), edge(n as f32 + 1.0));
            // The low bands are narrower than a bin.
            let middle = edge(n as f32 + 0.5);
            let part = middle.fract();
            let between = power(middle as usize) * (1.0 - part) + power(middle as usize + 1) * part;
            let loudest = (start.ceil() as usize..=end as usize)
                .map(power)
                .fold(between, f32::max);
            let level = (10.0 * loudest.log10()).max(SILENCE);
            *band += ((level - *band) * RISE).max(-FALL);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::PERIOD_FRAMES;

    /// Follows a second of a sine with an RMS level of -20 dBFS.
    fn hear(spectrum: &mut Spectrum, frequency: f32) {
        let samples: Vec<f32> = (0..RATE as usize)
            .map(|n| {
                let turns = f64::from(frequency) * n as f64 / f64::from(RATE);
                0.1 * std::f32::consts::SQRT_2
                    * (turns.fract() as f32 * std::f32::consts::TAU).sin()
            })
            .collect();
        samples
            .chunks(PERIOD_FRAMES)
            .for_each(|period| spectrum.follow(period));
    }

    #[test]
    fn each_pitch_has_its_place_and_level() {
        let place =
            |frequency: f32| (frequency / LOWEST).ln() / (HIGHEST / LOWEST).ln() * BANDS as f32;
        for frequency in [150.0, 440.0, 1000.0, 3000.0, 9000.0] {
            let mut spectrum = Spectrum::default();
            hear(&mut spectrum, frequency);
            let bands = spectrum.bands;
            let loudest = (0..BANDS)
                .max_by(|&a, &b| bands[a].total_cmp(&bands[b]))
                .unwrap();
            assert!(
                (loudest as f32 + 0.5 - place(frequency)).abs() <= 1.0,
                "{frequency} Hz is in band {loudest}"
            );
            assert!((bands[loudest] + 20.0).abs() < 1.6, "{}", bands[loudest]);
            // An octave away there is next to nothing.
            for (n, level) in bands.iter().enumerate() {
                let distance = (n as f32 + 0.5 - place(frequency)).abs();
                assert!(
                    distance < 8.0 || *level < -60.0,
                    "{frequency} Hz, band {n}: {level}"
                );
            }
        }
    }

    #[test]
    fn it_falls_to_silence_and_changes_with_the_sound() {
        let mut spectrum = Spectrum::default();
        hear(&mut spectrum, 440.0);
        let before = spectrum.bands;
        for _ in 0..20 {
            spectrum.follow(&[0.0; PERIOD_FRAMES]);
        }
        assert!(
            spectrum
                .bands
                .iter()
                .zip(before)
                .all(|(now, old)| *now > old - 12.1)
        );
        for _ in 0..200 {
            spectrum.follow(&[0.0; PERIOD_FRAMES]);
        }
        assert!(spectrum.bands.iter().all(|&level| level < -100.0));
    }
}
