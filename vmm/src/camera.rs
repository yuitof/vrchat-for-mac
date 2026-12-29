// SPDX-License-Identifier: MIT

use std::ffi::{CStr, CString, c_char, c_void};
use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::{
    fs::DirBuilderExt,
    net::{UnixListener, UnixStream},
};
use std::path::{Path, PathBuf};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const PORT: u32 = 4109;
const FIRST_CAMERA_PORT: u32 = 4110;
pub const MAX_DEVICES: usize = 10; // vfm-camera.c listens on as many ports.
const LABEL_BYTES: usize = 32;
const POLL: Duration = Duration::from_millis(200);
/// How long the guest can take no data while a picture is being sent.
const BLOCKED: Duration = Duration::from_secs(1);
const STALLED: Duration = Duration::from_secs(5);
const SLOW_START: Duration = Duration::from_secs(20);
/// The guest connects again at once after a failure, such as an unplugged camera.
const RETRY: Duration = Duration::from_secs(1);

/// The size of a picture, and how many come per second. The Windows program chooses them (ADR-0080).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Picture {
    width: u16,
    height: u16,
    fps: u8,
}

impl Picture {
    /// What the guest asks for is not trusted. VRChat's best quality is the most (vfm-webcam.c).
    fn decode([w0, w1, h0, h1, fps]: [u8; 5]) -> Option<Self> {
        let width = u16::from_le_bytes([w0, w1]);
        let height = u16::from_le_bytes([h0, h1]);
        let allowed =
            (16..=800).contains(&width) && (16..=600).contains(&height) && (1..=30).contains(&fps);
        allowed.then_some(Self { width, height, fps })
    }

    fn bytes(self) -> usize {
        usize::from(self.width) * usize::from(self.height) * 3
    }

    fn black(self) -> Vec<u8> {
        vec![0; self.bytes()]
    }
}

pub struct Device {
    pub source: String,
    pub name: String,
}

pub struct Bridge {
    dir: PathBuf,
    sockets: Vec<(u32, PathBuf)>,
    stop: Arc<AtomicBool>,
    workers: Vec<JoinHandle<()>>,
}

impl Bridge {
    pub fn start(devices: Vec<Device>, permission: Option<PathBuf>) -> io::Result<Self> {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let dir = Path::new("/tmp").join(format!("vfm-camera-{}-{stamp:x}", std::process::id()));
        DirBuilder::new().mode(0o700).create(&dir)?;
        let mut bridge = Self {
            dir,
            sockets: Vec::new(),
            stop: Arc::new(AtomicBool::new(false)),
            workers: Vec::new(),
        };
        let list = encode_list(&devices);
        bridge.listen(PORT, move |mut stream, _| {
            stream.set_nonblocking(false)?;
            stream.set_write_timeout(Some(BLOCKED))?;
            stream.write_all(&list)
        })?;
        for (index, device) in devices.into_iter().enumerate() {
            let permission = permission.clone();
            bridge.listen(FIRST_CAMERA_PORT + index as u32, move |stream, stop| {
                stream_camera(stream, &device.source, permission.as_deref(), stop)
            })?;
        }
        Ok(bridge)
    }

    fn listen(
        &mut self,
        port: u32,
        handle: impl Fn(UnixStream, &AtomicBool) -> io::Result<()> + Send + 'static,
    ) -> io::Result<()> {
        let path = self.dir.join(port.to_string());
        let listener = UnixListener::bind(&path)?;
        self.sockets.push((port, path));
        listener.set_nonblocking(true)?;
        let stop = Arc::clone(&self.stop);
        self.workers.push(
            thread::Builder::new()
                .name("vfm-camera".into())
                .spawn(move || {
                    while !stop.load(Ordering::Relaxed) {
                        match listener.accept() {
                            Ok((stream, _)) => {
                                if let Err(error) = handle(stream, &stop) {
                                    if !hung_up(&error) {
                                        eprintln!("vfm-camera: {error}");
                                        thread::sleep(RETRY);
                                    }
                                }
                            }
                            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                                // A program waits for its first picture, so answer at once.
                                if readable(&listener, POLL).is_err() {
                                    thread::sleep(POLL);
                                }
                            }
                            Err(error) => {
                                eprintln!("vfm-camera: accept: {error}");
                                break;
                            }
                        }
                    }
                })?,
        );
        Ok(())
    }

    pub fn sockets(&self) -> impl Iterator<Item = (u32, &str)> {
        self.sockets
            .iter()
            .map(|(port, path)| (*port, path.to_str().expect("camera socket path is ASCII")))
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        for worker in self.workers.drain(..) {
            let _ = worker.join();
        }
        for (_, socket) in &self.sockets {
            let _ = fs::remove_file(socket);
        }
        let _ = fs::remove_dir(&self.dir);
    }
}

/// The names of the cameras, each a different one.
fn encode_list(devices: &[Device]) -> Vec<u8> {
    let mut message = b"VFC\x03".to_vec();
    message.push(devices.len() as u8);
    let mut labels = Vec::new();
    for device in devices {
        let name: String = device.name.chars().filter(|c| !c.is_control()).collect();
        let name = format!("Mac: {}", name.trim());
        let label = (1..)
            .map(|number| {
                let suffix = if number == 1 {
                    String::new()
                } else {
                    format!(" #{number}")
                };
                camera_label(&name, &suffix)
            })
            .find(|label| !labels.contains(label))
            .unwrap();
        let mut field = [0; LABEL_BYTES];
        field[..label.len()].copy_from_slice(label.as_bytes());
        message.extend(field);
        labels.push(label);
    }
    message
}

fn camera_label(name: &str, suffix: &str) -> String {
    let max_bytes = LABEL_BYTES - 1 - suffix.len();
    if name.len() <= max_bytes {
        return format!("{name}{suffix}");
    }
    // Keep the device-type words at the end of long names, such as "Desk View".
    let head = name.floor_char_boundary(11);
    let tail = name.ceil_char_boundary(name.len() - (max_bytes - head - "…".len()));
    format!("{}…{}{suffix}", &name[..head], &name[tail..])
}

fn stream_camera(
    mut stream: UnixStream,
    source: &str,
    permission: Option<&Path>,
    stop: &AtomicBool,
) -> io::Result<()> {
    // Accepted Unix sockets on macOS can inherit the listener's nonblocking mode.
    stream.set_nonblocking(false)?;
    stream.set_read_timeout(Some(BLOCKED))?;
    stream.set_write_timeout(Some(BLOCKED))?;
    let mut request = [0; 5];
    stream.read_exact(&mut request)?;
    let picture = Picture::decode(request)
        .ok_or_else(|| io::Error::other("the guest asked for pictures of an unknown size"))?;
    // The only place that shows which of the offered sizes VRChat chooses.
    eprintln!(
        "vfm-camera: a program opened a camera at {}x{}, {} pictures per second",
        picture.width, picture.height, picture.fps
    );
    if let Some(path) = permission {
        if !await_permission(path, &mut stream, picture, stop)? {
            return Ok(());
        }
    }
    // The guest can close the camera while macOS is waiting for a reply.
    if stop.load(Ordering::Relaxed) || closed(&stream)? {
        return Ok(());
    }
    let mut camera = Camera::open(source, picture)?;
    stream_live(&mut stream, &mut camera, picture, stop)
}

/// After its request, the guest only receives video. Anything to read, EOF included, means the receiver has stopped.
fn closed(stream: &UnixStream) -> io::Result<bool> {
    readable(stream, Duration::ZERO)
}

/// Whether an error only says that the guest closed the connection, as a program does that stops a camera or only looks at it.
/// macOS answers changes to such a socket with "invalid argument" or "not connected".
fn hung_up(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::BrokenPipe
            | io::ErrorKind::ConnectionReset
            | io::ErrorKind::UnexpectedEof
            | io::ErrorKind::InvalidInput
            | io::ErrorKind::NotConnected
    )
}

/// Whether there is something to read or to accept, within a time.
fn readable(socket: &impl AsRawFd, timeout: Duration) -> io::Result<bool> {
    let mut event = libc::pollfd {
        fd: socket.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // SAFETY: poll receives one initialized descriptor for a borrowed socket.
    if unsafe { libc::poll(&mut event, 1, timeout.as_millis() as i32) } < 0 {
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
        return Ok(false);
    }
    Ok(event.revents != 0)
}

unsafe extern "C" {
    // camera_capture.m
    fn vfm_camera_open(
        source: *const c_char,
        width: u16,
        height: u16,
        fps: u8,
        error: *mut c_char,
        capacity: usize,
    ) -> *mut c_void;
    fn vfm_camera_wait(camera: *mut c_void, timeout_ms: u32) -> i64;
    fn vfm_camera_copy(camera: *mut c_void, width: u16, height: u16, pixels: *mut u8) -> bool;
    fn vfm_camera_close(camera: *mut c_void);
}

/// A running camera, which stops when this is dropped.
enum Camera {
    Mac(*mut c_void),
    /// Moving bars for development, at 30 pictures per second.
    TestPattern {
        start: Instant,
        picture: u64,
    },
}

impl Camera {
    /// Start a camera for pictures of a size and rate.
    fn open(source: &str, picture: Picture) -> io::Result<Self> {
        if source == "test-pattern" {
            return Ok(Self::TestPattern {
                start: Instant::now(),
                picture: 0,
            });
        }
        let source = CString::new(source)?;
        let mut reason = [0 as c_char; 256];
        // SAFETY: both strings are valid for the call, and the reason is always terminated.
        let camera = unsafe {
            vfm_camera_open(
                source.as_ptr(),
                picture.width,
                picture.height,
                picture.fps,
                reason.as_mut_ptr(),
                reason.len(),
            )
        };
        if camera.is_null() {
            // SAFETY: a failed open wrote a terminated string.
            let reason = unsafe { CStr::from_ptr(reason.as_ptr()) };
            return Err(io::Error::other(reason.to_string_lossy().into_owned()));
        }
        Ok(Self::Mac(camera))
    }

    /// Wait for the next picture and return its time in nanoseconds.
    fn wait(&mut self, timeout: Duration) -> Option<i64> {
        match self {
            // SAFETY: the handle is open until drop.
            Self::Mac(camera) => {
                let time = unsafe { vfm_camera_wait(*camera, timeout.as_millis() as u32) };
                (time >= 0).then_some(time)
            }
            Self::TestPattern { start, picture } => {
                *picture += 1;
                let time = Duration::from_nanos(*picture * 1_000_000_000 / 30);
                thread::sleep(time.saturating_sub(start.elapsed()));
                Some(time.as_nanos() as i64)
            }
        }
    }

    /// Scale the picture that `wait` returned last.
    fn copy(&mut self, size: Picture, frame: &mut Vec<u8>) -> io::Result<()> {
        frame.resize(size.bytes(), 0);
        match self {
            Self::Mac(camera) => {
                // SAFETY: the handle is open, and the frame holds width * height * 3 bytes.
                if !unsafe { vfm_camera_copy(*camera, size.width, size.height, frame.as_mut_ptr()) }
                {
                    return Err(io::Error::other("could not scale the camera's picture"));
                }
            }
            Self::TestPattern { picture, .. } => {
                let width = usize::from(size.width);
                for (index, pixel) in frame.chunks_exact_mut(3).enumerate() {
                    let bar = (index % width * 8 / width + *picture as usize / 10) % 8;
                    pixel.copy_from_slice(
                        &[0, 1, 2].map(|bit| if bar >> bit & 1 == 1 { 255 } else { 0 }),
                    );
                }
                // The first pixel counts the pictures.
                frame[..3].copy_from_slice(&picture.to_le_bytes()[..3]);
            }
        }
        Ok(())
    }
}

impl Drop for Camera {
    fn drop(&mut self) {
        if let Self::Mac(camera) = self {
            // SAFETY: the handle is open and not used again.
            unsafe { vfm_camera_close(*camera) }
        }
    }
}

/// Chooses which pictures to send, by the time each was taken.
#[derive(Default)]
struct Pacer {
    next: Option<i64>,
}

impl Pacer {
    fn is_due(&mut self, time: i64, fps: u8) -> bool {
        let interval = 1_000_000_000 / i64::from(fps);
        let next = self.next.unwrap_or(time);
        // Cameras jitter by a few milliseconds.
        if time < next - interval / 4 {
            return false;
        }
        // Keep the average rate, but do not catch up after a pause.
        self.next = Some(if time < next + interval {
            next + interval
        } else {
            time + interval
        });
        true
    }
}

fn stream_live(
    stream: &mut UnixStream,
    camera: &mut Camera,
    size: Picture,
    stop: &AtomicBool,
) -> io::Result<()> {
    let mut frame = size.black();
    let mut pacer = Pacer::default();
    let mut started = false;
    let mut last_picture = Instant::now();
    while !stop.load(Ordering::Relaxed) {
        let time = camera.wait(POLL);
        if closed(stream)? {
            return Ok(());
        }
        if let Some(time) = time {
            started = true;
            last_picture = Instant::now();
            if pacer.is_due(time, size.fps) {
                camera.copy(size, &mut frame)?;
                stream.write_all(&frame)?;
            }
        } else if last_picture.elapsed() >= if started { STALLED } else { SLOW_START } {
            return Err(io::Error::other("the camera stopped sending pictures"));
        } else if !started {
            // An iPhone can take seconds to start. The program gets black meanwhile.
            stream.write_all(&frame)?;
        }
    }
    Ok(())
}

fn await_permission(
    path: &Path,
    stream: &mut UnixStream,
    size: Picture,
    stop: &AtomicBool,
) -> io::Result<bool> {
    let mut launcher = UnixStream::connect(path)?;
    launcher.set_read_timeout(Some(POLL))?;
    let black = size.black();
    let mut decision = [0];
    while !stop.load(Ordering::Relaxed) {
        match launcher.read(&mut decision) {
            Ok(1) if decision[0] == 1 => return Ok(true),
            Ok(_) => return Ok(false),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            // The program gets black while the permission alert is open.
            Err(error) if is_timeout(&error) => stream.write_all(&black)?,
            Err(error) => return Err(error),
        }
    }
    Ok(false)
}

fn is_timeout(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn long_camera_names_keep_their_distinguishing_suffixes() {
        let devices = ["Desk View", "Camera", "Camera"].map(|kind| Device {
            source: "test-pattern".into(),
            name: format!("A very long phone name with Unicode 漢字 {kind}"),
        });
        let list = encode_list(&devices);
        assert_eq!(&list[..5], b"VFC\x03\x03");
        let labels: Vec<_> = list[5..]
            .chunks_exact(LABEL_BYTES)
            .map(|field| std::str::from_utf8(field).unwrap().trim_end_matches('\0'))
            .collect();
        assert!(labels[0].ends_with("Desk View"));
        assert!(labels[1].ends_with("Camera"));
        assert!(labels[2].ends_with("Camera #2"));
        assert_ne!(labels[1], labels[2]);
    }

    #[test]
    fn pictures_keep_the_chosen_rate_whatever_the_camera_delivers() {
        for camera in [15, 24, 30, 60] {
            for fps in [5, 10, 15, 20, 30] {
                if i64::from(fps) > camera {
                    continue;
                }
                let mut pacer = Pacer::default();
                let sent = (0..camera * 10)
                    .filter(|picture| {
                        let jitter = (picture % 3 - 1) * 3_000_000;
                        pacer.is_due(picture * 1_000_000_000 / camera + jitter, fps)
                    })
                    .count();
                let expected = usize::from(fps) * 10;
                assert!(sent.abs_diff(expected) <= 2, "{camera} to {fps}: {sent}");
            }
        }
    }

    #[test]
    fn a_pause_is_not_caught_up() {
        let mut pacer = Pacer::default();
        assert!(pacer.is_due(0, 10));
        assert!(pacer.is_due(5_000_000_000, 10));
        assert!(!pacer.is_due(5_033_000_000, 10));
    }

    fn stream_test_pattern(request: [u8; 5]) -> (UnixStream, JoinHandle<io::Result<()>>) {
        let (host, mut guest) = UnixStream::pair().unwrap();
        guest.write_all(&request).unwrap();
        let worker = thread::spawn(move || {
            stream_camera(host, "test-pattern", None, &AtomicBool::new(false))
        });
        (guest, worker)
    }

    #[test]
    fn a_program_gets_the_size_it_asks_for_until_it_closes_the_camera() {
        let (mut guest, worker) = stream_test_pattern([0x40, 1, 240, 0, 15]);
        let mut frame = vec![0; 320 * 240 * 3];
        let mut last = 0;
        for _ in 0..3 {
            guest.read_exact(&mut frame).unwrap();
            // Each picture has its number, and its bars go down to the last row.
            assert!(frame[0] > last);
            last = frame[0];
            assert_eq!(frame[3..320 * 3], frame[239 * 320 * 3 + 3..]);
        }
        assert!(frame.contains(&255));
        drop(guest);
        worker.join().unwrap().unwrap();
    }

    #[test]
    fn sizes_and_rates_have_limits() {
        assert!(Picture::decode([0x20, 3, 0x58, 2, 30]).is_some()); // 800 x 600
        for request in [
            [0x21, 3, 0x58, 2, 30],
            [0x20, 3, 0x59, 2, 30],
            [0x20, 3, 0x58, 2, 31],
            [0x20, 3, 0x58, 2, 0],
            [0, 0, 0x58, 2, 30],
            [0xff; 5],
        ] {
            assert_eq!(Picture::decode(request), None);
        }
        let (_guest, worker) = stream_test_pattern([0xff; 5]);
        assert!(worker.join().unwrap().is_err());
    }
}
