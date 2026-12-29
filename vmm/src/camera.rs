// SPDX-License-Identifier: MIT

use std::ffi::{CStr, CString, c_char, c_void};
use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::{
    fs::{DirBuilderExt, OpenOptionsExt},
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
pub const MAX_DEVICES: usize = 10; // The pinned Wine build enumerates /dev/video0 through /dev/video9.
const LABEL_BYTES: usize = 32;
const POLL: Duration = Duration::from_millis(200);
const STALLED: Duration = Duration::from_secs(5);
const SLOW_START: Duration = Duration::from_secs(20);
/// The guest connects again at once after a failure, such as an unplugged camera.
const RETRY: Duration = Duration::from_secs(1);

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Quality {
    width: u16,
    height: u16,
    fps: u8,
}

impl Quality {
    const HIGH: Self = Self {
        width: 400,
        height: 300,
        fps: 15,
    };

    pub fn parse(value: &str) -> Option<Self> {
        let (width, height, fps) = match value {
            "low" => (240, 180, 10),
            "balanced" => (320, 240, 15),
            "high" => return Some(Self::HIGH),
            _ => return None,
        };
        Some(Self { width, height, fps })
    }

    fn frame_bytes(self) -> usize {
        usize::from(self.width) * usize::from(self.height) * 3
    }

    fn send_frame(self, stream: &mut UnixStream, frame: &[u8], framed: bool) -> io::Result<()> {
        if framed {
            let [w0, w1] = self.width.to_le_bytes();
            let [h0, h1] = self.height.to_le_bytes();
            stream.write_all(&[w0, w1, h0, h1])?;
        }
        stream.write_all(frame)
    }
}

impl Default for Quality {
    fn default() -> Self {
        Self {
            width: 320,
            height: 240,
            fps: 15,
        }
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
    pub fn start(
        devices: Vec<Device>,
        quality: Quality,
        permission: Option<PathBuf>,
        catalog: bool,
        settings: Option<PathBuf>,
    ) -> io::Result<Self> {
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
        if catalog {
            let message = encode_catalog(&devices, quality, settings.is_some());
            bridge.listen(PORT, move |mut stream, _| {
                stream.set_nonblocking(false)?;
                stream.set_write_timeout(Some(POLL))?;
                stream.write_all(&message)
            })?;
        }
        for (index, device) in devices.into_iter().enumerate() {
            let port = if catalog {
                FIRST_CAMERA_PORT + index as u32
            } else {
                PORT
            };
            let permission = permission.clone();
            let settings = settings.clone();
            bridge.listen(port, move |stream, stop| {
                stream_camera(
                    stream,
                    &device.source,
                    quality,
                    permission.as_deref(),
                    settings.as_deref(),
                    stop,
                )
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
                                    eprintln!("vfm-camera: {error}");
                                    thread::sleep(RETRY);
                                }
                            }
                            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                                thread::sleep(POLL)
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

fn encode_catalog(devices: &[Device], quality: Quality, live: bool) -> Vec<u8> {
    let mut message = b"VFC".to_vec();
    let surface = if live { Quality::HIGH } else { quality };
    message.extend([if live { 2 } else { 1 }, devices.len() as u8, surface.fps]);
    message.extend(surface.width.to_le_bytes());
    message.extend(surface.height.to_le_bytes());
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
    quality: Quality,
    permission: Option<&Path>,
    settings: Option<&Path>,
    stop: &AtomicBool,
) -> io::Result<()> {
    // Accepted Unix sockets on macOS can inherit the listener's nonblocking mode.
    stream.set_nonblocking(false)?;
    if let Some(path) = permission {
        if !await_permission(path, &mut stream, quality, settings.is_some(), stop)? {
            return Ok(());
        }
    }
    // The guest can close the camera while macOS is waiting for a reply.
    if stop.load(Ordering::Relaxed) || closed(&stream)? {
        return Ok(());
    }
    let mut camera = Camera::open(source)?;
    stream_live(&mut stream, &mut camera, quality, settings, stop)
}

/// The guest only receives video. Anything to read, EOF included, means the receiver has stopped.
fn closed(stream: &UnixStream) -> io::Result<bool> {
    let mut event = libc::pollfd {
        fd: stream.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // SAFETY: poll receives one initialized descriptor for a borrowed socket.
    if unsafe { libc::poll(&mut event, 1, 0) } < 0 {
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
    fn vfm_camera_open(source: *const c_char, error: *mut c_char, capacity: usize) -> *mut c_void;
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
    fn open(source: &str) -> io::Result<Self> {
        if source == "test-pattern" {
            return Ok(Self::TestPattern {
                start: Instant::now(),
                picture: 0,
            });
        }
        let source = CString::new(source)?;
        let mut reason = [0 as c_char; 256];
        // SAFETY: both strings are valid for the call, and the reason is always terminated.
        let camera = unsafe { vfm_camera_open(source.as_ptr(), reason.as_mut_ptr(), reason.len()) };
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
    fn copy(&mut self, quality: Quality, frame: &mut Vec<u8>) -> io::Result<()> {
        frame.resize(quality.frame_bytes(), 0);
        match self {
            Self::Mac(camera) => {
                // SAFETY: the handle is open, and the frame holds width * height * 3 bytes.
                if !unsafe {
                    vfm_camera_copy(*camera, quality.width, quality.height, frame.as_mut_ptr())
                } {
                    return Err(io::Error::other("could not scale the camera's picture"));
                }
            }
            Self::TestPattern { picture, .. } => {
                let width = usize::from(quality.width);
                for (index, pixel) in frame.chunks_exact_mut(3).enumerate() {
                    let bar = (index % width * 8 / width + *picture as usize / 10) % 8;
                    pixel.copy_from_slice(
                        &[0, 1, 2].map(|bit| if bar >> bit & 1 == 1 { 255 } else { 0 }),
                    );
                }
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
        if time < next - interval / 8 {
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

fn read_quality(settings: &Path, fallback: Quality) -> Quality {
    let mut name = String::new();
    if let Ok(file) = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(settings)
    {
        if file.metadata().is_ok_and(|info| info.is_file())
            && file.take(16).read_to_string(&mut name).is_ok()
        {
            return Quality::parse(name.trim()).unwrap_or(fallback);
        }
    }
    fallback
}

fn stream_live(
    stream: &mut UnixStream,
    camera: &mut Camera,
    mut quality: Quality,
    settings: Option<&Path>,
    stop: &AtomicBool,
) -> io::Result<()> {
    stream.set_write_timeout(Some(POLL))?;
    let mut frame = Vec::new();
    let mut pacer = Pacer::default();
    let mut started = false;
    let mut last_picture = Instant::now();
    let mut last_check = None;
    while !stop.load(Ordering::Relaxed) {
        if let Some(settings) = settings {
            // The camera keeps running, and the next picture has the new size.
            if last_check.is_none_or(|check: Instant| check.elapsed() >= POLL) {
                last_check = Some(Instant::now());
                let next = read_quality(settings, quality);
                if next != quality {
                    quality = next;
                    pacer = Pacer::default();
                }
            }
        }
        let time = camera.wait(POLL);
        if closed(stream)? {
            return Ok(());
        }
        if let Some(time) = time {
            started = true;
            last_picture = Instant::now();
            if pacer.is_due(time, quality.fps) {
                camera.copy(quality, &mut frame)?;
                quality.send_frame(stream, &frame, settings.is_some())?;
            }
        } else if last_picture.elapsed() >= if started { STALLED } else { SLOW_START } {
            return Err(io::Error::other("the camera stopped sending pictures"));
        } else if !started {
            // An iPhone can take seconds to start. Keep the virtual webcam running.
            frame.clear();
            frame.resize(quality.frame_bytes(), 0);
            quality.send_frame(stream, &frame, settings.is_some())?;
        }
    }
    Ok(())
}

fn await_permission(
    path: &Path,
    stream: &mut UnixStream,
    quality: Quality,
    framed: bool,
    stop: &AtomicBool,
) -> io::Result<bool> {
    let mut launcher = UnixStream::connect(path)?;
    launcher.set_read_timeout(Some(Duration::from_micros(
        1_000_000 / u64::from(quality.fps),
    )))?;
    stream.set_write_timeout(Some(POLL))?;
    let black_frame = vec![0; quality.frame_bytes()];
    let mut decision = [0];
    while !stop.load(Ordering::Relaxed) {
        match launcher.read(&mut decision) {
            Ok(1) if decision[0] == 1 => {
                stream.set_write_timeout(None)?;
                return Ok(true);
            }
            Ok(_) => return Ok(false),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) if is_timeout(&error) => {
                // Keep the virtual webcam running while the permission alert is open.
                if let Err(error) = quality.send_frame(stream, &black_frame, framed) {
                    return match error.kind() {
                        io::ErrorKind::BrokenPipe | io::ErrorKind::ConnectionReset => Ok(false),
                        _ => Err(error),
                    };
                }
            }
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
        let catalog = encode_catalog(&devices, Quality::default(), false);
        let labels: Vec<_> = catalog[10..]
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
            for fps in [10, 15] {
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

    #[test]
    fn test_pattern_streams_until_the_guest_closes() {
        let (host, mut guest) = UnixStream::pair().unwrap();
        let worker = thread::spawn(move || {
            stream_camera(
                host,
                "test-pattern",
                Quality::default(),
                None,
                None,
                &AtomicBool::new(false),
            )
        });
        let mut frame = vec![0; Quality::default().frame_bytes()];
        for _ in 0..3 {
            guest.read_exact(&mut frame).unwrap();
        }
        assert!(frame.contains(&255));
        drop(guest);
        worker.join().unwrap().unwrap();
    }

    #[test]
    fn live_catalog_keeps_the_same_guest_format_for_every_quality() {
        let devices = [Device {
            source: "test-pattern".into(),
            name: "Test".into(),
        }];
        let high = encode_catalog(&devices, Quality::HIGH, true);
        let low = encode_catalog(&devices, Quality::parse("low").unwrap(), true);
        assert_eq!(high, low);
        assert_eq!(&high[..10], b"VFC\x02\x01\x0f\x90\x01\x2c\x01");
    }
}
