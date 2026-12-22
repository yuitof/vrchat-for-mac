// SPDX-License-Identifier: MIT

use krun_input::{
    InputAbsInfo, InputBackendError, InputDeviceIds, InputEvent, InputEventType, InputEventsImpl,
    InputQueryConfig, IntoInputConfig, IntoInputEvents, ObjectNew,
};
use std::ffi::CStr;
use std::io;
use std::os::fd::{AsFd, BorrowedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::net::UnixDatagram;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

const NAME: &[u8] = b"VFM relative motion";
const REL_X: u16 = 0;
const REL_Y: u16 = 1;
const SYN_REPORT: u16 = 0;
static SOCKET: OnceLock<UnixDatagram> = OnceLock::new();

pub struct Endpoint(PathBuf);

impl Endpoint {
    pub fn start() -> io::Result<Self> {
        let mut name = *b"/tmp/vfm-pointer.XXXXXX\0";
        // SAFETY: mkdtemp rewrites a writable, NUL-terminated name in place.
        let result = unsafe { libc::mkdtemp(name.as_mut_ptr().cast()) };
        if result.is_null() {
            return Err(io::Error::last_os_error());
        }
        let dir = CStr::from_bytes_until_nul(&name).expect("mkdtemp name");
        let endpoint = Self(Path::new(std::ffi::OsStr::from_bytes(dir.to_bytes())).join("motion"));
        let socket = UnixDatagram::bind(&endpoint.0)?;
        socket.set_nonblocking(true)?;
        SOCKET
            .set(socket)
            .map_err(|_| io::Error::other("pointer already active"))?;
        Ok(endpoint)
    }

    pub fn path(&self) -> &Path {
        &self.0
    }

    pub fn device(&self) -> Result<krun::InputDevice<'static>, krun::VmmError> {
        let config = MotionConfig::into_input_config(None);
        let events = MotionEvents::into_input_events(None);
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
        let _ = std::fs::remove_file(&self.0);
        if let Some(dir) = self.0.parent() {
            let _ = std::fs::remove_dir(dir);
        }
    }
}

struct MotionConfig;

impl ObjectNew<()> for MotionConfig {
    fn new(_: Option<&()>) -> Self {
        Self
    }
}

impl InputQueryConfig for MotionConfig {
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
        if event != InputEventType::Rel as u8 {
            return Ok(0);
        }
        let first = buf.first_mut().ok_or(InputBackendError::InvalidParam)?;
        *first = (1 << REL_X) | (1 << REL_Y);
        Ok(1)
    }

    fn query_abs_info(&self, _: u8, _: &mut InputAbsInfo) -> Result<(), InputBackendError> {
        Err(InputBackendError::MethodNotSupported)
    }

    fn query_properties(&self, _: &mut [u8]) -> Result<u8, InputBackendError> {
        Ok(0)
    }
}

#[derive(Default)]
struct MotionEvents {
    pending: Option<std::array::IntoIter<InputEvent, 3>>,
}

impl ObjectNew<()> for MotionEvents {
    fn new(_: Option<&()>) -> Self {
        Self::default()
    }
}

fn event(kind: InputEventType, code: u16, value: i16) -> InputEvent {
    InputEvent {
        type_: kind.into(),
        code,
        value: value as i32 as u32,
    }
}

impl InputEventsImpl for MotionEvents {
    fn get_read_notify_fd(&self) -> Result<BorrowedFd<'_>, InputBackendError> {
        SOCKET
            .get()
            .map(AsFd::as_fd)
            .ok_or(InputBackendError::InternalError)
    }

    fn next_event(&mut self) -> Result<Option<InputEvent>, InputBackendError> {
        if let Some(event) = self.pending.as_mut().and_then(Iterator::next) {
            return Ok(Some(event));
        }
        let socket = SOCKET.get().ok_or(InputBackendError::InternalError)?;
        // A fifth byte distinguishes an oversized datagram from a valid report.
        let mut data = [0u8; 5];
        loop {
            match socket.recv(&mut data) {
                Ok(4) => break,
                Ok(_) => continue,
                Err(err) if err.kind() == io::ErrorKind::WouldBlock => return Ok(None),
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => return Err(InputBackendError::InternalError),
            }
        }
        let dx = i16::from_le_bytes([data[0], data[1]]);
        let dy = i16::from_le_bytes([data[2], data[3]]);
        self.pending = Some(
            [
                event(InputEventType::Rel, REL_X, dx),
                event(InputEventType::Rel, REL_Y, dy),
                event(InputEventType::Syn, SYN_REPORT, 0),
            ]
            .into_iter(),
        );
        Ok(self.pending.as_mut().and_then(Iterator::next))
    }
}
