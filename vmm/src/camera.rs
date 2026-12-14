// SPDX-License-Identifier: MIT

use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::{
    fs::{DirBuilderExt, OpenOptionsExt},
    net::{UnixListener, UnixStream},
};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, Stdio};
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

fn find_ffmpeg() -> Option<PathBuf> {
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .chain([
            PathBuf::from("/opt/homebrew/bin"),
            PathBuf::from("/usr/local/bin"),
        ])
        .map(|dir| dir.join("ffmpeg"))
        .find(|path| path.is_absolute() && path.is_file())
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
    let ffmpeg = find_ffmpeg().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::NotFound,
            "install FFmpeg to enable camera forwarding",
        )
    })?;
    if let Some(path) = permission {
        if !await_permission(path, &mut stream, quality, settings.is_some(), stop)? {
            return Ok(());
        }
        // The guest can close the camera while macOS is waiting for a reply.
        stream.set_read_timeout(Some(Duration::from_millis(1)))?;
        match stream.read(&mut [0]) {
            Ok(_) => return Ok(()),
            Err(error) if is_timeout(&error) => {}
            Err(error) => return Err(error),
        }
    }
    if stop.load(Ordering::Relaxed) {
        return Ok(());
    }
    if let Some(settings) = settings {
        return stream_live(&mut stream, &ffmpeg, source, quality, settings, stop);
    }
    stream.set_read_timeout(Some(POLL))?;
    let mut child = camera_command(&ffmpeg, source, quality)
        .stdout(Stdio::from(OwnedFd::from(stream.try_clone()?)))
        .spawn()?;
    let result = loop {
        if stop.load(Ordering::Relaxed) {
            break Ok(());
        }
        match child.try_wait() {
            Ok(Some(status)) => {
                return if status.success() {
                    Ok(())
                } else {
                    Err(io::Error::other(format!("FFmpeg exited with {status}")))
                };
            }
            Ok(None) => {}
            Err(error) => break Err(error),
        }
        // The guest only receives video. EOF means the receiver has stopped.
        match stream.read(&mut [0]) {
            Ok(_) => break Ok(()),
            Err(error) if is_timeout(&error) || error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => break Err(error),
        }
    };
    let _ = child.kill();
    let _ = child.wait();
    result
}

fn camera_command(ffmpeg: &Path, source: &str, quality: Quality) -> Command {
    let mut command = Command::new(ffmpeg);
    command.args(["-hide_banner", "-loglevel", "warning", "-nostdin"]);
    let Quality { width, height, fps } = quality;
    if source == "test-pattern" {
        let pattern = format!("testsrc2=size={width}x{height}:rate={fps}");
        command.args(["-re", "-f", "lavfi", "-i", &pattern]);
    } else {
        command.args(["-f", "avfoundation", "-framerate", "30"]);
        if source.starts_with("uid:") {
            command.args(["-video_device_id", source, "-i", "none:none"]);
        } else {
            command.args(["-i", &format!("{source}:none")]);
        }
    }
    let filter = format!(
        "fps={fps},scale={width}:{height}:force_original_aspect_ratio=decrease,pad={width}:{height}:(ow-iw)/2:(oh-ih)/2,setsar=1"
    );
    command
        .args([
            "-an", "-vf", &filter, "-pix_fmt", "bgr24", "-c:v", "rawvideo", "-threads", "1", "-f",
            "rawvideo", "pipe:1",
        ])
        .stdin(Stdio::null());
    command
}

struct Capture {
    child: Child,
    frames: ChildStdout,
}

impl Drop for Capture {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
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
    ffmpeg: &Path,
    source: &str,
    fallback: Quality,
    settings: &Path,
    stop: &AtomicBool,
) -> io::Result<()> {
    stream.set_write_timeout(Some(POLL))?;
    let mut quality = read_quality(settings, fallback);
    'capture: while !stop.load(Ordering::Relaxed) {
        let mut child = camera_command(ffmpeg, source, quality)
            .stdout(Stdio::piped())
            .spawn()?;
        let frames = child.stdout.take().expect("FFmpeg stdout was piped");
        let mut capture = Capture { child, frames };
        let mut frame = vec![0; quality.frame_bytes()];
        let mut received = 0;
        let mut last_check = Instant::now();
        let mut events = [
            libc::pollfd {
                fd: stream.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: capture.frames.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        while !stop.load(Ordering::Relaxed) {
            if last_check.elapsed() >= POLL {
                last_check = Instant::now();
                let next = read_quality(settings, quality);
                if next != quality {
                    quality = next;
                    // Drop the previous capture and any partial frame before reopening.
                    continue 'capture;
                }
            }
            // SAFETY: poll receives two initialized descriptors for owned objects.
            if unsafe { libc::poll(events.as_mut_ptr(), 2, POLL.as_millis() as i32) } < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(error);
            }
            if events[0].revents != 0 {
                return Ok(());
            }
            if events[1].revents != 0 {
                let bytes = capture.frames.read(&mut frame[received..])?;
                if bytes == 0 {
                    return Err(io::Error::other("FFmpeg stopped producing webcam frames"));
                }
                received += bytes;
                if received == frame.len() {
                    quality.send_frame(stream, &frame, true)?;
                    received = 0;
                }
            }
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
