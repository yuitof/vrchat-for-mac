//! The microphone's levels as it is used, which Settings shows beside its slider (ADR-0052).
//!
//! The launcher creates the file named by `VFM_AUDIO_LEVELS`, with zeros. This process maps
//! it and writes; the launcher and the game window's sidebar only read (app/AudioLevels.swift).
//! It holds a `Page`, and no sound.
//!
//! SPDX-License-Identifier: MIT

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
#[derive(Default)]
struct Page {
    /// What the gate compares with its level.
    input: AtomicU32,
    /// What the guest gets.
    output: AtomicU32,
    time: AtomicU64,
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

/// One microphone's levels, in dBFS.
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
    pub(super) fn update(&mut self, input: f32, output: f32) {
        self.input = input.max(self.input - FALL_PER_PERIOD);
        self.output = output.max(self.output - FALL_PER_PERIOD);
        if let Some(page) = page() {
            self.write(page);
        }
    }

    fn write(&self, page: &Page) {
        page.input.store(self.input.to_bits(), Ordering::Relaxed);
        page.output.store(self.output.to_bits(), Ordering::Relaxed);
        // SAFETY: only reads a clock.
        let now = unsafe { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) };
        page.time.store(now, Ordering::Release);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;

    #[test]
    fn levels_rise_at_once_fall_slowly_and_reach_the_file() {
        let path = std::env::temp_dir().join(format!("vfm-levels-{}", std::process::id()));
        std::fs::write(&path, [0; 8]).unwrap();
        assert!(open(&path).is_none(), "a short file");
        std::fs::write(&path, [0; 16]).unwrap();
        let page = open(&path).expect("page");

        let mut levels = Levels::default();
        levels.update(-20.0, -10.0);
        for _ in 0..10 {
            levels.update(SILENCE, SILENCE);
        }
        assert!((levels.input + 23.0).abs() < 0.01 && (levels.output + 13.0).abs() < 0.01);
        levels.update(-5.0, SILENCE);
        levels.write(page);

        let mut bytes = Vec::new();
        File::open(&path).unwrap().read_to_end(&mut bytes).unwrap();
        std::fs::remove_file(&path).unwrap();
        let level = |i: usize| f32::from_le_bytes(bytes[i..i + 4].try_into().unwrap());
        assert_eq!(level(0), -5.0);
        assert!((level(4) + 13.3).abs() < 0.01);
        let time = u64::from_le_bytes(bytes[8..16].try_into().unwrap());
        let now = unsafe { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) };
        assert!((time..time + 1_000_000_000).contains(&now), "{time} {now}");
    }
}
