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
//! A game that connects but sets no status of its own (VRChat does so until its account is
//! linked to Discord) is shown as playing: when Discord is ready, the proxy sets a status
//! with only the start time on the game's connection, under the game's application. The
//! game's own SET_ACTIVITY replaces it. Discord's replies to the proxy's requests stay here.
//!
//! SPDX-License-Identifier: MIT

use serde_json::{Map, Value, json};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, OsStr};
use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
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
        Self::start_with(discord_directory()?)
    }

    fn start_with(discord: PathBuf) -> io::Result<Self> {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(io::Error::other)?
            .as_nanos();
        // The count keeps bridges started in the same microsecond (tests) apart.
        static BRIDGES: AtomicU64 = AtomicU64::new(0);
        let count = BRIDGES.fetch_add(1, Ordering::Relaxed);
        let dir = Path::new("/tmp").join(format!("vfm-discord-{}-{stamp:x}-{count}", std::process::id()));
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
    let presence = Arc::new(Presence::default());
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
        let (discord, lease, presence) = (discord.to_owned(), clients.clone(), presence.clone());
        if let Err(e) = thread::Builder::new().name("vfm-discord-client".into()).spawn(move || {
            let _lease = lease;
            if let Err(e) = client(guest, &discord, &presence) {
                eprintln!("vfm-discord: {e}");
            }
        }) {
            eprintln!("vfm-discord: client thread: {e}");
        }
    }
}

fn client(mut guest: UnixStream, discord_directory: &Path, presence: &Presence) -> io::Result<()> {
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
    let app = handshake["client_id"].as_str().unwrap_or_default().to_owned();
    eprintln!("vfm-discord: relaying a game connection to Discord (application {app})");

    let link = Arc::new(Link {
        app,
        discord: Mutex::new(discord.try_clone()?),
        ours: Mutex::default(),
        game_status: AtomicBool::new(false),
    });
    let to_guest = Mutex::new(guest.try_clone()?);
    presence.join(&link);
    let result = thread::scope(|scope| {
        let downstream = {
            let (mut discord, guest, link, to_guest) = (discord.try_clone()?, guest.try_clone()?, &link, &to_guest);
            thread::Builder::new().name("vfm-discord-down".into()).spawn_scoped(scope, move || {
                let result = relay_from_discord(&mut discord, link, presence, to_guest);
                let _ = guest.shutdown(Shutdown::Both);
                let _ = discord.shutdown(Shutdown::Both);
                result
            })?
        };
        let result = relay_from_guest(&mut guest, &link, presence, &to_guest);
        let _ = discord.shutdown(Shutdown::Both);
        let _ = guest.shutdown(Shutdown::Both);
        let _ = downstream.join();
        result
    });
    presence.leave(&link);
    result
}

/// One game connection's side towards Discord.
struct Link {
    app: String,
    discord: Mutex<UnixStream>,
    /// Nonces of the proxy's own requests on this connection, whose replies stay here.
    ours: Mutex<HashSet<String>>,
    /// The game has set (or cleared) its status on this connection.
    game_status: AtomicBool,
}

impl Link {
    /// Sends SET_ACTIVITY with the proxy's own nonce on this connection.
    fn set_activity(&self, args: Value) -> io::Result<()> {
        static NONCES: AtomicU64 = AtomicU64::new(0);
        let nonce = format!("vfm-presence-{}", NONCES.fetch_add(1, Ordering::Relaxed));
        self.ours.lock().unwrap().insert(nonce.clone());
        write_frame(&mut *self.discord.lock().unwrap(), FRAME, &json!({ "cmd": "SET_ACTIVITY", "nonce": nonce, "args": args }))
    }
}

/// The game connections of each application, and which one carries the proxy's status.
/// Lock order: `apps`, then a link's `discord`.
#[derive(Default)]
struct Presence {
    apps: Mutex<HashMap<String, App>>,
}

struct App {
    connections: usize,
    /// When the application's first open connection came, in Unix milliseconds.
    started: u64,
    /// The connection with the proxy's status, until the game sets its own.
    fallback: Option<Arc<Link>>,
    /// Open connections on which the game has set its status.
    game_status: usize,
}

impl Presence {
    fn join(&self, link: &Arc<Link>) {
        let started = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |t| t.as_millis() as u64);
        let mut apps = self.apps.lock().unwrap();
        let app = apps.entry(link.app.clone()).or_insert(App { connections: 0, started, fallback: None, game_status: 0 });
        app.connections += 1;
    }

    /// Discord is ready on `link`: show the game as playing, unless one of its connections
    /// already carries a status. Called before the game sees READY, so that the game's own
    /// status on this connection always comes after the proxy's.
    fn ready(&self, link: &Arc<Link>) -> io::Result<()> {
        let mut apps = self.apps.lock().unwrap();
        let Some(app) = apps.get_mut(&link.app) else { return Ok(()) };
        if app.fallback.is_some() || app.game_status > 0 || link.game_status.load(Ordering::Relaxed) {
            return Ok(());
        }
        link.set_activity(fallback_activity(app.started))?;
        app.fallback = Some(link.clone());
        Ok(())
    }

    /// Sends the game's SET_ACTIVITY on `link`. The proxy's status, if on another of the
    /// application's connections, is cleared first; on this one the game's replaces it.
    fn game_activity(&self, link: &Arc<Link>, frame: &Value) -> io::Result<()> {
        let mut apps = self.apps.lock().unwrap();
        if let Some(app) = apps.get_mut(&link.app) {
            if !link.game_status.swap(true, Ordering::Relaxed) {
                app.game_status += 1;
            }
            if let Some(fallback) = app.fallback.take()
                && !Arc::ptr_eq(&fallback, link)
                && let Err(e) = fallback.set_activity(json!({ "pid": std::process::id() }))
            {
                eprintln!("vfm-discord: clearing the playing status: {e}");
            }
        }
        write_frame(&mut *link.discord.lock().unwrap(), FRAME, frame)
    }

    fn leave(&self, link: &Arc<Link>) {
        let mut apps = self.apps.lock().unwrap();
        let Some(app) = apps.get_mut(&link.app) else { return };
        if app.fallback.as_ref().is_some_and(|fallback| Arc::ptr_eq(fallback, link)) {
            app.fallback = None;
        }
        if link.game_status.load(Ordering::Relaxed) {
            app.game_status -= 1;
        }
        app.connections -= 1;
        if app.connections == 0 {
            apps.remove(&link.app);
        }
    }
}

/// The status for a game that sets none: Discord shows the application's name and icon
/// ("Playing VRChat") and the time since the game connected.
fn fallback_activity(started: u64) -> Value {
    json!({ "pid": std::process::id(), "activity": { "timestamps": { "start": started } } })
}

fn connect_discord(dir: &Path) -> Option<UnixStream> {
    (0..10).find_map(|n| UnixStream::connect(dir.join(format!("discord-ipc-{n}"))).ok())
}

fn relay_from_guest(guest: &mut UnixStream, link: &Arc<Link>, presence: &Presence,
                    to_guest: &Mutex<UnixStream>) -> io::Result<()> {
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
                    if frame["cmd"] == "SET_ACTIVITY" {
                        presence.game_activity(link, &frame)?
                    } else {
                        write_frame(&mut *link.discord.lock().unwrap(), FRAME, &frame)?
                    }
                }
                Command::Refuse(reply) => write_frame(&mut *to_guest.lock().unwrap(), FRAME, &reply)?,
                Command::Invalid => return Err(invalid()),
            },
            PING | PONG | CLOSE => {
                // Discord echoes a ping's payload. Pass only JSON, re-encoded.
                let value: Value = serde_json::from_slice(&payload).map_err(|_| invalid())?;
                write_frame(&mut *link.discord.lock().unwrap(), op, &value)?;
                if op == CLOSE {
                    return Ok(());
                }
            }
            _ => return Err(invalid()),
        }
    }
}

fn relay_from_discord(discord: &mut UnixStream, link: &Arc<Link>, presence: &Presence,
                      to_guest: &Mutex<UnixStream>) -> io::Result<()> {
    let mut ready = false;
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
            let ours = reply["nonce"].as_str().is_some_and(|nonce| link.ours.lock().unwrap().remove(nonce));
            if reply["evt"] == "ERROR" {
                let message = reply["data"]["message"].as_str().unwrap_or_default();
                eprintln!("vfm-discord: Discord refused {}{}: {} {}", if ours { "the playing status " } else { "" },
                          names(&reply), reply["data"]["code"], message.escape_debug().take(160).collect::<String>());
            } else if *TRACE {
                eprintln!("vfm-discord: Discord → {} {}", if ours { "vfm-vmm" } else { "game" }, names(&reply));
            }
            if ours {
                continue;
            }
            if !ready && reply["cmd"] == "DISPATCH" && reply["evt"] == "READY" {
                ready = true;
                presence.ready(link)?;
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

    /// A Discord stand-in at discord-ipc-0, and the proxy in front of it.
    fn fake_discord(name: &str) -> (PathBuf, UnixListener, Bridge) {
        let dir = Path::new("/tmp").join(format!("vfm-discord-test-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        let discord = UnixListener::bind(dir.join("discord-ipc-0")).unwrap();
        let bridge = Bridge::start_with(dir.clone()).unwrap();
        (dir, discord, bridge)
    }

    fn timed(stream: UnixStream) -> UnixStream {
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        stream
    }

    fn json_frame(stream: &mut UnixStream) -> Value {
        let (op, payload) = read_frame(stream).unwrap();
        assert_eq!(op, FRAME);
        serde_json::from_slice(&payload).unwrap()
    }

    /// A game connects (handshake), Discord accepts it and sends READY.
    fn connect_game(bridge: &Bridge, discord: &UnixListener) -> (UnixStream, UnixStream) {
        let mut game = timed(UnixStream::connect(bridge.path()).unwrap());
        write_frame(&mut game, HANDSHAKE, &json!({ "v": 1, "client_id": "42" })).unwrap();
        let mut server = timed(discord.accept().unwrap().0);
        assert_eq!(read_frame(&mut server).unwrap().0, HANDSHAKE);
        write_frame(&mut server, FRAME, &json!({ "cmd": "DISPATCH", "evt": "READY", "nonce": null, "data": {} })).unwrap();
        (game, server)
    }

    #[test]
    fn a_game_without_a_status_shows_as_playing_until_it_sets_one() {
        let (dir, discord, bridge) = fake_discord("fallback");
        let (mut game, mut server) = connect_game(&bridge, &discord);
        // Before the game sees READY, Discord gets the proxy's status: the start time only.
        let ours = json_frame(&mut server);
        assert_eq!(ours["cmd"], "SET_ACTIVITY");
        assert_eq!(ours["args"]["pid"], std::process::id());
        assert!(ours["args"]["activity"]["timestamps"]["start"].as_u64().unwrap() > 0);
        assert_eq!(ours["args"]["activity"].as_object().unwrap().len(), 1);
        write_frame(&mut server, FRAME, &json!({ "cmd": "SET_ACTIVITY", "nonce": ours["nonce"], "data": {} })).unwrap();
        assert_eq!(json_frame(&mut game)["evt"], "READY");
        // The game's own status follows on the same connection, and only its reply reaches it.
        write_frame(&mut game, FRAME, &json!({ "cmd": "SET_ACTIVITY", "nonce": "g1", "args": { "pid": 7, "activity": { "state": "In a world" } } })).unwrap();
        let theirs = json_frame(&mut server);
        assert_eq!((&theirs["nonce"], &theirs["args"]["activity"]["state"]), (&json!("g1"), &json!("In a world")));
        write_frame(&mut server, FRAME, &json!({ "cmd": "SET_ACTIVITY", "nonce": "g1", "data": {} })).unwrap();
        assert_eq!(json_frame(&mut game)["nonce"], "g1");
        drop(bridge);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn the_game_status_on_another_connection_clears_the_playing_status() {
        let (dir, discord, bridge) = fake_discord("second");
        let (mut first_game, mut first) = connect_game(&bridge, &discord);
        let ours = json_frame(&mut first);
        assert!(ours["args"]["activity"].is_object());
        assert_eq!(json_frame(&mut first_game)["evt"], "READY");
        // A second connection of the same application gets no status of the proxy's.
        let (mut second_game, mut second) = connect_game(&bridge, &discord);
        assert_eq!(json_frame(&mut second_game)["evt"], "READY");
        write_frame(&mut second_game, FRAME, &json!({ "cmd": "SET_ACTIVITY", "nonce": "g2", "args": { "activity": { "details": "x" } } })).unwrap();
        let theirs = json_frame(&mut second);
        assert_eq!(theirs["nonce"], "g2");
        let clear = json_frame(&mut first);
        assert_eq!(clear["cmd"], "SET_ACTIVITY");
        assert_eq!(clear["args"], json!({ "pid": std::process::id() }));
        drop(bridge);
        let _ = fs::remove_dir_all(dir);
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
