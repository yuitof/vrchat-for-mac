//! The executor process.
//!
//!   vfm-gpu-executor --link 3
//!       One guest context of the VM (ADR-0015): started by the vfm-gpu provider in
//!       vfm-vmm with the link socket as fd 3 (gpu/link/). Blobs arrive
//!       as descriptors; DXMT's unix side is VFM_DXMT_LIB. Host windows for the
//!       guest's swapchains are this process's (AppKit on the main thread).
//!   vfm-gpu-executor CONTROL_SHM ARENA_SHM ARENA_BYTES
//!   vfm-gpu-executor CONTROL_SHM BLOB_PREFIX --dxmt WINEMETAL_DYLIB
//!       Transport T1 (host tests, F2): named shared memory and a doorbell pipe on
//!       stdin. The second form serves protocol v1; blob n is BLOB_PREFIX<n>.
//!
//! Maps the named shared-memory objects created by the client, then serves the
//! ring whenever a doorbell byte arrives on stdin. Exits when stdin closes
//! (client gone) after releasing every object of the context.
//!
//! SPDX-License-Identifier: MIT
use std::cell::RefCell;
use std::collections::HashMap;
use std::io::Read;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use vfm_gpu_executor::{Blobs, Context, Keep, Region, shm};
use vfm_gpu_link as link;
use vfm_gpu_proto as p;

struct NamedBlobs(Vec<Region>);
impl Blobs for NamedBlobs {
    fn resolve(&self, blob: u32) -> Option<Region> {
        self.0.get(blob as usize).copied()
    }
}

/// Blobs mapped by name on first use (protocol v1 mode). An unregistered arena's
/// mapping goes when the last reference does (buffers built on it hold one), as
/// the provider does with destroyed blobs: a use after that faults here, in tests.
struct PrefixBlobs {
    prefix: String,
    ctrl: Region,
    mapped: RefCell<HashMap<u32, Arc<shm::Mapping>>>,
}
impl Blobs for PrefixBlobs {
    fn resolve(&self, blob: u32) -> Option<Region> {
        self.resolve_kept(blob).map(|(r, _)| r)
    }
    fn resolve_kept(&self, blob: u32) -> Option<(Region, Option<Keep>)> {
        if blob == 0 {
            return Some((self.ctrl, None));
        }
        if let Some(m) = self.mapped.borrow().get(&blob) {
            return Some((m.0, Some(m.clone() as Keep)));
        }
        let m = Arc::new(shm::Mapping(shm::map_existing(&format!("{}{}", self.prefix, blob))?));
        self.mapped.borrow_mut().insert(blob, m.clone());
        Some((m.0, Some(m as Keep)))
    }
    fn unregistered(&self, blob: u32) {
        self.mapped.borrow_mut().remove(&blob);
    }
}

#[repr(C)]
struct PollFd {
    fd: i32,
    events: i16,
    revents: i16,
}

unsafe extern "C" {
    fn poll(fds: *mut PollFd, n: u32, timeout_ms: i32) -> i32;
    fn objc_autoreleasePoolPush() -> *mut std::ffi::c_void;
    fn objc_autoreleasePoolPop(pool: *mut std::ffi::c_void);
}

fn serve<B: Blobs>(mut ctx: Context<B>) {
    let mut stdin = std::io::stdin().lock();
    let mut buf = [0u8; 64];
    // Messages published before host_idle was set got no doorbell: process them now.
    let pool = unsafe { objc_autoreleasePoolPush() };
    ctx.process();
    unsafe { objc_autoreleasePoolPop(pool) };
    loop {
        // Doorbell bytes on stdin; a 1 ms timeout also picks up deferred replies and
        // event notifications (this test executor has no waker).
        let mut pfd = PollFd { fd: 0, events: 1, revents: 0 }; // POLLIN
        let ready = unsafe { poll(&mut pfd, 1, 1) };
        if ready > 0 {
            match stdin.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
        }
        // Objects the executor keeps are retained in its tables; everything
        // autoreleased while processing a batch is drained here.
        let pool = unsafe { objc_autoreleasePoolPush() };
        ctx.process();
        unsafe { objc_autoreleasePoolPop(pool) };
    }
    eprintln!("vfm-gpu-executor: client gone; processed {} messages, rejected {}", ctx.processed, ctx.rejected);
}

/// Blobs the provider passed over the link (`--link` mode).
#[derive(Clone)]
struct LinkBlobs(Arc<LinkState>);
struct LinkState {
    sock: OwnedFd,
    blobs: Mutex<HashMap<u32, Arc<link::Mapping>>>,
    doorbell: Mutex<Option<OwnedFd>>,
}
impl LinkBlobs {
    /// Apply one provider message.
    fn apply(&self, m: link::Msg, fd: Option<OwnedFd>) {
        match m.kind {
            link::BLOB_ADD => match fd.as_ref().and_then(|f| link::map(f, m.size as usize)) {
                Some(r) => {
                    self.0.blobs.lock().unwrap().insert(m.blob, Arc::new(link::Mapping(r)));
                }
                None => eprintln!("vfm-gpu-executor: cannot map blob {}", m.blob),
            },
            link::BLOB_DROP => {
                self.0.blobs.lock().unwrap().remove(&m.blob);
            }
            link::DOORBELL => {
                if let Some(d) = fd {
                    unsafe { fcntl(d.as_raw_fd(), F_SETFL, O_NONBLOCK) };
                    *self.0.doorbell.lock().unwrap() = Some(d);
                }
            }
            _ => {}
        }
    }
    /// Apply every message the provider has sent already. False at the end of the link.
    fn drain(&self) -> bool {
        loop {
            let mut f = PollFd { fd: self.0.sock.as_raw_fd(), events: 1, revents: 0 };
            if unsafe { poll(&mut f, 1, 0) } <= 0 {
                return true;
            }
            match link::recv(self.0.sock.as_raw_fd()) {
                Some((m, fd)) => self.apply(m, fd),
                None => return false,
            }
        }
    }
}
impl Blobs for LinkBlobs {
    fn resolve(&self, blob: u32) -> Option<Region> {
        self.resolve_kept(blob).map(|(r, _)| r)
    }
    fn resolve_kept(&self, blob: u32) -> Option<(Region, Option<Keep>)> {
        let found = self.0.blobs.lock().unwrap().get(&blob).cloned();
        // The guest registers an arena only after the blob exists, and the provider
        // sends the blob before the guest's call returns: a blob not seen yet is on
        // the link (doorbells come through another channel and may arrive first).
        let m = match found {
            Some(m) => m,
            None => {
                self.drain();
                self.0.blobs.lock().unwrap().get(&blob)?.clone()
            }
        };
        Some((m.0, Some(m as Keep)))
    }
}

const F_SETFL: i32 = 4;
const O_NONBLOCK: i32 = 0x0004;

unsafe extern "C" {
    fn pipe(fds: *mut i32) -> i32;
    fn read(fd: i32, buf: *mut std::ffi::c_void, n: usize) -> isize;
    fn write(fd: i32, buf: *const std::ffi::c_void, n: usize) -> isize;
    fn fcntl(fd: i32, cmd: i32, ...) -> i32;
    fn vfmx_app_run();
}

/// After the last message, how long the ring is still polled (no doorbell needed).
const POLL_WINDOW: Duration = Duration::from_micros(500);

/// Process the ring inside an autorelease pool (DXMT returns autoreleased objects).
fn process<B: Blobs>(ex: &mut Context<B>) -> usize {
    let pool = unsafe { objc_autoreleasePoolPush() };
    let n = ex.process();
    unsafe { objc_autoreleasePoolPop(pool) };
    n
}

/// Serve one guest context over the link until the provider closes it.
fn serve_link(sock: OwnedFd) {
    let fd = sock.as_raw_fd();
    let blobs = LinkBlobs(Arc::new(LinkState { sock, blobs: Mutex::default(), doorbell: Mutex::default() }));
    // Events and deferred replies (other threads) wake this loop through a pipe.
    let mut wake_pipe = [0i32; 2];
    assert_eq!(unsafe { pipe(wake_pipe.as_mut_ptr()) }, 0, "pipe");
    unsafe { fcntl(wake_pipe[0], F_SETFL, O_NONBLOCK) };
    unsafe { fcntl(wake_pipe[1], F_SETFL, O_NONBLOCK) };
    let wake_w = wake_pipe[1];
    let mut executor: Option<Context<LinkBlobs>> = None;
    loop {
        let bell = blobs.0.doorbell.lock().unwrap().as_ref().map_or(-1, |d| d.as_raw_fd()); // poll ignores -1
        let mut fds = [
            PollFd { fd, events: 1, revents: 0 },
            PollFd { fd: wake_pipe[0], events: 1, revents: 0 },
            PollFd { fd: bell, events: 1, revents: 0 },
        ];
        let ready = unsafe { poll(fds.as_mut_ptr(), 3, 100) };
        let mut kicked = ready == 0; // the timeout also looks at the ring (safety net)
        for (i, f) in [(1, wake_pipe[0]), (2, bell)] {
            if ready > 0 && fds[i].revents != 0 {
                let mut b = [0u8; 256];
                while unsafe { read(f, b.as_mut_ptr() as *mut _, b.len()) } > 0 {}
                kicked = true;
            }
        }
        if ready > 0 && fds[0].revents != 0 {
            if !blobs.drain() {
                break; // provider gone: tear down
            }
            kicked = true;
        }
        if executor.is_none() && blobs.resolve(0).is_some() {
            executor = start(&blobs, wake_w);
        }
        let Some(ex) = executor.as_mut() else { continue };
        if !kicked {
            continue;
        }
        // Process, then keep polling the ring for a short while: back-to-back messages
        // then need no doorbell (clients skip it while host_idle == 0). The control
        // blob stays mapped: the executor holds a reference to it.
        let ctrl = blobs.resolve(0).expect("control blob");
        let idle = unsafe { &*(ctrl.ptr.add(vfm_gpu_proto::OFF_RING_CTRL + 136) as *const AtomicU32) };
        idle.store(0, Ordering::SeqCst);
        let until = Instant::now() + POLL_WINDOW;
        loop {
            if process(ex) > 0 {
                link::send(fd, link::Msg { kind: link::WAKE, ..Default::default() }, None);
                continue;
            }
            if Instant::now() >= until {
                break;
            }
            std::hint::spin_loop();
        }
        idle.store(1, Ordering::SeqCst);
        // Dekker handshake with the client (head store, then host_idle load).
        std::sync::atomic::fence(Ordering::SeqCst);
        process(ex);
        link::send(fd, link::Msg { kind: link::WAKE, ..Default::default() }, None);
    }
    // The provider closed the link (the guest context ended): release everything.
    drop(executor);
}

/// The executor for a context whose control blob just arrived.
fn start(blobs: &LinkBlobs, wake_w: i32) -> Option<Context<LinkBlobs>> {
    let ctrl = blobs.resolve(0)?;
    let mut ex = Context::new(ctrl, blobs.clone())?;
    match std::env::var("VFM_DXMT_LIB").ok().and_then(|p| vfm_gpu_executor::v1::Dxmt::load(&p)) {
        Some(dxmt) => ex.enable_v1(
            dxmt,
            Some(Box::new(move || {
                unsafe { write(wake_w, [1u8].as_ptr() as *const _, 1) };
            })),
        ),
        None => eprintln!("vfm-gpu-executor: VFM_DXMT_LIB not loadable; protocol v1 disabled"),
    }
    Some(ex)
}

/// The app bundle whose `Contents/MacOS` is `exe_dir`, if it is in one.
fn app_bundle(exe_dir: &std::path::Path) -> Option<&std::path::Path> {
    let bundle = exe_dir.parent()?.parent()?;
    (exe_dir.ends_with("Contents/MacOS") && bundle.extension()? == "app").then_some(bundle)
}

/// The executor's sandbox (macOS Seatbelt), entered before it maps any guest memory
/// or loads DXMT. Metal, the window server and AppKit need a large part of the
/// system, so it starts from the system's defaults and takes away what a
/// compromised executor could misuse:
/// - the user's files: nothing in the home folder (documents, keychains, this
///   repository with the VM's disk image and Steam login) except preferences and
///   fonts AppKit reads, its own app bundle (or binaries) and DXMT, the shader cache and window state;
/// - writes outside the shader cache, window state and the system's temporary/cache folders, and in the
///   folder there that the launcher and the VMM share for the sound's settings and levels;
/// - starting programs, and the network, except the input port on loopback.
///
/// VFM_GPU_NO_SANDBOX=1 runs without it (debugging).
fn enter_sandbox() {
    unsafe extern "C" {
        fn sandbox_init(profile: *const std::ffi::c_char, flags: u64, errorbuf: *mut *mut std::ffi::c_char) -> i32;
    }
    let canon = |p: std::path::PathBuf| p.canonicalize().unwrap_or(p);
    let home = canon(std::env::var("HOME").unwrap_or_default().into());
    // SBPL string literals: these paths come from this process's own environment.
    let q = |p: &std::path::Path| format!("{:?}", p.to_string_lossy());
    let mut window_state_rule = String::new();
    if std::env::var_os("VFM_WINDOW_READY_EVENT").is_some() {
        let directory = home.join("Library/Application Support/VRChat for Mac/Window State");
        match std::fs::create_dir_all(&directory) {
            Ok(()) => {
                // SAFETY: this runs before the executor starts its AppKit or rendering threads.
                unsafe { std::env::set_var("VFM_GAME_WINDOW_STATE_PATH", directory.join("game.plist")) };
                let directory = q(&directory);
                window_state_rule = format!("(allow file-read* file-write* (subpath {directory}))");
            }
            Err(error) => eprintln!("vfm-gpu-executor: cannot create the window state directory: {error}"),
        }
    }
    if std::env::var_os("VFM_GPU_NO_SANDBOX").is_some() {
        eprintln!("vfm-gpu-executor: running without a sandbox (VFM_GPU_NO_SANDBOX)");
        return;
    }
    let exe_dir = canon(std::env::current_exe().expect("executable").parent().unwrap().to_path_buf());
    // Metal and AppKit look up the main bundle, and Metal crashes when it cannot be read.
    let own_dir = app_bundle(&exe_dir).unwrap_or(&exe_dir);
    let dxmt_dir = std::env::var("VFM_DXMT_LIB")
        .ok()
        .map(|p| canon(p.into()))
        .and_then(|p| p.parent().map(|d| d.to_path_buf()))
        .unwrap_or_else(|| exe_dir.clone());
    // The sidebar reads the levels. Truncating the file would crash the processes that map it.
    let audio_rule = std::env::var_os("VFM_AUDIO_LEVELS")
        .map(|p| canon(p.into()))
        .and_then(|p| p.parent().map(|d| format!("(deny file-write* (subpath {}))", q(d))))
        .unwrap_or_default();
    let cache = home.join("Library/Caches/vfm");
    let _ = std::fs::create_dir_all(&cache);
    let profile = format!(
        r#"(version 1)
(allow default)
(deny file-read* file-write* (subpath {home}))
(allow file-read* (subpath {prefs}) (subpath {fonts}) (subpath {own}) (subpath {dxmt}))
(allow file-read* file-write* (subpath {cache}))
(deny file-write* (subpath "/"))
(allow file-write* (subpath {cache}) (subpath "/private/var/folders") (literal "/dev/null"))
{window_state_rule}
{audio_rule}
(deny process-exec* process-fork)
(deny network*)
(allow network-outbound (remote unix-socket))
"#,
        home = q(&home),
        prefs = q(&home.join("Library/Preferences")),
        fonts = q(&home.join("Library/Fonts")),
        own = q(own_dir),
        dxmt = q(&dxmt_dir),
        cache = q(&cache),
    );
    let c = std::ffi::CString::new(profile).unwrap();
    let mut err: *mut std::ffi::c_char = std::ptr::null_mut();
    if unsafe { sandbox_init(c.as_ptr(), 0, &mut err) } != 0 {
        let msg = if err.is_null() { String::new() } else { unsafe { std::ffi::CStr::from_ptr(err) }.to_string_lossy().into_owned() };
        // Refuse to run unconfined: the provider then reports the context as lost.
        eprintln!("vfm-gpu-executor: cannot enter the sandbox: {msg}");
        std::process::exit(78);
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() == 3 && args[1] == "--link" {
        let fd: i32 = args[2].parse().expect("--link FD");
        enter_sandbox();
        // SAFETY: the provider passed us this descriptor (fd 3).
        let sock = unsafe { OwnedFd::from_raw_fd(fd) };
        // Windows need AppKit on the main thread: the executor runs on another one.
        unsafe { std::env::set_var("VFM_APP_LOOP", "1") };
        std::thread::Builder::new()
            .name("vfm-gpu-executor".into())
            .spawn(move || {
                serve_link(sock);
                std::process::exit(0);
            })
            .expect("executor thread");
        unsafe { vfmx_app_run() };
        return;
    }
    if args.len() == 5 && args[3] == "--dxmt" {
        let ctrl = shm::map_existing(&args[1]).expect("map control blob");
        let blobs = PrefixBlobs { prefix: args[2].clone(), ctrl, mapped: RefCell::new(HashMap::new()) };
        let mut ctx = Context::new(ctrl, blobs).expect("Metal device");
        let dxmt = vfm_gpu_executor::v1::Dxmt::load(&args[4]).expect("load DXMT's Unix-side Metal library");
        ctx.enable_v1(dxmt, None);
        serve(ctx);
        return;
    }
    if args.len() != 4 {
        eprintln!("usage: vfm-gpu-executor CONTROL_SHM ARENA_SHM ARENA_BYTES");
        std::process::exit(2);
    }
    let arena_len: usize = args[3].parse().expect("ARENA_BYTES");
    let ctrl = shm::map(&args[1], p::CONTROL_BLOB_BYTES as usize, false).expect("map control blob");
    let arena = shm::map(&args[2], arena_len, false).expect("map arena");
    let ctx = Context::new(ctrl, NamedBlobs(vec![ctrl, arena])).expect("Metal device");
    serve(ctx);
}

#[cfg(test)]
mod tests {
    use super::app_bundle;
    use std::path::Path;

    #[test]
    fn app_bundle_is_only_the_app_around_the_executable() {
        let bundle = |p: &'static str| app_bundle(Path::new(p)).map(|b| b.to_str().unwrap());
        assert_eq!(bundle("/Users/a/Apps/VRChat.app/Contents/MacOS"), Some("/Users/a/Apps/VRChat.app"));
        assert_eq!(bundle("/Users/a/vrchat-for-mac/build/bin"), None);
        assert_eq!(bundle("/Users/a/Contents/MacOS"), None);
        assert_eq!(bundle("/Users/a/VRChat.app/Contents/Helpers"), None);
        assert_eq!(bundle("/"), None);
    }
}
