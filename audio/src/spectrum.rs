//! How loud each pitch of the microphone's sound is, which the game window shows (ADR-0056).
//!
//! SPDX-License-Identifier: MIT

use crate::RATE;
use crate::levels::SILENCE;
use std::ffi::c_void;
use std::sync::OnceLock;

/// Bands of the same musical width between the two frequencies, lowest first.
/// Keep in step with app/AudioLevels.swift.
pub(super) const BANDS: usize = 113;
const LOWEST: f32 = 80.0;
const HIGHEST: f32 = 10_000.0;
/// Samples that a transform looks at together: 43 ms, and 171 ms for the bars behind.
const LENGTHS: [usize; 2] = [2048, 8192];
/// In a period of 10 ms a band goes this part of the way. The window lets it fall more slowly.
const CHANGE: f32 = 0.5;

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

/// What all transforms of one length share.
struct Plan {
    setup: *mut c_void,
    window: Vec<f32>,
}

// SAFETY: the setup is never changed or freed, and Accelerate only reads it.
unsafe impl Send for Plan {}
unsafe impl Sync for Plan {}

impl Plan {
    fn new(length: usize) -> Self {
        let turn = std::f32::consts::TAU / length as f32;
        Self {
            // SAFETY: it takes both lengths. A failure gives null.
            setup: unsafe { vDSP_DFT_zop_CreateSetup(std::ptr::null(), length, FORWARD) },
            window: (0..length)
                .map(|n| 0.5 - 0.5 * (turn * n as f32).cos())
                .collect(),
        }
    }
}

fn plans() -> &'static [Plan; 2] {
    static PLANS: OnceLock<[Plan; 2]> = OnceLock::new();
    PLANS.get_or_init(|| LENGTHS.map(Plan::new))
}

/// Makes what all transforms share, which must not wait until a queue's thread needs it.
pub(super) fn prepare() {
    plans();
}

/// Follows one microphone, with both lengths.
pub(super) struct Spectrum([Transform; 2]);

impl Default for Spectrum {
    fn default() -> Self {
        Self(LENGTHS.map(Transform::new))
    }
}

impl Spectrum {
    /// Takes one more period, which is shorter than both lengths.
    pub(super) fn follow(&mut self, period: &[f32]) {
        for (transform, plan) in self.0.iter_mut().zip(plans()) {
            transform.follow(period, plan);
        }
    }

    /// In dBFS, of the short transform and of the long one.
    pub(super) fn bands(&self) -> [&[f32; BANDS]; 2] {
        self.0.each_ref().map(|transform| &transform.bands)
    }
}

struct Transform {
    /// The last samples, oldest first.
    samples: Vec<f32>,
    /// The input's real and imaginary part and the output's. The queue's thread allocates nothing.
    parts: [Vec<f32>; 4],
    bands: [f32; BANDS],
}

impl Transform {
    fn new(length: usize) -> Self {
        Self {
            samples: vec![0.0; length],
            parts: std::array::from_fn(|_| vec![0.0; length]),
            bands: [SILENCE; BANDS],
        }
    }

    fn follow(&mut self, period: &[f32], plan: &Plan) {
        if plan.setup.is_null() {
            return;
        }
        let length = self.samples.len();
        self.samples.copy_within(period.len().., 0);
        self.samples[length - period.len()..].copy_from_slice(period);

        let [real, imaginary, real_out, imaginary_out] = &mut self.parts;
        for (n, value) in real.iter_mut().enumerate() {
            *value = self.samples[n] * plan.window[n];
        }
        // SAFETY: the setup is for `length` values, which all four have.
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
        let scale = 8.0 / (length * length) as f32;
        let power = |bin: usize| (real_out[bin].powi(2) + imaginary_out[bin].powi(2)) * scale;
        // Where a band starts, in bins.
        let edge = |band: f32| {
            LOWEST * (HIGHEST / LOWEST).powf(band / BANDS as f32) * length as f32 / RATE as f32
        };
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
            *band += (level - *band) * CHANGE;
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
        let octave = place(2.0 * LOWEST);
        for frequency in [150.0, 440.0, 1000.0, 3000.0, 9000.0] {
            let mut spectrum = Spectrum::default();
            hear(&mut spectrum, frequency);
            for (bands, length) in spectrum.bands().into_iter().zip(LENGTHS) {
                // A low band is narrower than a bin, whose middle is then the loudest.
                let half_a_bin = 0.5 * RATE as f32 / length as f32;
                let near = 1.0 + place(frequency + half_a_bin) - place(frequency);
                let loudest = (0..BANDS)
                    .max_by(|&a, &b| bands[a].total_cmp(&bands[b]))
                    .unwrap();
                assert!(
                    (loudest as f32 + 0.5 - place(frequency)).abs() <= near,
                    "{frequency} Hz is in band {loudest}"
                );
                assert!((bands[loudest] + 20.0).abs() < 1.6, "{}", bands[loudest]);
                // An octave away there is next to nothing.
                for (n, level) in bands.iter().enumerate() {
                    let distance = (n as f32 + 0.5 - place(frequency)).abs();
                    assert!(
                        distance < octave || *level < -60.0,
                        "{frequency} Hz, band {n}: {level}"
                    );
                }
            }
        }
    }

    #[test]
    fn it_falls_to_silence_and_changes_with_the_sound() {
        let mut spectrum = Spectrum::default();
        hear(&mut spectrum, 440.0);
        let mut silence = |periods| {
            for _ in 0..periods {
                spectrum.follow(&[0.0; PERIOD_FRAMES]);
            }
            spectrum
                .bands()
                .map(|bands| bands.iter().copied().fold(SILENCE, f32::max))
        };
        // The last samples are gone after 5 periods, and after 18 from the long transform.
        let [short, long] = silence(15);
        assert!(short < -100.0 && long > -80.0, "{short} {long}");
        let [_, long] = silence(15);
        assert!(long < -100.0, "{long}");
    }
}
