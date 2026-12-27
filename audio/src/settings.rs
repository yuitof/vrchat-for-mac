//! The launcher's audio settings: the game's volume and the microphone's processing.
//!
//! SPDX-License-Identifier: MIT

use std::fs::File;
use std::io::Read;
use std::path::Path;
use std::sync::{Mutex, PoisonError};

/// Of the gate's level. The launcher has the same ranges (app/AudioSettings.swift).
const LEVEL_RANGE: std::ops::RangeInclusive<f32> = -88.0..=0.0;
const GAIN_RANGE: std::ops::RangeInclusive<f32> = -20.0..=20.0;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Settings {
    /// The game's output, in dB.
    pub volume: f32,
    /// Removes what the game plays from the microphone.
    pub echo: bool,
    /// Keeps only voices from the microphone.
    pub isolation: bool,
    /// The level in dBFS, after the gain, below which the microphone is silent; `None` turns the
    /// gate off.
    pub gate: Option<f32>,
    /// The microphone's gain in dB; `None` follows the voice (see `loudness`).
    pub gain: Option<f32>,
}

/// Used until the launcher's file is read. Keep in step with app/AudioSettings.swift.
static SETTINGS: Mutex<Settings> = Mutex::new(Settings {
    volume: 0.0,
    echo: true,
    isolation: true,
    gate: Some(-50.0),
    gain: None,
});

pub(super) fn current() -> Settings {
    *SETTINGS.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Settings {
    /// Five lines: `volume DB`, `echo on|off`, `isolation on|off`, `gate DB|off` and
    /// `gain DB|auto`.
    /// `None` if any is missing or out of range.
    pub(super) fn parse(text: &str) -> Option<Self> {
        let (mut volume, mut echo, mut isolation) = (None, None, None);
        let (mut gate, mut gain) = (None, None);
        for line in text.lines() {
            match line.split_once(' ')? {
                ("volume", db) => volume = Some(db.parse().ok()?),
                ("echo", "on") => echo = Some(true),
                ("echo", "off") => echo = Some(false),
                ("isolation", "on") => isolation = Some(true),
                ("isolation", "off") => isolation = Some(false),
                ("gate", "off") => gate = Some(None),
                ("gate", db) => gate = Some(Some(db.parse().ok()?)),
                ("gain", "auto") => gain = Some(None),
                ("gain", db) => gain = Some(Some(db.parse().ok()?)),
                _ => return None,
            }
        }
        let settings = Self {
            volume: volume?,
            echo: echo?,
            isolation: isolation?,
            gate: gate?,
            gain: gain?,
        };
        (settings.gate.is_none_or(|db| LEVEL_RANGE.contains(&db))
            && settings.gain.is_none_or(|db| GAIN_RANGE.contains(&db))
            && GAIN_RANGE.contains(&settings.volume))
        .then_some(settings)
    }

    /// Whether the microphone's samples stay as they are after the echo canceller.
    pub(super) fn raw_microphone(&self) -> bool {
        !self.isolation && self.gate.is_none() && self.gain == Some(0.0)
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
        let state = |on| if on { "on" } else { "off" };
        let gate = new.gate.map_or("off".into(), |db| format!("{db} dB"));
        let gain = new.gain.map_or("automatic".into(), |db| format!("{db} dB"));
        eprintln!(
            "vfm-audio: game volume {} dB; microphone: echo suppression {}, voice isolation {}, noise gate {gate}, gain {gain}",
            new.volume,
            state(new.echo),
            state(new.isolation),
        );
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;

    pub const OFF: Settings = Settings {
        volume: 0.0,
        echo: false,
        isolation: false,
        gate: None,
        gain: Some(0.0),
    };

    /// The settings are global, so tests that change them take turns.
    pub fn with<T>(settings: Settings, test: impl FnOnce() -> T) -> T {
        static TURN: Mutex<()> = Mutex::new(());
        let _turn = TURN.lock().unwrap_or_else(PoisonError::into_inner);
        change(settings);
        test()
    }

    pub fn change(settings: Settings) {
        *SETTINGS.lock().unwrap() = settings;
    }

    #[test]
    fn settings_need_every_line_within_range() {
        assert_eq!(
            Settings::parse("volume -3\necho on\nisolation on\ngate -42\ngain 6\n"),
            Some(Settings {
                volume: -3.0,
                echo: true,
                isolation: true,
                gate: Some(-42.0),
                gain: Some(6.0),
            })
        );
        assert_eq!(
            Settings::parse("volume -3\necho off\nisolation off\ngate off\ngain 0"),
            Some(Settings {
                volume: -3.0,
                ..OFF
            })
        );
        assert_eq!(
            Settings::parse("volume 0\necho off\nisolation off\ngate off\ngain auto"),
            Some(Settings { gain: None, ..OFF })
        );
        for bad in [
            "",
            "echo on\nisolation on\ngate -42\ngain 6",
            "volume -3\nisolation on\ngate -42\ngain 6",
            "volume 21\necho on\nisolation on\ngate -42\ngain 6",
            "volume -3\necho on\nisolation on\ngate -42",
            "volume -3\necho on\nisolation on\ngate -42\ngain 60",
            "volume -3\necho on\nisolation on\ngate 1\ngain 6",
            "volume -3\necho on\nisolation on\ngate NaN\ngain 6",
            "volume -3\necho on\nisolation maybe\ngate off\ngain 6",
            "volume -3\necho on\nisolation on\ngate off\ngain off",
            "volume -3\necho 1\nisolation on\ngate off\ngain 6",
            "volume -3\necho on\nisolation on\ngate -42\ngain auto\ntarget -18",
        ] {
            assert_eq!(Settings::parse(bad), None, "{bad:?}");
        }
    }
}
