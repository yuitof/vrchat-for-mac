//! The microphone's automatic gain (ADR-0055): how loud the voice is, and what brings it to
//! the same loudness for everyone. Apple's limiter applies the gain (see `voice`).
//!
//! SPDX-License-Identifier: MIT

/// What the louder parts of a voice are brought to, in dBFS. Its peaks are about 15 dB higher.
const TARGET: f32 = -18.0;
/// As far as a fixed gain goes. More would bring up what is not the voice.
const MOST: f32 = 20.0;
/// Quieter sound is not taken for a voice.
const FLOOR: f32 = -50.0;
/// The same after voice isolation, which leaves little else. A quiet voice at a Mac's own
/// microphone is mostly under the other one.
const ISOLATED_FLOOR: f32 = -70.0;
/// Sound further below the voice, such as people farther away, does not count as the voice.
const RANGE: f32 = 10.0;
/// Unless there is only that for long: the level comes down by this in each period, 0.1 dB
/// in a second.
const FALL: f32 = 0.001;
/// Periods of a voice that the level is an average of, about three seconds.
const MEMORY: f32 = 300.0;
/// Changes in one period, slow enough not to be heard: 3 dB in a second up, 12 down.
const RISE_STEP: f32 = 0.03;
const FALL_STEP: f32 = 0.12;

/// Below what 16-bit samples can hold, in dBFS.
const SILENCE: f32 = -120.0;

/// RMS level relative to full scale.
pub(super) fn level_db(samples: &[f32]) -> f32 {
    let power = samples.iter().map(|s| s * s).sum::<f32>() / samples.len().max(1) as f32;
    (10.0 * power.log10()).max(SILENCE)
}

/// Follows one microphone. Between words and while nobody speaks, the gain stays as it is.
#[derive(Default)]
pub(super) struct Loudness {
    /// The voice's average power, and the periods in it up to `MEMORY`.
    power: f32,
    periods: f32,
    gain: f32,
}

impl Loudness {
    /// The gain in dB for a period with this level in dBFS, before the gain. ISOLATED is
    /// whether voice isolation has removed other sound from it.
    pub(super) fn follow(&mut self, level: f32, isolated: bool) -> f32 {
        if level <= if isolated { ISOLATED_FLOOR } else { FLOOR } {
            return self.gain;
        }
        if self.periods > 0.0 && level < 10.0 * self.power.log10() - RANGE {
            self.power *= 10f32.powf(-FALL / 10.0);
        } else {
            self.periods = (self.periods + 1.0).min(MEMORY);
            self.power += (10f32.powf(level / 10.0) - self.power) / self.periods;
        }
        let wanted = (TARGET - 10.0 * self.power.log10()).clamp(-MOST, MOST);
        self.gain += (wanted - self.gain).clamp(-FALL_STEP, RISE_STEP);
        self.gain
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The gain after so many seconds of a sound.
    fn after(loudness: &mut Loudness, seconds: usize, level: f32) -> f32 {
        (0..seconds * 100)
            .map(|_| loudness.follow(level, false))
            .last()
            .unwrap()
    }

    #[test]
    fn quiet_and_loud_voices_get_the_same_loudness() {
        for level in [-36.0, -24.0, -18.0, -8.0] {
            let gain = after(&mut Loudness::default(), 8, level);
            assert!((level + gain - TARGET).abs() < 0.1, "{level} {gain}");
        }
        assert_eq!(after(&mut Loudness::default(), 10, -45.0), MOST);
    }

    #[test]
    fn a_quieter_voice_counts_after_isolation() {
        let gain = |level, isolated| {
            let mut loudness = Loudness::default();
            (0..1000)
                .map(|_| loudness.follow(level, isolated))
                .last()
                .unwrap()
        };
        assert_eq!((gain(-60.0, false), gain(-60.0, true)), (0.0, MOST));
        assert_eq!(gain(-75.0, true), 0.0);
    }

    #[test]
    fn the_gain_moves_slowly_and_only_with_a_voice() {
        let mut loudness = Loudness::default();
        let mut last = 0.0;
        for n in 0..2000 {
            let gain = loudness.follow(if n < 1000 { -30.0 } else { -10.0 }, false);
            let step = gain - last;
            assert!(step > -FALL_STEP - 1e-4 && step < RISE_STEP + 1e-4, "{n}");
            last = gain;
        }
        // Silence, quiet noise and a few key presses leave it.
        assert_eq!(after(&mut loudness, 60, -120.0), last);
        assert_eq!(loudness.follow(-55.0, false), last);
        let mut clicks = Loudness::default();
        for _ in 0..5 {
            after(&mut clicks, 1, -120.0);
            clicks.follow(-45.0, false);
        }
        assert!(clicks.gain < 0.2, "{}", clicks.gain);
    }

    #[test]
    fn someone_farther_away_does_not_turn_it_up() {
        let mut loudness = Loudness::default();
        let own = after(&mut loudness, 10, -20.0);
        let other = after(&mut loudness, 15, -34.0);
        assert!((own..own + 2.0).contains(&other), "{own} {other}");
        // Someone who moved away from the microphone for good is heard again.
        assert!(after(&mut loudness, 90, -34.0) > 14.0);
    }
}
