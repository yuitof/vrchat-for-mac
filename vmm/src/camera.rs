// SPDX-License-Identifier: MIT

use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::os::fd::OwnedFd;
use std::os::unix::{
    fs::DirBuilderExt,
    net::{UnixListener, UnixStream},
};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const PORT: u32 = 4109;
const FIRST_CAMERA_PORT: u32 = 4110;
pub const MAX_DEVICES: usize = 10; // The pinned Wine build enumerates /dev/video0 through /dev/video9.
const LABEL_BYTES: usize = 32;
const POLL: Duration = Duration::from_millis(200);

#[derive(Clone, Copy)]
pub struct Quality {
    width: u16,
    height: u16,
    fps: u8,
}

impl Quality {
    pub fn parse(value: &str) -> Option<Self> {
        let (width, height, fps) = match value {
            "low" => (240, 180, 10),
            "balanced" => (320, 240, 15),
            "high" => (400, 300, 15),
            _ => return None,
        };
        Some(Self { width, height, fps })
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
            let message = encode_catalog(&devices, quality);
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
            bridge.listen(port, move |stream, stop| {
                stream_camera(stream, &device.source, quality, permission.as_deref(), stop)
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

fn encode_catalog(devices: &[Device], quality: Quality) -> Vec<u8> {
    let mut message = b"VFC\x01".to_vec();
    message.extend([devices.len() as u8, quality.fps]);
    message.extend(quality.width.to_le_bytes());
    message.extend(quality.height.to_le_bytes());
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
        if !await_permission(path, &mut stream, quality, stop)? {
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
    stream.set_read_timeout(Some(POLL))?;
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
    let mut child = command
        .args([
            "-an", "-vf", &filter, "-pix_fmt", "bgr24", "-c:v", "rawvideo", "-threads", "1", "-f",
            "rawvideo", "pipe:1",
        ])
        .stdin(Stdio::null())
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

fn await_permission(
    path: &Path,
    stream: &mut UnixStream,
    quality: Quality,
    stop: &AtomicBool,
) -> io::Result<bool> {
    let mut launcher = UnixStream::connect(path)?;
    launcher.set_read_timeout(Some(Duration::from_micros(
        1_000_000 / u64::from(quality.fps),
    )))?;
    stream.set_write_timeout(Some(POLL))?;
    let black_frame = vec![0; usize::from(quality.width) * usize::from(quality.height) * 3];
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
                if let Err(error) = stream.write_all(&black_frame) {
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
        let catalog = encode_catalog(&devices, Quality::default());
        let labels: Vec<_> = catalog[10..]
            .chunks_exact(LABEL_BYTES)
            .map(|field| std::str::from_utf8(field).unwrap().trim_end_matches('\0'))
            .collect();
        assert!(labels[0].ends_with("Desk View"));
        assert!(labels[1].ends_with("Camera"));
        assert!(labels[2].ends_with("Camera #2"));
        assert_ne!(labels[1], labels[2]);
    }
}
