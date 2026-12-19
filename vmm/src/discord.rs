//! Discord Rich Presence: the game's Discord IPC connections, relayed from the guest
//! (vsock PORT; guest/discord), to the Discord app on the Mac ($TMPDIR/discord-ipc-N).
//!
//! Discord IPC frames are an opcode and a length (u32 little-endian each) and a JSON
//! payload. The guest is untrusted: each frame is read whole and validated before a new
//! frame built from the validated fields goes to Discord. Only the handshake and the
//! Rich Presence commands pass. SET_ACTIVITY's pid names a guest process, so it is
//! replaced with this VM's host process ID; Discord then clears the status when the VM
//! stops. Frames from Discord go to the guest unchanged after a size check.
//!
//! SPDX-License-Identifier: MIT

use serde_json::{Map, Value, json};
use std::ffi::{CStr, OsStr};
use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Guest vsock port; guest/discord/vfm-discord.c connects to it.
pub const PORT: u32 = 4120;
/// discord-rpc's own frame limit (MaxRpcFrameSize).
const MAX_PAYLOAD: usize = 64 * 1024 - 8;
const MAX_CLIENTS: usize = 4;
const POLL: Duration = Duration::from_millis(100);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const WRITE_TIMEOUT: Duration = Duration::from_secs(5);

const HANDSHAKE: u32 = 0;
const FRAME: u32 = 1;
const CLOSE: u32 = 2;
const PING: u32 = 3;
const PONG: u32 = 4;

/// Discord RPC error codes for refused requests.
const INVALID_COMMAND: u32 = 4002;
const INVALID_EVENT: u32 = 4004;
/// Events a game subscribes to for joining and invites through Discord.
const ACTIVITY_EVENTS: [&str; 4] =
    ["ACTIVITY_JOIN", "ACTIVITY_SPECTATE", "ACTIVITY_JOIN_REQUEST", "ACTIVITY_INVITE"];

/// VFM_DISCORD_TRACE logs each frame's command and event names, never its contents.
static TRACE: LazyLock<bool> = LazyLock::new(|| std::env::var_os("VFM_DISCORD_TRACE").is_some());

pub struct Bridge {
    socket: PathBuf,
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl Bridge {
    pub fn start() -> io::Result<Self> {
        let discord = discord_directory()?;
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(io::Error::other)?
            .as_nanos();
        let dir = Path::new("/tmp").join(format!("vfm-discord-{}-{stamp:x}", std::process::id()));
        DirBuilder::new().mode(0o700).create(&dir)?;
        let socket = dir.join("discord");
        let listener = UnixListener::bind(&socket)?;
        listener.set_nonblocking(true)?;
        let stop = Arc::new(AtomicBool::new(false));
        let worker = {
            let stop = stop.clone();
            thread::Builder::new()
                .name("vfm-discord".into())
                .spawn(move || serve(listener, &discord, &stop))?
        };
        Ok(Self { socket, stop, worker: Some(worker) })
    }

    pub fn path(&self) -> &str {
        self.socket.to_str().expect("discord socket path is ASCII")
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

/// Where Discord listens: the per-user temporary directory, as Discord's own SDKs look it up.
fn discord_directory() -> io::Result<PathBuf> {
    if let Some(dir) = std::env::var_os("TMPDIR").filter(|dir| Path::new(dir).is_absolute()) {
        return Ok(dir.into());
    }
    let mut buffer = [0u8; libc::PATH_MAX as usize];
    // SAFETY: confstr writes at most buffer.len() bytes, NUL-terminated.
    let length = unsafe { libc::confstr(libc::_CS_DARWIN_USER_TEMP_DIR, buffer.as_mut_ptr().cast(), buffer.len()) };
    if length == 0 || length > buffer.len() {
        return Err(io::Error::other("no per-user temporary directory"));
    }
    let dir = CStr::from_bytes_until_nul(&buffer).map_err(io::Error::other)?;
    Ok(OsStr::from_bytes(dir.to_bytes()).into())
}

fn serve(listener: UnixListener, discord: &Path, stop: &AtomicBool) {
    let clients = Arc::new(());
    while !stop.load(Ordering::Relaxed) {
        let guest = match listener.accept() {
            Ok((guest, _)) => guest,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                thread::sleep(POLL);
                continue;
            }
            Err(e) => {
                eprintln!("vfm-discord: accept: {e}");
                break;
            }
        };
        if Arc::strong_count(&clients) > MAX_CLIENTS {
            continue;
        }
        let (discord, lease) = (discord.to_owned(), clients.clone());
        if let Err(e) = thread::Builder::new().name("vfm-discord-client".into()).spawn(move || {
            let _lease = lease;
            if let Err(e) = client(guest, &discord) {
                eprintln!("vfm-discord: {e}");
            }
        }) {
            eprintln!("vfm-discord: client thread: {e}");
        }
    }
}

fn client(mut guest: UnixStream, discord_directory: &Path) -> io::Result<()> {
    // On macOS, accepted sockets can inherit the listener's nonblocking mode.
    guest.set_nonblocking(false)?;
    guest.set_read_timeout(Some(HANDSHAKE_TIMEOUT))?;
    guest.set_write_timeout(Some(WRITE_TIMEOUT))?;
    let (op, payload) = read_frame(&mut guest)?;
    let handshake = if op == HANDSHAKE { handshake(&payload) } else { None };
    let Some(handshake) = handshake else {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid handshake from the guest"));
    };
    // Without Discord the connection closes, and the game's SDK tries again later.
    let Some(mut discord) = connect_discord(discord_directory) else { return Ok(()) };
    discord.set_write_timeout(Some(WRITE_TIMEOUT))?;
    write_frame(&mut discord, HANDSHAKE, &handshake)?;
    guest.set_read_timeout(None)?;
    eprintln!("vfm-discord: relaying a game connection to Discord (application {})", handshake["client_id"].as_str().unwrap_or_default());

    let to_guest = Arc::new(Mutex::new(guest.try_clone()?));
    let downstream = {
        let (mut discord, guest, to_guest) = (discord.try_clone()?, guest.try_clone()?, to_guest.clone());
        thread::Builder::new().name("vfm-discord-down".into()).spawn(move || {
            let result = relay_from_discord(&mut discord, &to_guest);
            let _ = guest.shutdown(Shutdown::Both);
            let _ = discord.shutdown(Shutdown::Both);
            result
        })?
    };
    let result = relay_from_guest(&mut guest, &mut discord, &to_guest);
    let _ = discord.shutdown(Shutdown::Both);
    let _ = guest.shutdown(Shutdown::Both);
    let _ = downstream.join();
    result
}

fn connect_discord(dir: &Path) -> Option<UnixStream> {
    (0..10).find_map(|n| UnixStream::connect(dir.join(format!("discord-ipc-{n}"))).ok())
}

fn relay_from_guest(guest: &mut UnixStream, discord: &mut UnixStream, to_guest: &Mutex<UnixStream>) -> io::Result<()> {
    loop {
        let (op, payload) = match read_frame(guest) {
            Ok(frame) => frame,
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(e) => return Err(e),
        };
        let invalid = || io::Error::new(io::ErrorKind::InvalidData, "invalid frame from the guest");
        match op {
            FRAME => match command(&payload, std::process::id()) {
                Command::Forward(frame) => {
                    if *TRACE {
                        eprintln!("vfm-discord: game → Discord {}", names(&frame));
                    }
                    write_frame(discord, FRAME, &frame)?
                }
                Command::Refuse(reply) => write_frame(&mut *to_guest.lock().unwrap(), FRAME, &reply)?,
                Command::Invalid => return Err(invalid()),
            },
            PING | PONG | CLOSE => {
                // Discord echoes a ping's payload. Pass only JSON, re-encoded.
                let value: Value = serde_json::from_slice(&payload).map_err(|_| invalid())?;
                write_frame(discord, op, &value)?;
                if op == CLOSE {
                    return Ok(());
                }
            }
            _ => return Err(invalid()),
        }
    }
}

fn relay_from_discord(discord: &mut UnixStream, to_guest: &Mutex<UnixStream>) -> io::Result<()> {
    loop {
        let mut header = [0; 8];
        match discord.read_exact(&mut header) {
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            result => result?,
        }
        let op = u32::from_le_bytes(header[..4].try_into().unwrap());
        let length = u32::from_le_bytes(header[4..].try_into().unwrap()) as usize;
        if op > PONG || length > MAX_PAYLOAD {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "unexpected frame from Discord"));
        }
        let mut frame = header.to_vec();
        frame.resize(8 + length, 0);
        discord.read_exact(&mut frame[8..])?;
        if op == FRAME && let Ok(reply) = serde_json::from_slice::<Value>(&frame[8..]) {
            if reply["evt"] == "ERROR" {
                let message = reply["data"]["message"].as_str().unwrap_or_default();
                eprintln!("vfm-discord: Discord refused {}: {} {}", names(&reply), reply["data"]["code"],
                          message.escape_debug().take(160).collect::<String>());
            } else if *TRACE {
                eprintln!("vfm-discord: Discord → game {}", names(&reply));
            }
        }
        to_guest.lock().unwrap().write_all(&frame)?;
    }
}

/// A frame's command and event names, for the log.
fn names(frame: &Value) -> String {
    let name = |key| frame[key].as_str().unwrap_or("-").escape_debug().take(64).collect::<String>();
    format!("{}/{}", name("cmd"), name("evt"))
}

fn read_frame(stream: &mut impl Read) -> io::Result<(u32, Vec<u8>)> {
    let mut header = [0; 8];
    stream.read_exact(&mut header)?;
    let op = u32::from_le_bytes(header[..4].try_into().unwrap());
    let length = u32::from_le_bytes(header[4..].try_into().unwrap()) as usize;
    if length > MAX_PAYLOAD {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "oversized frame from the guest"));
    }
    let mut payload = vec![0; length];
    stream.read_exact(&mut payload)?;
    Ok((op, payload))
}

fn write_frame(stream: &mut impl Write, op: u32, payload: &Value) -> io::Result<()> {
    let payload = serde_json::to_vec(payload).map_err(io::Error::other)?;
    if payload.len() > MAX_PAYLOAD {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "oversized frame"));
    }
    let mut frame = Vec::with_capacity(8 + payload.len());
    frame.extend(op.to_le_bytes());
    frame.extend((payload.len() as u32).to_le_bytes());
    frame.extend(payload);
    stream.write_all(&frame)
}

/// The handshake Discord receives: the protocol version and the game's application ID only.
fn handshake(payload: &[u8]) -> Option<Value> {
    let value: Value = serde_json::from_slice(payload).ok()?;
    let version = value.get("v")?.as_u64().filter(|&v| v == 1)?;
    let client = snowflake(value.get("client_id")?)?;
    Some(json!({ "v": version, "client_id": client }))
}

/// A Discord ID: a decimal string.
fn snowflake(value: &Value) -> Option<&str> {
    value.as_str().filter(|id| (1..=20).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_digit()))
}

#[derive(Debug, PartialEq)]
enum Command {
    /// A new frame from the validated fields of the guest's.
    Forward(Value),
    /// An error reply to the guest: a well-formed command that is not Rich Presence.
    Refuse(Value),
    Invalid,
}

fn command(payload: &[u8], host_pid: u32) -> Command {
    let Ok(Value::Object(frame)) = serde_json::from_slice::<Value>(payload) else { return Command::Invalid };
    let (Some(Value::String(name)), Some(nonce)) = (frame.get("cmd"), frame.get("nonce")) else {
        return Command::Invalid;
    };
    let Some(nonce) = nonce.as_str().filter(|nonce| nonce.len() <= 128) else { return Command::Invalid };
    let empty = Map::new();
    let args = match frame.get("args") {
        None => &empty,
        Some(Value::Object(args)) => args,
        Some(_) => return Command::Invalid,
    };
    let refuse = |code, message: &str| {
        Command::Refuse(json!({
            "cmd": name, "evt": "ERROR", "nonce": nonce,
            "data": { "code": code, "message": message },
        }))
    };
    let forward = |args: Value, event: Option<&str>| {
        let mut frame = json!({ "cmd": name, "nonce": nonce, "args": args });
        if let Some(event) = event {
            frame["evt"] = event.into();
        }
        Command::Forward(frame)
    };
    match name.as_str() {
        "SET_ACTIVITY" => match args.get("activity") {
            Some(activity @ (Value::Object(_) | Value::Null)) => {
                forward(json!({ "pid": host_pid, "activity": activity }), None)
            }
            None => forward(json!({ "pid": host_pid }), None),
            Some(_) => Command::Invalid,
        },
        "SUBSCRIBE" | "UNSUBSCRIBE" => match frame.get("evt").and_then(Value::as_str) {
            Some(event) if ACTIVITY_EVENTS.contains(&event) => forward(json!({}), Some(event)),
            Some(_) => refuse(INVALID_EVENT, "VRChat for Mac relays Rich Presence events only"),
            None => Command::Invalid,
        },
        "SEND_ACTIVITY_JOIN_INVITE" | "CLOSE_ACTIVITY_REQUEST" => match args.get("user_id").and_then(snowflake) {
            Some(user) => forward(json!({ "user_id": user }), None),
            None => Command::Invalid,
        },
        // Sent before the game's first status, with the user's own Discord ID.
        "SET_SUPPRESS_NOTIFICATIONS" => match (
            args.get("suppress_notifications").and_then(Value::as_bool),
            args.get("target_user_id").and_then(snowflake),
        ) {
            (Some(suppress), Some(user)) => {
                forward(json!({ "suppress_notifications": suppress, "target_user_id": user }), None)
            }
            _ => Command::Invalid,
        },
        _ => {
            eprintln!("vfm-discord: refused {}", name.escape_debug().take(64).collect::<String>());
            refuse(INVALID_COMMAND, "VRChat for Mac relays Rich Presence only")
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn handshake_keeps_version_and_application() {
        assert_eq!(
            handshake(br#"{"v":1,"client_id":"123456789012345678","extra":true}"#),
            Some(json!({ "v": 1, "client_id": "123456789012345678" }))
        );
        assert_eq!(handshake(br#"{"v":2,"client_id":"1"}"#), None);
        assert_eq!(handshake(br#"{"v":1,"client_id":"../x"}"#), None);
        assert_eq!(handshake(br#"{"v":1,"client_id":123}"#), None);
        assert_eq!(handshake(b"[]"), None);
    }

    #[test]
    fn activity_uses_the_host_process() {
        let frame = br#"{"cmd":"SET_ACTIVITY","nonce":"7","args":{"pid":42,"activity":{"state":"In a world"},"x":1}}"#;
        assert_eq!(
            command(frame, 900),
            Command::Forward(json!({
                "cmd": "SET_ACTIVITY", "nonce": "7",
                "args": { "pid": 900, "activity": { "state": "In a world" } },
            }))
        );
        let clear = br#"{"cmd":"SET_ACTIVITY","nonce":"8","args":{"pid":42,"activity":null}}"#;
        assert_eq!(
            command(clear, 900),
            Command::Forward(json!({ "cmd": "SET_ACTIVITY", "nonce": "8", "args": { "pid": 900, "activity": null } }))
        );
        assert_eq!(command(br#"{"cmd":"SET_ACTIVITY","nonce":"9","args":{"activity":3}}"#, 900), Command::Invalid);
    }

    #[test]
    fn subscriptions_are_activity_events_only() {
        assert_eq!(
            command(br#"{"cmd":"SUBSCRIBE","evt":"ACTIVITY_JOIN","nonce":"1","args":{"a":1}}"#, 1),
            Command::Forward(json!({ "cmd": "SUBSCRIBE", "evt": "ACTIVITY_JOIN", "nonce": "1", "args": {} }))
        );
        assert!(matches!(
            command(br#"{"cmd":"SUBSCRIBE","evt":"MESSAGE_CREATE","nonce":"2"}"#, 1),
            Command::Refuse(reply) if reply["data"]["code"] == INVALID_EVENT && reply["nonce"] == "2"
        ));
    }

    #[test]
    fn notification_suppression_keeps_its_two_fields() {
        let frame = br#"{"cmd":"SET_SUPPRESS_NOTIFICATIONS","nonce":"3","args":{"suppress_notifications":false,"target_user_id":"123456789012345678","x":1}}"#;
        assert_eq!(
            command(frame, 1),
            Command::Forward(json!({
                "cmd": "SET_SUPPRESS_NOTIFICATIONS", "nonce": "3",
                "args": { "suppress_notifications": false, "target_user_id": "123456789012345678" },
            }))
        );
        let bad = br#"{"cmd":"SET_SUPPRESS_NOTIFICATIONS","nonce":"4","args":{"suppress_notifications":"no","target_user_id":"1"}}"#;
        assert_eq!(command(bad, 1), Command::Invalid);
    }

    #[test]
    fn other_commands_are_refused() {
        assert!(matches!(
            command(br#"{"cmd":"AUTHORIZE","nonce":"3","args":{"scopes":["rpc"]}}"#, 1),
            Command::Refuse(reply) if reply["evt"] == "ERROR" && reply["cmd"] == "AUTHORIZE"
        ));
        assert_eq!(command(br#"{"cmd":"SET_ACTIVITY"}"#, 1), Command::Invalid);
        assert_eq!(command(br#"{"cmd":"SET_ACTIVITY","nonce":1}"#, 1), Command::Invalid);
        assert_eq!(command(b"not json", 1), Command::Invalid);
    }

    #[test]
    fn frames_are_bounded() {
        let mut oversized = Vec::from(FRAME.to_le_bytes());
        oversized.extend((MAX_PAYLOAD as u32 + 1).to_le_bytes());
        assert_eq!(read_frame(&mut oversized.as_slice()).unwrap_err().kind(), io::ErrorKind::InvalidData);
        let mut buffer = Vec::new();
        write_frame(&mut buffer, PING, &json!({ "n": 1 })).unwrap();
        assert_eq!(read_frame(&mut buffer.as_slice()).unwrap(), (PING, br#"{"n":1}"#.to_vec()));
    }
}
