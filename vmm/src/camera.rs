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

pub const PORT: u32 = 4109;
const POLL: Duration = Duration::from_millis(200);
const FRAME_BYTES: usize = 320 * 240 * 3;
const FRAME_INTERVAL: Duration = Duration::from_micros(1_000_000 / 15);

pub struct Bridge {
    dir: PathBuf,
    socket: PathBuf,
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl Bridge {
    pub fn start(source: String, permission: Option<PathBuf>) -> io::Result<Self> {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let dir = Path::new("/tmp").join(format!("vfm-camera-{}-{stamp:x}", std::process::id()));
        DirBuilder::new().mode(0o700).create(&dir)?;
        let mut bridge = Self {
            socket: dir.join("video"),
            dir,
            stop: Arc::new(AtomicBool::new(false)),
            worker: None,
        };
        let listener = UnixListener::bind(&bridge.socket)?;
        listener.set_nonblocking(true)?;
        let stop = Arc::clone(&bridge.stop);
        bridge.worker = Some(thread::Builder::new().name("vfm-camera".into()).spawn(
            move || {
                while !stop.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((stream, _)) => {
                            if let Err(error) =
                                stream_camera(stream, &source, permission.as_deref(), &stop)
                            {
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
            },
        )?);
        Ok(bridge)
    }

    pub fn path(&self) -> &str {
        self.socket.to_str().expect("camera socket path is ASCII")
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        let _ = fs::remove_file(&self.socket);
        let _ = fs::remove_dir(&self.dir);
    }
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
        if !await_permission(path, &mut stream, stop)? {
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
    if source == "test-pattern" {
        command.args(["-re", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=15"]);
    } else {
        command.args(["-f", "avfoundation", "-framerate", "30"]);
        if source.starts_with("uid:") {
            command.args(["-video_device_id", source, "-i", "none:none"]);
        } else {
            command.args(["-i", &format!("{source}:none")]);
        }
    }
    let mut child = command.args([
        "-an", "-vf", "fps=15,scale=320:240:force_original_aspect_ratio=decrease,pad=320:240:(ow-iw)/2:(oh-ih)/2,setsar=1",
        "-pix_fmt", "bgr24", "-c:v", "rawvideo", "-threads", "1", "-f", "rawvideo", "pipe:1",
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

fn await_permission(path: &Path, stream: &mut UnixStream, stop: &AtomicBool) -> io::Result<bool> {
    let mut launcher = UnixStream::connect(path)?;
    launcher.set_read_timeout(Some(FRAME_INTERVAL))?;
    stream.set_write_timeout(Some(POLL))?;
    let black_frame = vec![0; FRAME_BYTES];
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
