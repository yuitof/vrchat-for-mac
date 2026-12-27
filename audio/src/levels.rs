//! The microphone's and the game's levels as they are used, which their sliders show (ADR-0053),
//! and the microphone's spectrum (ADR-0056).
//!
//! The launcher creates the file named by `VFM_AUDIO_LEVELS`, with zeros. This process maps
//! it and writes; the launcher and the game window's sidebar only read (app/AudioLevels.swift).
//! It holds a `Page`, and no samples.
//!
//! SPDX-License-Identifier: MIT

use crate::spectrum::BANDS;
use std::ffi::c_void;
use std::fs::{File, OpenOptions};
use std::os::fd::AsRawFd;
use std::path::Path;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};

/// Below what 16-bit samples can hold.
pub(super) const SILENCE: f32 = -120.0;
/// A level rises at once and falls by 30 dB in a second, so that it can be read.
const FALL_PER_PERIOD: f32 = 0.3;

/// dBFS as the bits of an `f32`, and when they were written, in ns of `CLOCK_UPTIME_RAW`.
#[repr(C)]
struct Meter {
    /// For the microphone, what the gate compares with its level.
    input: AtomicU32,
    /// What the guest gets from the microphone, or the Mac from the game.
    output: AtomicU32,
    time: AtomicU64,
}

#[repr(C)]
struct Page {
    microphone: Meter,
    game: Meter,
    /// Of the microphone's sound before the gate, as dBFS. Written with that meter.
    spectrum: [AtomicU32; BANDS],
}

#[derive(Clone, Copy)]
pub(super) enum Source {
    Microphone,
    Game,
}

const CLOCK_UPTIME_RAW: u32 = 8;
const PROT_READ_WRITE: i32 = 3;
const MAP_SHARED: i32 = 1;

unsafe extern "C" {
    fn clock_gettime_nsec_np(clock: u32) -> u64;
    fn mmap(
        address: *mut c_void,
        length: usize,
        protection: i32,
        flags: i32,
        file: i32,
        offset: i64,
    ) -> *mut c_void;
}

/// Maps the page for as long as the process runs.
fn map(file: &File) -> Option<&'static Page> {
    if file.metadata().ok()?.len() < size_of::<Page>() as u64 {
        return None;
    }
    // SAFETY: a new shared mapping of a file that is large enough. It is never unmapped, and
    // is only accessed through atomics.
    unsafe {
        let page = mmap(
            std::ptr::null_mut(),
            size_of::<Page>(),
            PROT_READ_WRITE,
            MAP_SHARED,
            file.as_raw_fd(),
            0,
        );
        (page as isize != -1).then(|| &*page.cast::<Page>())
    }
}

fn open(path: &Path) -> Option<&'static Page> {
    let page = OpenOptions::new()
        .read(true)
        .write(true)
        .open(path)
        .ok()
        .and_then(|file| map(&file));
    if page.is_none() {
        eprintln!("vfm-audio: cannot share the microphone's levels");
    }
    page
}

fn page() -> Option<&'static Page> {
    static PAGE: OnceLock<Option<&Page>> = OnceLock::new();
    *PAGE.get_or_init(|| open(std::env::var_os("VFM_AUDIO_LEVELS")?.as_ref()))
}

/// Opens the file, which must not wait until a queue's thread needs it.
pub(super) fn prepare() {
    page();
}

/// Shares the microphone's spectrum, before its levels.
pub(super) fn show(spectrum: &[f32; BANDS]) {
    if let Some(page) = page() {
        write_spectrum(spectrum, page);
    }
}

fn write_spectrum(spectrum: &[f32; BANDS], page: &Page) {
    for (shared, level) in page.spectrum.iter().zip(spectrum) {
        shared.store(level.to_bits(), Ordering::Relaxed);
    }
}

/// RMS level relative to full scale.
pub(super) fn level_db(samples: &[f32]) -> f32 {
    let power = samples.iter().map(|s| s * s).sum::<f32>() / samples.len().max(1) as f32;
    (10.0 * power.log10()).max(SILENCE)
}

/// The highest sample relative to full scale.
pub(super) fn peak_db(samples: &[f32]) -> f32 {
    let peak = samples.iter().fold(0.0f32, |peak, s| peak.max(s.abs()));
    (20.0 * peak.log10()).max(SILENCE)
}

/// One microphone's or output's levels, in dBFS.
pub(super) struct Levels {
    input: f32,
    output: f32,
}

impl Default for Levels {
    fn default() -> Self {
        Self {
            input: SILENCE,
            output: SILENCE,
        }
    }
}

impl Levels {
    /// Takes the levels of one more period.
    pub(super) fn update(&mut self, source: Source, input: f32, output: f32) {
        self.input = input.max(self.input - FALL_PER_PERIOD);
        self.output = output.max(self.output - FALL_PER_PERIOD);
        if let Some(page) = page() {
            self.write(source, page);
        }
    }

    fn write(&self, source: Source, page: &Page) {
        let meter = match source {
            Source::Microphone => &page.microphone,
            Source::Game => &page.game,
        };
        meter.input.store(self.input.to_bits(), Ordering::Relaxed);
        meter.output.store(self.output.to_bits(), Ordering::Relaxed);
        // SAFETY: only reads a clock.
        let now = unsafe { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) };
        meter.time.store(now, Ordering::Release);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;

    #[test]
    fn levels_rise_at_once_fall_slowly_and_reach_the_file() {
        let path = std::env::temp_dir().join(format!("vfm-levels-{}", std::process::id()));
        std::fs::write(&path, [0; size_of::<Page>() - 1]).unwrap();
        assert!(open(&path).is_none(), "a short file");
        std::fs::write(&path, [0; size_of::<Page>()]).unwrap();
        let page = open(&path).expect("page");

        let mut levels = Levels::default();
        levels.update(Source::Game, -20.0, -10.0);
        for _ in 0..10 {
            levels.update(Source::Game, SILENCE, SILENCE);
        }
        assert!((levels.input + 23.0).abs() < 0.01 && (levels.output + 13.0).abs() < 0.01);
        levels.update(Source::Game, -5.0, SILENCE);
        levels.write(Source::Game, page);
        write_spectrum(&std::array::from_fn(|n| -(n as f32)), page);

        let mut bytes = Vec::new();
        File::open(&path).unwrap().read_to_end(&mut bytes).unwrap();
        std::fs::remove_file(&path).unwrap();
        let level = |i: usize| f32::from_le_bytes(bytes[i..i + 4].try_into().unwrap());
        assert_eq!(bytes[..16], [0; 16], "the microphone's");
        assert_eq!((bytes.len(), level(32), level(188)), (192, 0.0, -39.0));
        assert_eq!(level(16), -5.0);
        assert!((level(20) + 13.3).abs() < 0.01);
        let time = u64::from_le_bytes(bytes[24..32].try_into().unwrap());
        let now = unsafe { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) };
        assert!((time..time + 1_000_000_000).contains(&now), "{time} {now}");
    }
}
