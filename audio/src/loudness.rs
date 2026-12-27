//! The microphone's automatic gain (ADR-0055): how loud the voice is, and what brings it to
//! the same loudness for everyone. Apple's limiter applies the gain (see `voice`).
//!
//! SPDX-License-Identifier: MIT

/// As far as the slider for a fixed gain goes. More would bring up what is not the voice.
const MOST: f32 = 20.0;
/// As far as Apple's limiter goes, so that a low target is reached.
const LEAST: f32 = -40.0;
/// Quieter sound is not taken for a voice. The noise gate's level does not matter here: it is for
/// the sound after the gain, so a voice that the gate silences must still be able to come up.
const FLOOR: f32 = -50.0;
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

/// The highest that the gain brings the voice's peaks, in dBFS. The limiter takes off what is over
/// -1. A little of that is not heard, but much more sounds overdriven, whatever the target.
const PEAKS: f32 = 2.0;
/// How fast the highest peak is forgotten, in dB in a period of a voice: 1 dB in a second.
const PEAK_FALL: f32 = 0.01;

/// Follows one microphone. Between words and while nobody speaks, the gain stays as it is.
#[derive(Default)]
pub(super) struct Loudness {
    /// The voice's average power, and the periods in it up to `MEMORY`.
    power: f32,
    periods: f32,
    /// The voice's highest recent peak, in dBFS.
    peak: f32,
    gain: f32,
}

impl Loudness {
    /// The gain in dB for a period with this level and peak in dBFS, before the gain. TARGET is
    /// what the louder parts of the voice are brought to, in dBFS, as far as its peaks, which are
    /// about 15 dB higher, leave room.
    pub(super) fn follow(&mut self, level: f32, peak: f32, target: f32) -> f32 {
        if level <= FLOOR {
            return self.gain;
        }
        if self.periods > 0.0 && level < 10.0 * self.power.log10() - RANGE {
            self.power *= 10f32.powf(-FALL / 10.0);
        } else {
            self.peak = if self.periods > 0.0 {
                peak.max(self.peak - PEAK_FALL)
            } else {
                peak
            };
            self.periods = (self.periods + 1.0).min(MEMORY);
            self.power += (10f32.powf(level / 10.0) - self.power) / self.periods;
        }
        let wanted = (target - 10.0 * self.power.log10())
            .min(PEAKS - self.peak)
            .clamp(LEAST, MOST);
        self.gain += (wanted - self.gain).clamp(-FALL_STEP, RISE_STEP);
        self.gain
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TARGET: f32 = -18.0;

    /// The gain after so many seconds of a sound.
    fn after(loudness: &mut Loudness, seconds: usize, level: f32) -> f32 {
        (0..seconds * 100)
            .map(|_| loudness.follow(level, level + 12.0, TARGET))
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
    fn another_target_moves_the_same_voice() {
        let mut loudness = Loudness::default();
        after(&mut loudness, 8, -24.0);
        for target in [-30.0, -12.0, -60.0] {
            let gain = (0..800)
                .map(|_| loudness.follow(-24.0, -12.0, target))
                .last()
                .unwrap();
            assert!((gain - 24.0 - target).abs() < 0.1, "{target} {gain}");
        }
    }

    #[test]
    fn a_high_target_leaves_the_peaks_room() {
        let mut loudness = Loudness::default();
        let gain = (0..1500)
            .map(|_| loudness.follow(-23.0, -8.0, 0.0))
            .last()
            .unwrap();
        assert!((gain - 8.0 - PEAKS).abs() < 0.1, "{gain}");
    }

    #[test]
    fn the_gain_moves_slowly_and_only_with_a_voice() {
        let mut loudness = Loudness::default();
        let mut last = 0.0;
        for n in 0..2000 {
            let level = if n < 1000 { -30.0 } else { -10.0 };
            let gain = loudness.follow(level, level + 9.0, TARGET);
            let step = gain - last;
            assert!(step > -FALL_STEP - 1e-4 && step < RISE_STEP + 1e-4, "{n}");
            last = gain;
        }
        // Silence, quiet noise and a few key presses leave it.
        assert_eq!(after(&mut loudness, 60, -120.0), last);
        assert_eq!(loudness.follow(-55.0, -40.0, TARGET), last);
        let mut clicks = Loudness::default();
        for _ in 0..5 {
            after(&mut clicks, 1, -120.0);
            clicks.follow(-45.0, -20.0, TARGET);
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
