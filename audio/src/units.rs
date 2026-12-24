//! Apple's effect audio units, run on one period at a time.
//!
//! SPDX-License-Identifier: MIT

use crate::{AudioStreamBasicDescription, LINEAR_PCM, PERIOD_FRAMES, RATE, check};
use std::ffi::c_void;
use std::ptr;

#[repr(C)]
struct AudioComponentDescription {
    kind: u32,
    subtype: u32,
    manufacturer: u32,
    flags: u32,
    flags_mask: u32,
}

#[repr(C)]
struct AudioTimeStamp {
    sample_time: f64,
    host_time: u64,
    rate_scalar: f64,
    word_clock_time: u64,
    smpte_time: [u64; 3],
    flags: u32,
    reserved: u32,
}

#[repr(C)]
struct AudioBuffer {
    channels: u32,
    bytes: u32,
    data: *mut c_void,
}

/// With one buffer per channel; a mono unit uses only the first.
#[repr(C)]
struct AudioBufferList {
    count: u32,
    buffers: [AudioBuffer; MAX_CHANNELS],
}

type AudioUnit = *mut c_void;
type RenderCallback = extern "C" fn(
    user: *mut c_void,
    flags: *mut u32,
    time: *const AudioTimeStamp,
    bus: u32,
    frames: u32,
    data: *mut AudioBufferList,
) -> i32;

#[repr(C)]
struct RenderCallbackStruct {
    callback: RenderCallback,
    user: *mut c_void,
}

#[link(name = "AudioToolbox", kind = "framework")]
unsafe extern "C" {
    fn AudioComponentFindNext(
        after: *mut c_void,
        description: *const AudioComponentDescription,
    ) -> *mut c_void;
    fn AudioComponentInstanceNew(component: *mut c_void, out: *mut AudioUnit) -> i32;
    fn AudioComponentInstanceDispose(unit: AudioUnit) -> i32;
    fn AudioUnitInitialize(unit: AudioUnit) -> i32;
    fn AudioUnitGetProperty(
        unit: AudioUnit,
        property: u32,
        scope: u32,
        element: u32,
        data: *mut c_void,
        bytes: *mut u32,
    ) -> i32;
    fn AudioUnitSetProperty(
        unit: AudioUnit,
        property: u32,
        scope: u32,
        element: u32,
        data: *const c_void,
        bytes: u32,
    ) -> i32;
    fn AudioUnitSetParameter(
        unit: AudioUnit,
        parameter: u32,
        scope: u32,
        element: u32,
        value: f32,
        offset: u32,
    ) -> i32;
    fn AudioUnitRender(
        unit: AudioUnit,
        flags: *mut u32,
        time: *const AudioTimeStamp,
        bus: u32,
        frames: u32,
        data: *mut AudioBufferList,
    ) -> i32;
}

// <AudioToolbox/AudioUnitProperties.h> and <AudioToolbox/AudioUnitParameters.h>
const STREAM_FORMAT: u32 = 8;
const LATENCY: u32 = 12;
const MAXIMUM_FRAMES_PER_SLICE: u32 = 14;
const SET_RENDER_CALLBACK: u32 = 23;
const GLOBAL: u32 = 0;
const INPUT: u32 = 1;
const OUTPUT: u32 = 2;
const FLOAT_PACKED_NON_INTERLEAVED: u32 = 1 | 1 << 3 | 1 << 5;
const SAMPLE_TIME_VALID: u32 = 1;

pub(super) const PEAK_LIMITER: &[u8; 4] = b"lmtr";
pub(super) const PRE_GAIN: u32 = 2;

const MAX_CHANNELS: usize = 2;

/// One period of one channel.
pub(super) type Samples = [f32; PERIOD_FRAMES];

/// One of Apple's effects at 48 kHz.
pub(super) struct Unit {
    unit: AudioUnit,
    /// Heap-allocated: the render callback reads it by address.
    input: *mut [Samples; MAX_CHANNELS],
    sample_time: f64,
    /// The unit's delay, in whole periods.
    pub delay: u32,
    /// Periods to keep silent: after a pause the unit first returns the audio it still holds.
    /// AudioUnitReset does not clear all of it from AUSoundIsolation.
    pub stale: u32,
}

// A unit may move between threads. Its owner uses it from one at a time.
unsafe impl Send for Unit {}

impl Drop for Unit {
    fn drop(&mut self) {
        // SAFETY: both were created in `new`; no render is in progress.
        unsafe {
            AudioComponentInstanceDispose(self.unit);
            drop(Box::from_raw(self.input));
        }
    }
}

extern "C" fn supply(
    user: *mut c_void,
    _flags: *mut u32,
    _time: *const AudioTimeStamp,
    _bus: u32,
    frames: u32,
    data: *mut AudioBufferList,
) -> i32 {
    let frames = (frames as usize).min(PERIOD_FRAMES);
    // SAFETY: called within `Unit::run`, which has filled the first `frames` of each channel's
    // input. The unit has as many buffers as channels. Each has room for as many samples, or
    // takes the input's address.
    unsafe {
        for channel in 0..((*data).count as usize).min(MAX_CHANNELS) {
            let input = user.cast::<Samples>().add(channel).cast::<f32>();
            let buffer = (&raw mut (*data).buffers)
                .cast::<AudioBuffer>()
                .add(channel);
            if (*buffer).data.is_null() {
                (*buffer).data = input.cast();
            } else {
                ptr::copy_nonoverlapping(input, (*buffer).data.cast(), frames);
            }
            (*buffer).bytes = (frames * size_of::<f32>()) as u32;
        }
    }
    0
}

impl Unit {
    pub(super) fn new(
        subtype: &[u8; 4],
        channels: usize,
        parameters: &[(u32, f32)],
    ) -> Result<Self, i32> {
        assert!((1..=MAX_CHANNELS).contains(&channels));
        let description = AudioComponentDescription {
            kind: u32::from_be_bytes(*b"aufx"),
            subtype: u32::from_be_bytes(*subtype),
            manufacturer: u32::from_be_bytes(*b"appl"),
            flags: 0,
            flags_mask: 0,
        };
        let format = AudioStreamBasicDescription {
            sample_rate: f64::from(RATE),
            format_id: LINEAR_PCM,
            format_flags: FLOAT_PACKED_NON_INTERLEAVED,
            bytes_per_packet: 4,
            frames_per_packet: 1,
            bytes_per_frame: 4,
            channels_per_frame: channels as u32,
            bits_per_channel: 32,
            reserved: 0,
        };
        let mut unit = ptr::null_mut();
        // SAFETY: the description and `unit` outlive the calls.
        check(unsafe {
            let component = AudioComponentFindNext(ptr::null_mut(), &description);
            if component.is_null() {
                -1
            } else {
                AudioComponentInstanceNew(component, &mut unit)
            }
        })?;
        let mut unit = Self {
            unit,
            input: Box::into_raw(Box::new([[0.0; PERIOD_FRAMES]; MAX_CHANNELS])),
            sample_time: 0.0,
            delay: 0,
            stale: 0,
        };
        unit.set_property(STREAM_FORMAT, INPUT, &format)?;
        unit.set_property(STREAM_FORMAT, OUTPUT, &format)?;
        unit.set_property(MAXIMUM_FRAMES_PER_SLICE, GLOBAL, &(PERIOD_FRAMES as u32))?;
        let source = RenderCallbackStruct {
            callback: supply,
            user: unit.input.cast(),
        };
        unit.set_property(SET_RENDER_CALLBACK, INPUT, &source)?;
        for &(parameter, value) in parameters {
            check(unit.set(parameter, value))?;
        }
        let (mut seconds, mut bytes) = (0.0f64, size_of::<f64>() as u32);
        // SAFETY: the unit writes at most `bytes` to `seconds`.
        check(unsafe {
            match AudioUnitInitialize(unit.unit) {
                0 => AudioUnitGetProperty(
                    unit.unit,
                    LATENCY,
                    GLOBAL,
                    0,
                    (&raw mut seconds).cast(),
                    &mut bytes,
                ),
                status => status,
            }
        })?;
        unit.delay = (seconds * f64::from(RATE) / PERIOD_FRAMES as f64).ceil() as u32;
        Ok(unit)
    }

    fn set_property<T>(&self, property: u32, scope: u32, value: &T) -> Result<(), i32> {
        // SAFETY: the unit copies `size_of::<T>()` bytes during the call.
        check(unsafe {
            AudioUnitSetProperty(
                self.unit,
                property,
                scope,
                0,
                (value as *const T).cast(),
                size_of::<T>() as u32,
            )
        })
    }

    pub(super) fn set(&self, parameter: u32, value: f32) -> i32 {
        // SAFETY: the unit is valid until dropped.
        unsafe { AudioUnitSetParameter(self.unit, parameter, GLOBAL, 0, value, 0) }
    }

    /// Processes up to a period of each of the unit's channels in place. The samples are
    /// unchanged on error.
    pub(super) fn run<const CHANNELS: usize>(
        &mut self,
        channels: &mut [Samples; CHANNELS],
        frames: usize,
    ) -> i32 {
        const { assert!(CHANNELS >= 1 && CHANNELS <= MAX_CHANNELS) };
        let frames = frames.min(PERIOD_FRAMES);
        let time = AudioTimeStamp {
            sample_time: self.sample_time,
            host_time: 0,
            rate_scalar: 0.0,
            word_clock_time: 0,
            smpte_time: [0; 3],
            flags: SAMPLE_TIME_VALID,
            reserved: 0,
        };
        let mut output = [[0.0; PERIOD_FRAMES]; MAX_CHANNELS];
        let mut list = AudioBufferList {
            count: CHANNELS as u32,
            buffers: output.each_mut().map(|channel| AudioBuffer {
                channels: 1,
                bytes: (frames * size_of::<f32>()) as u32,
                data: channel.as_mut_ptr().cast(),
            }),
        };
        let mut flags = 0;
        // SAFETY: `frames` is at most a period. The unit calls `supply` on this thread, then
        // writes to `output` or points the list at buffers it owns until its next call. A
        // unit created with other channels than `CHANNELS` returns an error.
        let status = unsafe {
            for (n, channel) in channels.iter().enumerate() {
                let input = self.input.cast::<Samples>().add(n).cast();
                ptr::copy_nonoverlapping(channel.as_ptr(), input, frames);
            }
            AudioUnitRender(self.unit, &mut flags, &time, 0, frames as u32, &mut list)
        };
        self.sample_time += frames as f64;
        for (channel, buffer) in channels.iter_mut().zip(&list.buffers) {
            if self.stale > 0 {
                channel[..frames].fill(0.0);
            } else if status == 0 {
                // SAFETY: as above.
                unsafe {
                    ptr::copy_nonoverlapping(buffer.data.cast(), channel.as_mut_ptr(), frames)
                };
            }
        }
        self.stale = self.stale.saturating_sub(1);
        status
    }
}

/// Signed 16-bit PCM to a float sample and back. Out of range saturates; NaN is silence.
pub(super) fn from_pcm(bytes: [u8; 2]) -> f32 {
    f32::from(i16::from_le_bytes(bytes)) / 32768.0
}

pub(super) fn to_pcm(sample: f32) -> [u8; 2] {
    ((sample * 32768.0).round() as i16).to_le_bytes()
}
