// SPDX-License-Identifier: MIT

use krun_input::{
    InputAbsInfo, InputBackendError, InputDeviceIds, InputEvent, InputEventType, InputEventsImpl,
    InputQueryConfig, IntoInputConfig, IntoInputEvents, ObjectNew, write_bitmap,
};
use std::ffi::CStr;
use std::io;
use std::os::fd::{AsFd, BorrowedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::net::UnixDatagram;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

const NAME: &[u8] = b"VFM window input";
const REL_X: u16 = 0;
const REL_Y: u16 = 1;
const REL_HWHEEL: u16 = 6;
const REL_WHEEL: u16 = 8;
const ABS_X: u16 = 0;
const ABS_Y: u16 = 1;
const MSC_SERIAL: u16 = 0;
const MSC_RAW: u16 = 3;
const MSC_SCAN: u16 = 4;
const MSC_TIMESTAMP: u16 = 5;
const BUTTON_CODES: [u16; 3] = [0x110, 0x112, 0x111]; // left, middle, right
static SOCKET: OnceLock<UnixDatagram> = OnceLock::new();

pub struct Endpoint {
    events: PathBuf,
    control: PathBuf,
}

impl Endpoint {
    pub fn start() -> io::Result<Self> {
        let mut name = *b"/tmp/vfm-input.XXXXXX\0";
        // SAFETY: mkdtemp rewrites a writable, NUL-terminated name in place.
        let result = unsafe { libc::mkdtemp(name.as_mut_ptr().cast()) };
        if result.is_null() {
            return Err(io::Error::last_os_error());
        }
        let dir = CStr::from_bytes_until_nul(&name).expect("mkdtemp name");
        let dir = Path::new(std::ffi::OsStr::from_bytes(dir.to_bytes()));
        let endpoint = Self {
            events: dir.join("events"),
            control: dir.join("control"),
        };
        let socket = UnixDatagram::bind(&endpoint.events)?;
        socket.set_nonblocking(true)?;
        SOCKET
            .set(socket)
            .map_err(|_| io::Error::other("virtual input already active"))?;
        Ok(endpoint)
    }

    pub fn events_path(&self) -> &Path {
        &self.events
    }

    pub fn control_path(&self) -> &str {
        self.control.to_str().expect("ASCII socket path")
    }

    pub fn device(&self) -> Result<krun::InputDevice<'static>, krun::VmmError> {
        let config = WindowInputConfig::into_input_config(None);
        let events = WindowInputEvents::into_input_events(None);
        // The pinned krun-input crate supplies the vtables, which libkrun copies.
        krun::InputDevice::new(
            std::ptr::from_ref(&config).cast(),
            size_of_val(&config),
            std::ptr::from_ref(&events).cast(),
            size_of_val(&events),
        )
    }
}

impl Drop for Endpoint {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.events);
        let _ = std::fs::remove_file(&self.control);
        if let Some(dir) = self.events.parent() {
            let _ = std::fs::remove_dir(dir);
        }
    }
}

struct WindowInputConfig;

impl ObjectNew<()> for WindowInputConfig {
    fn new(_: Option<&()>) -> Self {
        Self
    }
}

impl InputQueryConfig for WindowInputConfig {
    fn query_device_name(&self, buf: &mut [u8]) -> Result<u8, InputBackendError> {
        buf.get_mut(..NAME.len())
            .ok_or(InputBackendError::InvalidParam)?
            .copy_from_slice(NAME);
        Ok(NAME.len() as u8)
    }

    fn query_serial_name(&self, _: &mut [u8]) -> Result<u8, InputBackendError> {
        Ok(0)
    }

    fn query_device_ids(&self, _: &mut InputDeviceIds) -> Result<(), InputBackendError> {
        Err(InputBackendError::MethodNotSupported)
    }

    fn query_event_capabilities(&self, event: u8, buf: &mut [u8]) -> Result<u8, InputBackendError> {
        match InputEventType::try_from(u16::from(event)) {
            Ok(InputEventType::Key) => {
                if buf.len() < 35 {
                    return Err(InputBackendError::InvalidParam);
                }
                let mut len = 0;
                for keysym in (0x20..=0x7e).chain(0xff08..=0xffff) {
                    if let Some(key) = linux_key(keysym) {
                        len = write_bitmap(buf, &[key]).max(len);
                    }
                }
                let len = write_bitmap(buf, &BUTTON_CODES).max(len);
                Ok(write_bitmap(
                    buf,
                    &[0x100, 0x101, 0x102, 0x103, 0x104, 0x105, 0x106, 0x107],
                )
                .max(len))
            }
            Ok(InputEventType::Rel) if buf.len() >= 2 => {
                Ok(write_bitmap(buf, &[REL_X, REL_Y, REL_HWHEEL, REL_WHEEL]))
            }
            Ok(InputEventType::Abs) if !buf.is_empty() => Ok(write_bitmap(buf, &[ABS_X, ABS_Y])),
            Ok(InputEventType::Msc) if !buf.is_empty() => Ok(write_bitmap(
                buf,
                &[MSC_SERIAL, MSC_SCAN, MSC_RAW, MSC_TIMESTAMP],
            )),
            _ => Ok(0),
        }
    }

    fn query_abs_info(&self, axis: u8, info: &mut InputAbsInfo) -> Result<(), InputBackendError> {
        if u16::from(axis) > ABS_Y {
            return Err(InputBackendError::MethodNotSupported);
        }
        *info = InputAbsInfo {
            min: 0,
            max: 65535,
            fuzz: 0,
            flat: 0,
            res: 0,
        };
        Ok(())
    }

    fn query_properties(&self, _: &mut [u8]) -> Result<u8, InputBackendError> {
        Ok(0)
    }
}

// Linux evdev codes for the US key positions window.m supplies as X keysyms.
// Retain the keysym in MSC_SCAN so the X11 bridge uses the current server map.
fn linux_key(keysym: u32) -> Option<u16> {
    Some(match keysym {
        0x61..=0x7a => [
            30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47,
            17, 45, 21, 44,
        ][(keysym - 0x61) as usize],
        0x31..=0x39 => 2 + (keysym - 0x31) as u16,
        0x30 => 11,
        0x2d => 12,
        0x3d => 13,
        0x5b => 26,
        0x5d => 27,
        0x5c => 43,
        0x3b => 39,
        0x27 => 40,
        0x2c => 51,
        0x2e => 52,
        0x2f => 53,
        0x60 => 41,
        0x20 => 57,
        0xff0d => 28,
        0xff09 => 15,
        0xff1b => 1,
        0xff08 => 14,
        0xffff => 111,
        0xff51 => 105,
        0xff52 => 103,
        0xff53 => 106,
        0xff54 => 108,
        0xff50 => 102,
        0xff57 => 107,
        0xff55 => 104,
        0xff56 => 109,
        0xffe1 => 42,
        0xffe2 => 54,
        0xffe3 => 29,
        0xffe4 => 97,
        0xffe9 => 56,
        0xffea => 100,
        0xffe5 => 58,
        0xffbe..=0xffc7 => 59 + (keysym - 0xffbe) as u16,
        0xffc8 => 87,
        0xffc9 => 88,
        0xffb0..=0xffb9 => [82, 79, 80, 81, 75, 76, 77, 71, 72, 73][(keysym - 0xffb0) as usize],
        0xff8d => 96,
        0xffab => 78,
        0xffad => 74,
        0xffaa => 55,
        0xffaf => 98,
        0xffae => 83,
        _ => return None,
    })
}

#[derive(Default)]
struct WindowInputEvents {
    pending: Option<std::array::IntoIter<Option<InputEvent>, 6>>,
}

impl ObjectNew<()> for WindowInputEvents {
    fn new(_: Option<&()>) -> Self {
        Self::default()
    }
}

fn event(kind: InputEventType, code: u16, value: u32) -> InputEvent {
    InputEvent {
        type_: kind.into(),
        code,
        value,
    }
}

// virtio-pointer.h defines the 16-byte host report: session, sequence, then the
// existing event (type, down, a, b). The two MSC tags survive Linux evdev's
// suppression of unchanged keys and axes and keep reports scoped to the session.
fn decode(data: &[u8; 16]) -> Option<std::array::IntoIter<Option<InputEvent>, 6>> {
    use InputEventType::{Abs, Key, Msc, Rel, Syn};
    let session = u32::from_le_bytes(data[0..4].try_into().unwrap());
    let sequence = u32::from_le_bytes(data[4..8].try_into().unwrap());
    let down = u32::from(data[9]);
    let a = u16::from_le_bytes([data[10], data[11]]);
    let b = u32::from_le_bytes(data[12..16].try_into().unwrap());
    if session == 0 || sequence == 0 {
        return None;
    }
    let payload = match data[8] {
        1 if down <= 1 && a == 0 => [
            Some(event(Msc, MSC_SCAN, (down << 16) | b)),
            Some(event(Key, linux_key(b)?, down)),
            None,
        ],
        2 if down <= 1 && b == 0 => {
            let native = match a {
                1..=3 => Some(event(Key, BUTTON_CODES[(a - 1) as usize], down)),
                4..=7 if down == 1 => {
                    let axis = if a <= 5 { REL_WHEEL } else { REL_HWHEEL };
                    let delta = if a == 4 || a == 7 { 1 } else { u32::MAX };
                    Some(event(Rel, axis, delta))
                }
                4..=7 => None,
                8..=15 => Some(event(Key, 0x100 + a - 8, down)),
                _ => return None,
            };
            [
                Some(event(
                    Msc,
                    MSC_SCAN,
                    (1 << 24) | (down << 16) | u32::from(a),
                )),
                native,
                None,
            ]
        }
        3 if down == 0 && b <= u16::MAX.into() => [
            Some(event(Rel, REL_X, a as i16 as i32 as u32)),
            Some(event(Rel, REL_Y, b as i16 as i32 as u32)),
            None,
        ],
        4 if down == 0 && b <= u16::MAX.into() => [
            Some(event(Msc, MSC_RAW, (b << 16) | u32::from(a))),
            Some(event(Abs, ABS_X, a.into())),
            Some(event(Abs, ABS_Y, b)),
        ],
        _ => return None,
    };
    Some(
        [
            Some(event(Msc, MSC_SERIAL, session)),
            Some(event(Msc, MSC_TIMESTAMP, sequence)),
            payload[0],
            payload[1],
            payload[2],
            Some(event(Syn, 0, 0)),
        ]
        .into_iter(),
    )
}

impl InputEventsImpl for WindowInputEvents {
    fn get_read_notify_fd(&self) -> Result<BorrowedFd<'_>, InputBackendError> {
        SOCKET
            .get()
            .map(AsFd::as_fd)
            .ok_or(InputBackendError::InternalError)
    }

    fn next_event(&mut self) -> Result<Option<InputEvent>, InputBackendError> {
        let socket = SOCKET.get().ok_or(InputBackendError::InternalError)?;
        // Read one spare byte to distinguish an oversized datagram.
        let mut data = [0u8; 17];
        loop {
            if let Some(event) = self
                .pending
                .as_mut()
                .and_then(|pending| pending.flatten().next())
            {
                return Ok(Some(event));
            }
            match socket.recv(&mut data) {
                Ok(16) => self.pending = decode(data[..16].try_into().unwrap()),
                Ok(_) => (),
                Err(err) if err.kind() == io::ErrorKind::WouldBlock => return Ok(None),
                Err(err) if err.kind() == io::ErrorKind::Interrupted => (),
                Err(_) => return Err(InputBackendError::InternalError),
            }
        }
    }
}
