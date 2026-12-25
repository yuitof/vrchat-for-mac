//! vfm-vmm: boots the VRChat for Mac guest with libkrun on Hypervisor.framework.
//!
//! Devices: external kernel, root disk (virtio-blk), virtio console on the
//! launching terminal, virtio-net on user-mode NAT (libslirp; TSI is not used
//! because Steam inspects its loopback TCP connections with lsof, which cannot
//! see TSI sockets), a virtio-gpu device (2D scanout, plus the vfm-gpu context
//! through the provider), vsock audio, webcam and Discord services, and a virtio-balloon that only does free
//! page reporting (freed guest memory goes back to macOS).
//!
//! SPDX-License-Identifier: MIT

use krun::DeviceManager;
use std::io;
use std::os::fd::{AsFd, FromRawFd, OwnedFd};
use std::process::{Command, exit};

mod camera;
mod discord;
mod pointer;

struct Args {
    kernel: String,
    disk: String,
    disk_capacity_gib: Option<u64>,
    shared_directory: Option<String>,
    screenshots_directory: Option<String>,
    cpus: u8,
    ram_mib: u32,
    cmdline_extra: Vec<String>,
    selftest: bool,
    net: bool,
    gpu: bool,
    snd: bool,
    audio_settings: Option<String>,
    discord: bool,
    camera: Option<String>,
    camera_devices: Vec<camera::Device>,
    camera_quality: Option<camera::Quality>,
    camera_settings: Option<String>,
    camera_permission: Option<String>,
    forwards: Vec<String>,
    vnc: bool,
    dev_ssh: bool,
    ssh_authorized_key: Option<String>,
    update_image: Option<String>,
    geometry: Option<String>,
    gpu_provider: Option<String>,
}

const USAGE: &str = "usage: vfm-vmm --kernel IMAGE --disk system.img [--cpus N] [--ram-mib N]
               [--selftest] [--no-net] [--no-gpu] [--no-snd] [--no-discord] [--cmdline 'extra kernel args']
               [--forward GUEST_PORT:HOST_PORT]... [--vnc] [--geometry WxH] [--dev-ssh]
               [--ssh-authorized-key FILE] [--update-image FILE]
               [--share DIRECTORY] [--screenshots DIRECTORY] [--camera SOURCE]

  --vnc  start the development desktop; VNC on the Mac at 127.0.0.1:5905 with a
         random per-boot password (printed below)
  --geometry WxH  guest desktop size (default: fit the connected displays)
  --dev-ssh  development only: guest sshd (127.0.0.1, key auth) at 127.0.0.1:2222
  --ssh-authorized-key FILE  OpenSSH public key the guest authorizes for user vfm, passed on
                     the kernel command line (prebuilt images carry no key)
  --update-image FILE  attach a newer system.img read-only as /dev/vdb, for updating the root disk
  --disk-capacity-gib N  extend the sparse root disk to at least N GiB before boot
  --share DIRECTORY  expose an explicit host directory read/write as virtio-fs tag vfm-share
  --screenshots DIRECTORY  expose the Mac screenshot folder as virtio-fs tag vfm-screenshots
  --camera SOURCE  Mac webcam (default, device index, or uid:<device ID>); test-pattern for development
  --camera-device SOURCE NAME  expose a named device in the guest camera list; repeat per device
  --camera-quality LEVEL  low, balanced, or high for the guest camera list
  --camera-settings FILE  read live quality changes from the macOS launcher
  --camera-permission SOCKET  request camera authorization from the macOS launcher
  --gpu-provider LIB  vfm-gpu context provider (default: libvfm_gpu_provider.dylib
                      next to vfm-vmm, if present)
  --no-snd  disable Mac audio forwarding
  --audio-settings FILE  read live changes to the game's volume and the microphone's processing
                         from the macOS launcher (audio/src/settings.rs)
  --no-discord  disable the game's Discord Rich Presence on the Mac";

/// VNC port on the Mac for the development desktop (guest 5900).
const INPUT_PORT: u32 = 7002;
const VNC_HOST_PORT: u16 = 5905;
const BYTES_PER_GIB: u64 = 1 << 30;

fn parse_args() -> Args {
    let host = Host::current();
    let mut a = Args {
        kernel: String::new(),
        disk: String::new(),
        disk_capacity_gib: None,
        shared_directory: None,
        screenshots_directory: None,
        cpus: host.default_cpus(),
        ram_mib: host.default_ram_mib(),
        cmdline_extra: Vec::new(),
        selftest: false,
        net: true,
        gpu: true,
        snd: true,
        audio_settings: None,
        discord: true,
        camera: None,
        camera_devices: Vec::new(),
        camera_quality: None,
        camera_settings: None,
        camera_permission: None,
        forwards: Vec::new(),
        vnc: false,
        dev_ssh: false,
        ssh_authorized_key: None,
        update_image: None,
        gpu_provider: None,
        geometry: None,
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        let mut value = |name: &str| {
            it.next().unwrap_or_else(|| {
                eprintln!("{name} needs a value\n{USAGE}");
                exit(2)
            })
        };
        match arg.as_str() {
            "--kernel" => a.kernel = value("--kernel"),
            "--disk" => a.disk = value("--disk"),
            "--disk-capacity-gib" => {
                let capacity: u64 = value("--disk-capacity-gib")
                    .parse()
                    .unwrap_or_else(|_| bad("--disk-capacity-gib"));
                if !(1..=i64::MAX as u64 / BYTES_PER_GIB).contains(&capacity) {
                    bad("--disk-capacity-gib");
                }
                a.disk_capacity_gib = Some(capacity);
            }
            "--share" => a.shared_directory = Some(value("--share")),
            "--screenshots" => a.screenshots_directory = Some(value("--screenshots")),
            "--cpus" => a.cpus = value("--cpus").parse().unwrap_or_else(|_| bad("--cpus")),
            "--ram-mib" => a.ram_mib = value("--ram-mib").parse().unwrap_or_else(|_| bad("--ram-mib")),
            "--cmdline" => a.cmdline_extra.push(value("--cmdline")),
            "--selftest" => a.selftest = true,
            "--no-net" => a.net = false,
            "--no-gpu" => a.gpu = false,
            "--no-snd" => a.snd = false,
            "--audio-settings" => a.audio_settings = Some(value("--audio-settings")),
            "--no-discord" => a.discord = false,
            "--camera" => a.camera = Some(camera_source(value("--camera"), "--camera")),
            "--camera-device" => {
                let source = camera_source(value("--camera-device"), "--camera-device");
                let name = value("--camera-device");
                if a.camera_devices.len() == camera::MAX_DEVICES || name.trim().is_empty() {
                    bad("--camera-device");
                }
                a.camera_devices.push(camera::Device { source, name });
            }
            "--camera-quality" => {
                a.camera_quality = Some(camera::Quality::parse(&value("--camera-quality"))
                    .unwrap_or_else(|| bad("--camera-quality")));
            }
            "--camera-settings" => a.camera_settings = Some(value("--camera-settings")),
            "--camera-permission" => a.camera_permission = Some(value("--camera-permission")),
            "--forward" => a.forwards.push(value("--forward")),
            "--vnc" => a.vnc = true,
            "--dev-ssh" => a.dev_ssh = true,
            "--ssh-authorized-key" => a.ssh_authorized_key = Some(value("--ssh-authorized-key")),
            "--update-image" => a.update_image = Some(value("--update-image")),
            "--gpu-provider" => a.gpu_provider = Some(value("--gpu-provider")),
            "--geometry" => a.geometry = Some(value("--geometry")),
            "-h" | "--help" => {
                println!("{USAGE}");
                exit(0)
            }
            other => {
                eprintln!("unknown argument {other}\n{USAGE}");
                exit(2)
            }
        }
    }
    if a.kernel.is_empty() || a.disk.is_empty() {
        eprintln!("{USAGE}");
        exit(2)
    }
    if a.audio_settings.is_some() && !a.snd {
        bad("--audio-settings");
    }
    if a.camera.is_some() && !a.camera_devices.is_empty() {
        bad("--camera-device");
    }
    if a.camera_quality.is_some() && a.camera_devices.is_empty() {
        bad("--camera-quality");
    }
    if a.camera_settings.is_some() && a.camera_devices.is_empty() {
        bad("--camera-settings");
    }
    if !host.cpus().contains(&(a.cpus as u64)) {
        eprintln!("--cpus must be between 1 and {}, the processors of this Mac", host.cpus().end());
        exit(2)
    }
    if !host.ram_mib().contains(&(a.ram_mib as u64)) {
        eprintln!("--ram-mib must be between {} and {} on this Mac ({} MiB, {} MiB kept for macOS)",
            host.ram_mib().start(), host.ram_mib().end(), host.memory_mib, HOST_RESERVE_MIB);
        exit(2)
    }
    a
}

fn camera_source(source: String, arg: &str) -> String {
    let named = source.strip_prefix("uid:").is_some_and(|id| {
        !id.is_empty() && id.len() <= 256 && !id.chars().any(char::is_control)
    });
    let indexed = source.bytes().all(|byte| byte.is_ascii_digit()) && source.parse::<i32>().is_ok();
    if !named && !indexed && !matches!(source.as_str(), "default" | "test-pattern") {
        bad(arg);
    }
    source
}

/// The kernel parameter value for an OpenSSH public key file: TYPE:BASE64, without the comment.
/// The guest (vfm-ssh-key.service) writes it back as an authorized_keys line.
fn ssh_key_parameter(path: &str) -> String {
    const TYPES: [&str; 6] = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384",
        "ecdsa-sha2-nistp521", "sk-ssh-ed25519@openssh.com", "ssh-rsa"];
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| fail("read SSH public key", e));
    let mut fields = text.split_whitespace();
    let (Some(kind), Some(key)) = (fields.next(), fields.next()) else { bad("--ssh-authorized-key") };
    let base64 = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=');
    if !TYPES.contains(&kind) || key.len() > 2048 || !key.bytes().all(base64) || text.lines().count() != 1 {
        bad("--ssh-authorized-key");
    }
    format!("{kind}:{key}")
}

fn bad(name: &str) -> ! {
    eprintln!("invalid value for {name}\n{USAGE}");
    exit(2)
}

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGGetActiveDisplayList(max: u32, displays: *mut u32, count: *mut u32) -> i32;
    fn CGDisplayCopyDisplayMode(display: u32) -> *mut std::ffi::c_void;
    fn CGDisplayModeGetPixelWidth(mode: *mut std::ffi::c_void) -> usize;
    fn CGDisplayModeGetPixelHeight(mode: *mut std::ffi::c_void) -> usize;
    fn CGDisplayModeRelease(mode: *mut std::ffi::c_void);
}

// libnotify, part of libSystem.
unsafe extern "C" {
    fn notify_register_check(name: *const std::ffi::c_char, token: *mut i32) -> u32;
    fn notify_check(token: i32, check: *mut i32) -> u32;
    fn notify_cancel(token: i32) -> u32;
}

/// Unmutes the Mac audio output when the host posts `event`, or at once if it cannot listen.
fn unmute_audio_on(event: String) {
    std::thread::spawn(move || {
        let mut token = 0;
        let registered = std::ffi::CString::new(event)
            .is_ok_and(|name| unsafe { notify_register_check(name.as_ptr(), &mut token) } == 0);
        if registered {
            let mut posted = 0;
            // The first check after registering always reports a change.
            unsafe { notify_check(token, &mut posted) };
            loop {
                std::thread::sleep(std::time::Duration::from_millis(100));
                if unsafe { notify_check(token, &mut posted) } != 0 || posted != 0 {
                    break;
                }
            }
            unsafe { notify_cancel(token) };
        }
        vfm_audio::set_output_muted(false);
    });
}

fn desktop_geometry() -> String {
    let (mut width, mut height) = (1920, 1080);
    let mut displays = [0u32; 32];
    let mut count = 0;
    // SAFETY: Core Graphics writes at most displays.len() IDs. Each non-null mode
    // is owned by this call and released after reading its dimensions.
    unsafe {
        if CGGetActiveDisplayList(displays.len() as u32, displays.as_mut_ptr(), &mut count) == 0 {
            for display in displays.into_iter().take(count as usize) {
                let mode = CGDisplayCopyDisplayMode(display);
                if !mode.is_null() {
                    // Leave room for Wine and X11 window decorations.
                    width = width.max(CGDisplayModeGetPixelWidth(mode) + 64);
                    height = height.max(CGDisplayModeGetPixelHeight(mode) + 64);
                    CGDisplayModeRelease(mode);
                }
            }
        }
    }
    format!("{width}x{height}")
}

fn startup_display_layout() -> Option<String> {
    use std::fmt::Write;

    let mut packet = [0u8; 256];
    // SAFETY: This runs on the main thread. The collector bounds writes by
    // packet.len(), and a null destination requests topology without a window.
    let length = unsafe { vfm_display_layout(0, packet.as_mut_ptr(), packet.len(), std::ptr::null_mut()) };
    let bytes = packet.get(..length).filter(|bytes| !bytes.is_empty())?;
    let mut label = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        write!(label, "{byte:02x}").unwrap();
    }
    Some(label)
}

fn sysctl_u64(name: &str) -> Option<u64> {
    let out = Command::new("/usr/sbin/sysctl").args(["-n", name]).output().ok()?;
    String::from_utf8(out.stdout).ok()?.trim().parse().ok()
}

/// This Mac's processors and memory, and the VM sizes they allow. The app applies the same
/// rules (app/HostResources.swift); a size the Mac cannot provide is refused.
struct Host {
    logical: u64,
    performance: u64,
    memory_mib: u64,
}

/// Memory kept for macOS, the GPU executor and Metal resources, which live outside the guest.
const HOST_RESERVE_MIB: u64 = 4096;

impl Host {
    fn current() -> Host {
        let logical = sysctl_u64("hw.activecpu").or_else(|| sysctl_u64("hw.ncpu")).unwrap_or(4).max(1);
        let performance = sysctl_u64("hw.perflevel0.physicalcpu").unwrap_or(logical).clamp(1, logical);
        let memory_mib = (sysctl_u64("hw.memsize").unwrap_or(8 << 30) >> 20).max(1);
        Host { logical, performance, memory_mib }
    }

    fn cpus(&self) -> std::ops::RangeInclusive<u64> {
        1..=self.logical.min(u8::MAX as u64)
    }

    /// Development runs may use tiny guests. The app's minimum is 8 GiB, also on a Mac with 8 GB.
    fn ram_mib(&self) -> std::ops::RangeInclusive<u64> {
        128..=self.memory_mib.saturating_sub(HOST_RESERVE_MIB).max(8192)
    }

    /// Two performance cores left to macOS and the GPU executor, between 6 and 8 vCPUs
    /// (VRChat did not start with 4). Smaller values stay possible for development guests.
    fn default_cpus(&self) -> u8 {
        clamp(self.performance.saturating_sub(2).clamp(6, 8), self.cpus()) as u8
    }

    /// 24 GiB, or 32 on a Mac with more than 64 GB. Smaller Macs get 16 or 8 GiB, so that macOS and Metal
    /// have 8 GiB, or what there is.
    fn default_ram_mib(&self) -> u32 {
        // VRChat in a busy instance uses 12 GB and more (the guest's OOM killer ended it at 16).
        let most = if self.memory_mib > 65536 { 32768 } else { 24576 };
        [most, 16384].into_iter().find(|&mib| mib + 8192 <= self.memory_mib).unwrap_or(8192) as u32
    }
}

fn clamp(value: u64, range: std::ops::RangeInclusive<u64>) -> u64 {
    value.clamp(*range.start(), *range.end())
}

/// Eight random characters from [A-Za-z0-9] (VNC passwords are at most 8 bytes).
fn random_password() -> String {
    use std::io::Read;
    const ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
    let mut bytes = [0u8; 8];
    std::fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .unwrap_or_else(|e| fail("urandom", e));
    bytes.iter().map(|b| ALPHABET[*b as usize % ALPHABET.len()] as char).collect()
}

unsafe extern "C" {
    fn vfm_display_layout(selected: u32, packet: *mut u8, capacity: usize, destination: *mut u64) -> usize;
    fn vfm_net_socketpair(fds: *mut i32) -> i32;
    fn vfm_net_start(vm_fd: i32, forwards: *const u16, nforwards: i32) -> i32;

}

/// virtio-net on user-mode NAT (libslirp, src/net_slirp.c): guest 10.0.2.15,
/// gateway 10.0.2.2, DNS 10.0.2.3; `forwards` are (guest_port, host_port) TCP
/// forwards listening on the Mac's 127.0.0.1 only.
fn net_device(forwards: &[(u16, u16)]) -> krun::NetDevice {
    let mut fds = [-1i32; 2];
    if unsafe { vfm_net_socketpair(fds.as_mut_ptr()) } != 0 {
        fail("net", io::Error::last_os_error());
    }
    let flat: Vec<u16> = forwards.iter().flat_map(|&(g, h)| [g, h]).collect();
    if unsafe { vfm_net_start(fds[1], flat.as_ptr(), forwards.len() as i32) } != 0 {
        fail("net", "libslirp start failed");
    }
    // SAFETY: fds[0] is a fresh socket from socketpair; ownership moves to libkrun.
    let vm_end = unsafe { OwnedFd::from_raw_fd(fds[0]) };
    // Locally administered unicast MAC.
    let mac = [0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee];
    // No offloads: frames carry no vnet header, so checksum/TSO metadata could not reach slirp.
    krun::NetDevice::new_unixgram_fd("net0", vm_end, &mac, 0, krun::NetFlags::empty())
        .unwrap_or_else(|e| fail("net device", e))
}

fn parse_forward(spec: &str) -> (u16, u16) {
    let parsed = spec
        .split_once(':')
        .and_then(|(g, h)| Some((g.parse().ok()?, h.parse().ok()?)));
    parsed.unwrap_or_else(|| bad("--forward"))
}

fn fail(what: &str, e: impl std::fmt::Display) -> ! {
    eprintln!("vfm-vmm: {what}: {e}");
    exit(1)
}

fn main() {
    let args = parse_args();

    // Keep the lock until libkrun exits so a second launcher cannot open the
    // same writable guest image concurrently.
    let disk_lock = std::fs::OpenOptions::new().read(true).write(true).open(&args.disk)
        .unwrap_or_else(|e| fail("open root disk", e));
    disk_lock.try_lock().unwrap_or_else(|e| fail("lock root disk", e));

    let mut cmdline = vec![
        "console=hvc0".to_string(),
        "root=/dev/vda".into(),
        "rootfstype=ext4".into(),
        "rw".into(),
        "init=/usr/lib/systemd/systemd".into(),
        "quiet".into(),
        "loglevel=4".into(),
    ];
    if args.net {
        // libslirp's DNS proxy forwards to the Mac's resolvers.
        cmdline.push("vfm.dns=10.0.2.3".into());
    }
    if args.selftest {
        cmdline.push("vfm.selftest".into());
    }
    if args.snd {
        cmdline.push("vfm.audio".into());
    }
    if args.discord {
        cmdline.push("vfm.discord".into());
    }
    let camera_catalog = !args.camera_devices.is_empty();
    if args.camera.is_some() || camera_catalog {
        cmdline.push("vfm.camera".into());
    }
    if camera_catalog {
        cmdline.push("vfm.camera.catalog".into());
    }
    if let Some(path) = &args.ssh_authorized_key {
        cmdline.push(format!("vfm.ssh_key={}", ssh_key_parameter(path)));
    }
    let window_input = args.vnc.then(|| {
        let endpoint = pointer::Endpoint::start().unwrap_or_else(|e| fail("start virtual input", e));
        // SAFETY: before starting the display and network services. Both paths are host-local.
        unsafe {
            std::env::set_var("VFM_VIRTIO_INPUT_EVENTS", endpoint.events_path());
            std::env::set_var("VFM_VIRTIO_INPUT_CONTROL", endpoint.control_path());
        }
        cmdline.push("vfm.virtio_input".into());
        endpoint
    });

    let launcher_password = std::env::var_os("VFM_VNC_PASSWORD");
    // SAFETY: still single-threaded. The desktop password is only for this VM.
    unsafe { std::env::remove_var("VFM_VNC_PASSWORD") };
    let vnc_password = args.vnc.then(|| match launcher_password.as_ref() {
        Some(password) => password
            .to_str()
            .filter(|s| s.len() == 8 && s.bytes().all(|b| b.is_ascii_alphanumeric()))
            .unwrap_or_else(|| bad("VFM_VNC_PASSWORD"))
            .to_owned(),
        None => random_password(),
    });
    if let Some(pass) = &vnc_password {
        let geometry = args.geometry.as_deref().map(str::to_owned).unwrap_or_else(desktop_geometry);
        if !geometry.chars().all(|c| c.is_ascii_digit() || c == 'x') {
            bad("--geometry");
        }
        cmdline.push(format!("vfm.vncpass={pass}"));
        cmdline.push(format!("vfm.geometry={geometry}"));
        if args.geometry.is_none() && let Some(layout) = startup_display_layout() {
            cmdline.push(format!("vfm.displays={layout}"));
        }
    }
    cmdline.extend(args.cmdline_extra.iter().cloned());
    let cmdline = cmdline.join(" ");

    krun::init_log(None, krun::LogLevel::Warn, krun::LogStyle::Auto, krun::LogOptions::empty())
        .unwrap_or_else(|e| fail("init_log", e));

    let payload = krun::Payload::load_external(&args.kernel, krun::KernelFormat::Raw, None, &cmdline)
        .unwrap_or_else(|e| fail("load kernel", e));

    let mut devices = krun::MmioDeviceManager::new();

    if let Some(capacity_gib) = args.disk_capacity_gib {
        let metadata = disk_lock.metadata().unwrap_or_else(|e| fail("inspect root disk", e));
        if !metadata.is_file() {
            fail("expand root disk", "expected a raw disk image file");
        }
        let bytes = capacity_gib * BYTES_PER_GIB;
        if bytes > metadata.len() {
            disk_lock.set_len(bytes).unwrap_or_else(|e| fail("expand root disk", e));
            disk_lock.sync_all().unwrap_or_else(|e| fail("sync expanded root disk", e));
            eprintln!("vfm-vmm: expanded raw root disk to {capacity_gib} GiB");
        }
    }
    let disk = krun::BlockDevice::new("root", &args.disk, krun::DiskFormat::Raw)
        .unwrap_or_else(|e| fail("root disk", e));
    devices.add(disk);

    if let Some(path) = &args.update_image {
        let mut update = krun::BlockDevice::new("update", path, krun::DiskFormat::Raw)
            .unwrap_or_else(|e| fail("update image", e));
        update.set_read_only(true);
        devices.add(update);
    }

    if let Some(path) = &args.shared_directory {
        if !std::path::Path::new(path).is_dir() {
            bad("--share");
        }
        let share = krun::FsDevice::new("vfm-share", path)
            .unwrap_or_else(|e| fail("shared directory", e));
        devices.add(share);
    }

    if let Some(path) = &args.screenshots_directory {
        if !std::path::Path::new(path).is_dir() {
            bad("--screenshots");
        }
        let mut share = krun::FsDevice::new("vfm-screenshots", path)
            .unwrap_or_else(|e| fail("screenshots directory", e));
        share
            .set_permission_semantics(krun::PermissionSemantics::LinuxSimplifiedFixedOwner)
            .and_then(|()| share.set_fixed_owner(1000, 1000))
            .unwrap_or_else(|e| fail("screenshots permissions", e));
        devices.add(share);
    }

    // 'static: the VM (holding these) may run on its own thread for the process' life
    let stdin: &'static io::Stdin = Box::leak(Box::new(io::stdin()));
    let stdout: &'static io::Stdout = Box::leak(Box::new(io::stdout()));
    let stderr: &'static io::Stderr = Box::leak(Box::new(io::stderr()));
    let mut console = krun::ConsoleDevice::builder();
    console
        .add_default_console(Some(stdin.as_fd()), Some(stdout.as_fd()), Some(stderr.as_fd()))
        .unwrap_or_else(|e| fail("console", e));
    devices.add(console.build().unwrap_or_else(|e| fail("console", e)));

    if args.net {
        let mut forwards: Vec<(u16, u16)> = args.forwards.iter().map(|f| parse_forward(f)).collect();
        if args.vnc {
            forwards.push((5900, VNC_HOST_PORT));
        }
        if args.dev_ssh {
            forwards.push((22, 2222));
        }
        devices.add(net_device(&forwards));
    }

    if let Some(endpoint) = &window_input {
        devices.add(endpoint.device().unwrap_or_else(|e| fail("attach virtual input", e)));
    }

    if args.gpu {
        // libkrun loads the vfm-gpu context provider (patches/libkrun/0001) from this
        // variable when the GPU device is created.
        let provider = args.gpu_provider.clone().or_else(|| {
            let exe = std::env::current_exe().ok()?;
            let lib = exe.parent()?.join("libvfm_gpu_provider.dylib");
            lib.exists().then(|| lib.to_string_lossy().into_owned())
        });
        if let Some(lib) = &provider {
            // SAFETY: single-threaded at this point (before libkrun starts its threads).
            unsafe { std::env::set_var("KRUN_GPU_CONTEXT_PROVIDER", lib) };
            eprintln!("vfm-vmm: vfm-gpu provider {lib}");
            // DXMT's unix side for protocol v1, without the shader compiler (that runs in
            // the guest): scripts/build-dxmt-host.sh, next to the provider.
            if std::env::var_os("VFM_DXMT_LIB").is_none() {
                let dxmt = std::path::Path::new(lib).with_file_name("winemetal_noairconv.dylib");
                if dxmt.exists() {
                    // SAFETY: as above.
                    unsafe { std::env::set_var("VFM_DXMT_LIB", &dxmt) };
                    eprintln!("vfm-vmm: DXMT unix side {}", dxmt.display());
                }
            }
        }
        let mut gpu = krun::GpuDevice::new(krun::GpuCapset::empty()).unwrap_or_else(|e| fail("gpu", e));
        gpu.set_display_backend(krun::DisplayBackend::new_noop());
        devices.add(gpu);
    }

    let audio_bridge = args.snd.then(|| {
        vfm_audio::Bridge::start(args.audio_settings.map(Into::into))
            .unwrap_or_else(|e| fail("start audio service", e))
    });
    if audio_bridge.is_some() {
        // The launcher hands the screen to the game window with "<event>.show". Until then,
        // Steam's sounds behind the splash stay silent on the Mac.
        if let Some(event) = std::env::var_os("VFM_WINDOW_READY_EVENT") {
            vfm_audio::set_output_muted(true);
            unmute_audio_on(format!("{}.show", event.to_string_lossy()));
        }
    }
    let mut camera_devices = args.camera_devices;
    if let Some(source) = args.camera {
        camera_devices.push(camera::Device { source, name: "VFM Webcam".into() });
    }
    let camera_bridge = (!camera_devices.is_empty()).then(|| {
        camera::Bridge::start(camera_devices, args.camera_quality.unwrap_or_default(),
                              args.camera_permission.map(Into::into), camera_catalog,
                              args.camera_settings.map(Into::into))
            .unwrap_or_else(|e| fail("start camera service", e))
    });
    // Rich Presence is optional: the VM starts without it.
    let discord_bridge = args.discord.then(discord::Bridge::start).and_then(|bridge| {
        bridge.inspect_err(|e| eprintln!("vfm-vmm: Discord Rich Presence unavailable: {e}")).ok()
    });
    if window_input.is_some() || audio_bridge.is_some() || camera_bridge.is_some() || discord_bridge.is_some() {
        let mut vsock = krun::VsockDevice::new(3, krun::TsiFlags::empty())
            .unwrap_or_else(|e| fail("configure vsock", e));
        if let Some(endpoint) = &window_input {
            vsock.add_unix_port(INPUT_PORT, endpoint.control_path(), true);
        }
        if let Some(audio) = &audio_bridge {
            vsock.add_unix_port(vfm_audio::PORT, audio.path(), false);
        }
        if let Some(camera) = &camera_bridge {
            for (port, path) in camera.sockets() {
                vsock.add_unix_port(port, path, false);
            }
        }
        if let Some(discord) = &discord_bridge {
            vsock.add_unix_port(discord::PORT, discord.path(), false);
        }
        vsock.set_proxy_limit(40);
        vsock.set_send_queue_budget(512 * 1024);
        devices.add(vsock);
    }

    // Free page reporting (virtio-balloon): memory the guest frees goes back to macOS.
    // Without it, every page the guest ever touched stayed allocated in this process
    // until the VM stopped (a VRChat session grew it to the whole of guest RAM). In the
    // Replace mode, libkrun maps guest RAM in 2 MiB blocks and swaps a reported block
    // for fresh memory, which releases it; madvise() would not on macOS.
    let mut balloon = krun::BalloonDevice::new().unwrap_or_else(|e| fail("balloon", e));
    balloon.set_free_page_reporting_mode(krun::FreePageReportingMode::Replace);
    devices.add(balloon);

    if let Some(pass) = &vnc_password && launcher_password.is_none() {
        eprintln!("vfm-vmm: desktop: open vnc://127.0.0.1:{VNC_HOST_PORT} (Screen Sharing), password {pass}");
    }
    eprintln!(
        "vfm-vmm: {} vCPUs, {} MiB, kernel {}, disk {}, net {}, gpu {}",
        args.cpus, args.ram_mib, args.kernel, args.disk, args.net, args.gpu
    );

    let vmm = krun::VmmBuilder::new()
        .vcpus(args.cpus)
        .unwrap_or_else(|e| fail("vcpus", e))
        .ram_mib(args.ram_mib)
        .unwrap_or_else(|e| fail("ram", e))
        .payload(payload)
        .devices(devices)
        .build()
        .unwrap_or_else(|e| fail("build VM", e));
    // Guest swapchain windows belong to the GPU executor processes (ADR-0015): the VM
    // runs on this thread.
    vmm.run();
}
