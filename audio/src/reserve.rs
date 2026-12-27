//! The microphone's sound between Core Audio, which delivers it in periods that can be late or
//! early, and the guest, which takes several periods at once for each quantum of its graph.
//!
//! A reserve absorbs that. The two clocks can also differ, when the microphone and the output
//! that paces the guest are different devices, so the reserve slowly runs empty or full. It is
//! then made longer or shorter by about 10 ms where the sound resembles itself, with a
//! crossfade, instead of adding silence or leaving sound out.
//!
//! SPDX-License-Identifier: MIT

use crate::PERIOD_FRAMES;
use std::collections::VecDeque;

/// Periods to hold before the guest gets the first one.
const START: usize = 4;
/// More than this only collects while the guest does not take any. The oldest are left out.
const MOST: usize = 12;
/// Periods the guest takes, about a second, after which the reserve is judged by its least.
const WINDOW: usize = 100;
/// What the least should be, in periods: it grows each time the reserve runs dry, and shrinks
/// after three minutes without that.
const SPARE: std::ops::RangeInclusive<usize> = 1..=4;
const CALM_WINDOWS: usize = 180;
/// The crossfade, and how much sound one correction adds or removes: it covers a pitch period
/// of any voice.
const FADE: usize = PERIOD_FRAMES / 2;
const SHIFTS: std::ops::RangeInclusive<usize> = PERIOD_FRAMES / 2..=PERIOD_FRAMES * 3 / 2;
const SPLICE: usize = *SHIFTS.end() + FADE;

pub(super) struct Reserve {
    samples: VecDeque<i16>,
    /// Fills up before the first period, and again after it ran dry.
    filling: bool,
    spare: usize,
    /// The least that was left after a period was taken in this window, and its periods so far.
    low: usize,
    taken: usize,
    calm: usize,
    /// Samples left out because the guest did not take them, and silence it got instead of sound.
    pub dropped: u32,
    pub padded: u32,
}

impl Default for Reserve {
    fn default() -> Self {
        Self {
            samples: VecDeque::with_capacity((MOST + 2) * PERIOD_FRAMES),
            filling: true,
            spare: *SPARE.start(),
            low: usize::MAX,
            taken: 0,
            calm: 0,
            dropped: 0,
            padded: 0,
        }
    }
}

impl Reserve {
    /// Adds what the microphone captured: signed 16-bit PCM.
    pub(super) fn push(&mut self, captured: &[u8]) {
        let captured = captured.as_chunks::<2>().0;
        self.samples
            .extend(captured.iter().map(|b| i16::from_le_bytes(*b)));
        let excess = self.samples.len().saturating_sub(MOST * PERIOD_FRAMES);
        if excess > 0 {
            self.samples.drain(..excess);
            self.dropped += excess as u32;
        }
    }

    /// Whether the guest can have a period now.
    pub(super) fn ready(&self) -> bool {
        let needed = if self.filling { START } else { 1 };
        self.samples.len() >= needed * PERIOD_FRAMES
    }

    /// Takes a period, or silence if there is none.
    pub(super) fn take(&mut self, period: &mut [u8; PERIOD_FRAMES * 2]) {
        let wanted = period.as_chunks_mut::<2>().0;
        if !self.ready() {
            // The microphone is late by more than the reserve, or only starts. What there is
            // waits until the reserve is full again.
            if !self.filling {
                self.filling = true;
                self.spare = (self.spare + 1).min(*SPARE.end());
                (self.low, self.taken, self.calm) = (usize::MAX, 0, 0);
            }
            self.padded += wanted.len() as u32;
            wanted.fill([0; 2]);
            return;
        }
        self.filling = false;
        self.correct();
        for (bytes, sample) in wanted.iter_mut().zip(self.samples.drain(..PERIOD_FRAMES)) {
            *bytes = sample.to_le_bytes();
        }
        self.low = self.low.min(self.samples.len());
        self.taken += 1;
    }

    /// Keeps the least within a window near `spare`. Waits for enough sound to do it.
    fn correct(&mut self) {
        if self.taken < WINDOW || self.samples.len() < SPLICE {
            return;
        }
        let spare = self.spare * PERIOD_FRAMES;
        if self.low < spare / 2 {
            self.lengthen();
        } else if self.low > spare + 2 * PERIOD_FRAMES {
            self.shorten();
        }
        self.calm += 1;
        if self.calm >= CALM_WINDOWS {
            self.spare = (self.spare - 1).max(*SPARE.start());
            self.calm = 0;
        }
        (self.low, self.taken) = (usize::MAX, 0);
    }

    /// The shift at which the sound most resembles what is next: a multiple of a voice's pitch
    /// period.
    fn shift(&mut self) -> usize {
        let sound = &self.samples.make_contiguous()[..SPLICE];
        let next = &sound[..FADE];
        let likeness = |shift: usize| {
            let (mut both, mut power) = (0.0f32, 1.0f32);
            for (a, b) in next.iter().zip(&sound[shift..]) {
                let (a, b) = (f32::from(*a), f32::from(*b));
                both += a * b;
                power += b * b;
            }
            both / power.sqrt()
        };
        SHIFTS
            .map(|shift| (likeness(shift), shift))
            .max_by(|a, b| a.0.total_cmp(&b.0))
            .map_or(*SHIFTS.start(), |(_, shift)| shift)
    }

    /// Fades from what is next to what comes a shift later, and leaves out what is between.
    fn shorten(&mut self) {
        let shift = self.shift();
        for n in 0..FADE {
            self.samples[shift + n] = fade(self.samples[n], self.samples[shift + n], n);
        }
        self.samples.drain(..shift);
    }

    /// Plays up to a shift later, fades back to what is next, and plays it again.
    fn lengthen(&mut self) {
        let shift = self.shift();
        let once: Vec<i16> = self.samples.range(..shift + FADE).copied().collect();
        for n in 0..FADE {
            self.samples[n] = fade(once[shift + n], once[n], n);
        }
        for sample in once[..shift].iter().rev() {
            self.samples.push_front(*sample);
        }
    }
}

fn fade(from: i16, to: i16, n: usize) -> i16 {
    let to_share = (n as f32 + 0.5) / FADE as f32;
    (f32::from(from) * (1.0 - to_share) + f32::from(to) * to_share) as i16
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::RATE;

    /// A microphone and a guest in simulated time.
    struct Run {
        /// How much faster the microphone's clock is than the guest's.
        drift: f64,
        /// The most that a period from the microphone is late, in samples.
        late: u32,
        seconds: usize,
    }

    /// What the guest records of a 200 Hz tone, and the reserve afterwards.
    fn record(run: Run) -> (Vec<f32>, Reserve) {
        const QUANTUM: usize = 1024;
        let mut reserve = Reserve::default();
        let (mut held, mut heard) = (VecDeque::new(), Vec::new());
        let mut seed = 1u32;
        let mut random = || {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            seed >> 16
        };
        let mut captured = 0;
        let due =
            |n: usize, late: u32| (n * PERIOD_FRAMES) as f64 / (1.0 + run.drift) + f64::from(late);
        let mut next = due(1, 0);
        // The guest looks every 2 ms and asks for one period at a time (guest/audio/vfm-audio.c).
        for now in (0..run.seconds * RATE as usize).step_by(96) {
            while next <= now as f64 {
                let period: Vec<u8> = (0..PERIOD_FRAMES)
                    .map(|n| (captured * PERIOD_FRAMES + n) as f64 / f64::from(RATE))
                    .flat_map(|t| {
                        let tone = (t * 200.0 * std::f64::consts::TAU).sin() * 8000.0;
                        (tone as i16).to_le_bytes()
                    })
                    .collect();
                reserve.push(&period);
                captured += 1;
                next = due(captured + 1, random() % (run.late + 1)).max(next);
            }
            if now / QUANTUM != now.saturating_sub(96) / QUANTUM {
                for _ in 0..QUANTUM {
                    heard.push(held.pop_front().unwrap_or(0.0));
                }
            }
            if held.len() < 3 * PERIOD_FRAMES && reserve.ready() {
                let mut period = [0; PERIOD_FRAMES * 2];
                reserve.take(&mut period);
                let samples = period.as_chunks::<2>().0;
                held.extend(samples.iter().map(|b| f32::from(i16::from_le_bytes(*b))));
            }
        }
        (heard, reserve)
    }

    /// The largest step between two samples. The tone's own is 209.
    fn roughest(sound: &[f32]) -> f32 {
        sound
            .windows(2)
            .map(|w| (w[1] - w[0]).abs())
            .fold(0.0, f32::max)
    }

    #[test]
    fn late_periods_and_clocks_that_differ_leave_no_gaps() {
        for (drift, late) in [(0.0, 0), (0.0, 480), (3e-4, 240), (-3e-4, 240)] {
            let (sound, reserve) = record(Run {
                drift,
                late,
                seconds: 300,
            });
            // Without the start.
            let sound = &sound[RATE as usize / 2..];
            let step = roughest(sound);
            assert!(step < 260.0, "drift {drift}, late {late}: a step of {step}");
            assert_eq!((reserve.dropped, reserve.padded), (0, 0), "{drift} {late}");
            assert!(reserve.samples.len() <= 7 * PERIOD_FRAMES, "{drift} {late}");
        }
    }

    #[test]
    fn a_guest_that_stops_taking_gets_the_newest_sound() {
        let mut reserve = Reserve::default();
        for n in 0..50i16 {
            reserve.push(&[n.to_le_bytes(); PERIOD_FRAMES].concat());
        }
        assert_eq!(reserve.samples.len(), MOST * PERIOD_FRAMES);
        assert_eq!(reserve.samples.back(), Some(&49));
        assert_eq!(reserve.dropped as usize, (50 - MOST) * PERIOD_FRAMES);
    }

    #[test]
    fn a_microphone_that_stops_gives_silence_and_then_fills_up_again() {
        let mut reserve = Reserve::default();
        let mut period = [1; PERIOD_FRAMES * 2];
        reserve.take(&mut period);
        assert_eq!(period, [0; PERIOD_FRAMES * 2]);
        assert_eq!(reserve.padded as usize, PERIOD_FRAMES);
        reserve.push(&[5; PERIOD_FRAMES * 2 * (START - 1)]);
        assert!(!reserve.ready());
        reserve.push(&[5; PERIOD_FRAMES * 2]);
        assert!(reserve.ready());
    }
}
