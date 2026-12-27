//! Bounded PCM streams and device snapshots over libkrun's Unix socket mapping.
//! SPDX-License-Identifier: MIT

use crate::devices::{self, Device, Direction};
use crate::{PERIOD_FRAMES, Queue, RATE, settings};
use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime};

pub const PORT: u32 = 4108;
const MAGIC: &[u8; 4] = b"VFA\x01";
const CONTROL: u8 = 2;
const MAX_DEVICES: usize = 128;
const NAME_BYTES: usize = 128;
const MAX_CLIENTS: usize = 32;
const TICK: Duration = Duration::from_millis(100);
const TIMEOUT: Duration = Duration::from_secs(2);
const REPORT_INTERVAL: Duration = Duration::from_secs(10);

type Inventory = RwLock<Arc<Vec<Device>>>;

// <pthread/qos.h>: QOS_CLASS_USER_INTERACTIVE.
const QOS_CLASS_USER_INTERACTIVE: u32 = 0x21;

unsafe extern "C" {
    fn pthread_set_qos_class_self_np(qos_class: u32, relative_priority: i32) -> i32;
}

pub struct Bridge {
    socket: PathBuf,
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl Bridge {
    /// `audio_settings` is the launcher's file (see `settings`), read again as it changes.
    pub fn start(audio_settings: Option<PathBuf>) -> io::Result<Self> {
        let stamp = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .map_err(io::Error::other)?
            .as_nanos();
        let dir = Path::new("/tmp").join(format!("vfm-audio-{}-{stamp:x}", std::process::id()));
        DirBuilder::new().mode(0o700).create(&dir)?;
        let stop = Arc::new(AtomicBool::new(false));
        let mut bridge = Self {
            socket: dir.join("audio"),
            stop: stop.clone(),
            worker: None,
        };
        let listener = UnixListener::bind(&bridge.socket)?;
        listener.set_nonblocking(true)?;
        bridge.worker = Some(
            thread::Builder::new()
                .name("vfm-audio".into())
                .spawn(move || {
                    serve(listener, audio_settings.as_deref(), &stop);
                })?,
        );
        Ok(bridge)
    }

    pub fn path(&self) -> &str {
        self.socket.to_str().expect("audio socket path is ASCII")
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        let _ = fs::remove_file(&self.socket);
        let _ = fs::remove_dir(self.socket.parent().unwrap());
    }
}

fn serve(listener: UnixListener, audio_settings: Option<&Path>, stop: &Arc<AtomicBool>) {
    let watch = devices::Watch::new();
    let inventory = Arc::new(Inventory::default());
    let clients = Arc::new(());
    let mut last_scan = Instant::now();
    while !stop.load(Ordering::Relaxed) {
        if let Some(file) = audio_settings {
            settings::load(file);
        }
        if watch.changed() || last_scan.elapsed() >= Duration::from_secs(2) {
            last_scan = Instant::now();
            if let Some(devices) = devices::inventory() {
                let mut current = inventory.write().unwrap();
                if **current != devices {
                    *current = Arc::new(devices);
                }
            }
        }
        for _ in 0..MAX_CLIENTS {
            let (socket, _) = match listener.accept() {
                Ok(client) => client,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) => {
                    eprintln!("vfm-audio: accept: {e}");
                    break;
                }
            };
            if Arc::strong_count(&clients) > MAX_CLIENTS {
                continue;
            }
            let (inventory, stop, lease) = (inventory.clone(), stop.clone(), clients.clone());
            if let Err(e) = thread::Builder::new()
                .name("vfm-audio-client".into())
                .spawn(move || {
                    let _lease = lease;
                    // Each PCM period has to cross this thread within the Mac ring's 20 ms.
                    // At the default QoS, other Mac processes delay it past that under load.
                    // SAFETY: sets the QoS class of the calling thread only.
                    unsafe { pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) };
                    // Guest disconnects, malformed requests and timeouts are local
                    // to the connection. Core Audio device failures are logged below.
                    let _ = client(socket, &inventory, &stop);
                })
            {
                eprintln!("vfm-audio: client thread: {e}");
            }
        }
        thread::sleep(TICK);
    }
}

fn client(mut socket: UnixStream, inventory: &Inventory, stop: &AtomicBool) -> io::Result<()> {
    // On macOS, accepted sockets can inherit the listener's nonblocking mode.
    // The guest can connect before the header or the next PCM period is ready.
    socket.set_nonblocking(false)?;
    socket.set_read_timeout(Some(TIMEOUT))?;
    socket.set_write_timeout(Some(TIMEOUT))?;
    let mut header = [0; 13];
    socket.read_exact(&mut header)?;
    if &header[..4] != MAGIC {
        return Ok(());
    }
    let id = u64::from_le_bytes(header[5..].try_into().unwrap());
    let direction = match header[4] {
        0 => Direction::Output,
        1 => Direction::Input,
        CONTROL if id == 0 => return catalog(socket, inventory, stop),
        _ => return Ok(()),
    };
    let Some(device) = find(inventory, id, direction) else {
        return Ok(());
    };
    stream(socket, inventory, stop, &device)
}

fn find(inventory: &Inventory, id: u64, direction: Direction) -> Option<Device> {
    inventory
        .read()
        .unwrap()
        .iter()
        .find(|d| d.id == id && d.direction == direction)
        .cloned()
}

fn still_connected(inventory: &Inventory, device: &Device) -> bool {
    inventory.read().unwrap().iter().any(|d| {
        d.id == device.id
            && d.direction == device.direction
            && d.object == device.object
            && d.uid == device.uid
    })
}

fn catalog(mut socket: UnixStream, inventory: &Inventory, stop: &AtomicBool) -> io::Result<()> {
    socket.set_read_timeout(Some(TICK))?;
    let mut previous: Option<Arc<Vec<Device>>> = None;
    while !stop.load(Ordering::Relaxed) {
        let current = inventory.read().unwrap().clone();
        if previous
            .as_ref()
            .is_none_or(|old| !Arc::ptr_eq(old, &current))
        {
            socket.write_all(&encode_catalog(&current))?;
            previous = Some(current);
        }
        match socket.read(&mut [0]) {
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) => {}
            Err(e) => return Err(e),
            Ok(_) => return Ok(()),
        }
    }
    Ok(())
}

fn encode_catalog(devices: &[Device]) -> Vec<u8> {
    // Put the two aliases first even on hosts with exceptionally many endpoints.
    let count = devices.len().min(MAX_DEVICES);
    let mut message = Vec::with_capacity(1 + count * (9 + NAME_BYTES));
    message.push(count as u8);
    for d in devices.iter().rev().take(count) {
        message.extend_from_slice(&d.id.to_le_bytes());
        message.push(d.direction.code());
        let mut end = d.name.len().min(NAME_BYTES - 1);
        while !d.name.is_char_boundary(end) {
            end -= 1;
        }
        message.extend_from_slice(&d.name.as_bytes()[..end]);
        message.resize(message.len() + NAME_BYTES - end, 0);
    }
    message
}

fn stream(
    mut socket: UnixStream,
    inventory: &Inventory,
    stop: &AtomicBool,
    device: &Device,
) -> io::Result<()> {
    let output = device.direction == Direction::Output;
    let queue = match Queue::open(output, &device.uid) {
        Ok(queue) => {
            if queue.cancels_echo() {
                let role = if output {
                    "the echo reference"
                } else {
                    "echo-cancelled"
                };
                eprintln!(
                    "vfm-audio: {} {:?} is {role}",
                    device.name, device.direction
                );
            }
            Some(queue)
        }
        Err(status) => {
            eprintln!(
                "vfm-audio: cannot start {:?} for {} (OSStatus {status})",
                device.direction, device.name
            );
            None
        }
    };
    let mut playback = [0; PERIOD_FRAMES * 4];
    let mut capture = [0; PERIOD_FRAMES * 2];
    let period = Duration::from_millis(10);
    // Underruns counted when the next period arrives, so the end of a stream is not one.
    let (mut seen, mut unreported, mut since) = (0, 0, Instant::now());
    // Periods received since the last report, to tell a slow guest from a late one.
    let mut received = 0u64;
    // The microphone's gaps so far. Silence before its first sound is not one.
    let (mut heard, mut gaps) = (false, (0, 0));
    let mut target_ms = queue.as_ref().map_or(0, Queue::target_ms);
    while !stop.load(Ordering::Relaxed) && still_connected(inventory, device) {
        if output {
            socket.read_exact(&mut playback)?;
            received += 1;
            if let Some(queue) = &queue {
                let underruns = queue.underruns();
                unreported += underruns - seen;
                seen = underruns;
                let elapsed = since.elapsed();
                if unreported > 0 && elapsed >= REPORT_INTERVAL {
                    let rate = received as f64 * period.as_secs_f64() / elapsed.as_secs_f64();
                    eprintln!(
                        "vfm-audio: {} ran dry {unreported} times in {} s; the guest was late \
                         and sent {:.1}% of real time; buffer now {} ms",
                        device.name,
                        elapsed.as_secs(),
                        rate * 100.0,
                        queue.target_ms()
                    );
                    (unreported, received, since) = (0, 0, Instant::now());
                } else if unreported == 0 && queue.target_ms() < target_ms {
                    eprintln!(
                        "vfm-audio: {} kept up; buffer now {} ms",
                        device.name,
                        queue.target_ms()
                    );
                }
                target_ms = queue.target_ms();
                queue.prepare();
                if !queue.play(&playback) {
                    break;
                }
            } else {
                thread::sleep(period);
            }
            socket.write_all(&[1])?;
        } else {
            let mut credit = [0];
            socket.read_exact(&mut credit)?;
            if credit != [1] {
                break;
            }
            if let Some(queue) = &queue {
                queue.prepare();
                queue.capture(&mut capture);
                heard |= capture.iter().any(|b| *b != 0);
                let now = queue.gaps();
                if !heard {
                    gaps = now;
                } else if now != gaps && since.elapsed() >= REPORT_INTERVAL {
                    let ms = |samples: u32| samples * 1000 / RATE;
                    eprintln!(
                        "vfm-audio: {} was {} ms late, and the guest left out {} ms of it",
                        device.name,
                        ms(now.1 - gaps.1),
                        ms(now.0 - gaps.0)
                    );
                    (gaps, since) = (now, Instant::now());
                }
            } else {
                // Denied microphone permission keeps the graph moving in silence.
                thread::sleep(period);
            }
            socket.write_all(&capture)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_connection_can_wait_before_sending_its_request() {
        let bridge = Bridge::start(None).unwrap();
        let mut socket = UnixStream::connect(bridge.path()).unwrap();
        socket.set_read_timeout(Some(TIMEOUT)).unwrap();
        thread::sleep(3 * TICK);

        let mut header = [0; 13];
        header[..4].copy_from_slice(MAGIC);
        header[4] = CONTROL;
        socket.write_all(&header).unwrap();
        let mut count = [0];
        socket.read_exact(&mut count).unwrap();
        assert!(usize::from(count[0]) <= MAX_DEVICES);
    }

    /// Plays noise into a loopback device and records it, as the guest would, while the
    /// settings file changes. Silent. `VFM_LOOPBACK` is the device's UID.
    #[test]
    #[ignore = "needs a loopback audio device, and VFM_ECHO_CANCELLATION=0"]
    fn audio_settings_apply_while_playing_and_recording() {
        assert_eq!(std::env::var("VFM_ECHO_CANCELLATION").as_deref(), Ok("0"));
        let uid = std::env::var("VFM_LOOPBACK").expect("set VFM_LOOPBACK");
        let id = devices::inventory()
            .expect("read Core Audio devices")
            .iter()
            .find(|d| d.uid == uid && d.id != 0 && d.direction == Direction::Input)
            .expect("the loopback device")
            .id;
        let file = std::env::temp_dir().join(format!("vfm-audio-settings-{}", std::process::id()));
        let configure = |settings: &str| fs::write(&file, settings).unwrap();
        configure("volume 0\necho off\nisolation off\ngate off\ngain 0\n");
        let bridge = Bridge::start(Some(file.clone())).unwrap();
        thread::sleep(5 * TICK); // for the first inventory
        let open = |operation: u8| {
            let mut socket = UnixStream::connect(bridge.path()).unwrap();
            socket.set_read_timeout(Some(TIMEOUT)).unwrap();
            socket.write_all(MAGIC).unwrap();
            socket.write_all(&[operation]).unwrap();
            socket.write_all(&id.to_le_bytes()).unwrap();
            socket
        };
        let (mut speaker, mut microphone) = (open(0), open(1));
        let done = Arc::new(AtomicBool::new(false));
        let player = thread::spawn({
            let done = done.clone();
            move || {
                let mut seed = 1u32;
                while !done.load(Ordering::Relaxed) {
                    let mut period = [0u8; PERIOD_FRAMES * 4];
                    for frame in period.as_chunks_mut::<4>().0 {
                        seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                        let sample = (((seed >> 16) as i16) / 18).to_le_bytes(); // -30 dBFS
                        frame[..2].copy_from_slice(&sample);
                        frame[2..].copy_from_slice(&sample);
                    }
                    speaker.write_all(&period).unwrap();
                    speaker.read_exact(&mut [0]).unwrap();
                }
            }
        });
        let mut level = |settings: &str| {
            configure(settings);
            let mut energy = 0.0;
            for n in 0..200 {
                let mut period = [0; PERIOD_FRAMES * 2];
                microphone.write_all(&[1]).unwrap();
                microphone.read_exact(&mut period).unwrap();
                if n >= 100 {
                    let samples = period.as_chunks::<2>().0.iter();
                    energy += samples
                        .map(|b| (f64::from(i16::from_le_bytes(*b)) / 32768.0).powi(2))
                        .sum::<f64>();
                }
            }
            let db = 10.0 * (energy / (100 * PERIOD_FRAMES) as f64).max(1e-12).log10();
            eprintln!("{settings:?}: {db:.1} dBFS");
            db
        };
        let off = level("volume 0\necho off\nisolation off\ngate off\ngain 0\n");
        let isolated = level("volume 0\necho off\nisolation on\ngate off\ngain 0\n");
        let gated = level("volume 0\necho off\nisolation off\ngate -20\ngain 0\n");
        let boosted = level("volume 0\necho off\nisolation off\ngate off\ngain 6\n");
        let quieter = level("volume -12\necho off\nisolation off\ngate off\ngain 0\n");
        let malformed = level("volume 0\necho off\nisolation on\ngate");
        done.store(true, Ordering::Relaxed);
        player.join().unwrap();
        fs::remove_file(&file).unwrap();
        assert!((off + 30.0).abs() < 2.0, "{off}");
        assert!(isolated < off - 20.0, "{isolated}");
        assert!(gated < -90.0, "{gated}");
        assert!((boosted - off - 6.0).abs() < 1.0, "{boosted}");
        assert!((quieter - off + 12.0).abs() < 1.0, "{quieter}");
        assert!((malformed - quieter).abs() < 1.0, "{malformed}");
    }

    #[test]
    fn catalog_names_are_terminated_and_keep_whole_characters() {
        let name = format!("{}{}", "a".repeat(NAME_BYTES - 2), "音");
        let message = encode_catalog(&[Device {
            id: 42,
            direction: Direction::Input,
            name,
            uid: "test-only".into(),
            object: 99,
        }]);
        assert_eq!(message.len(), 1 + 9 + NAME_BYTES);
        assert_eq!(message[..10], [1, 42, 0, 0, 0, 0, 0, 0, 0, 1]);
        assert_eq!(&message[10..message.len() - 2], &[b'a'; NAME_BYTES - 2]);
        assert_eq!(&message[message.len() - 2..], &[0, 0]);
    }
}
