//! vfm-vmm: boots the VRChat for Mac guest with libkrun on Hypervisor.framework.
//!
//! Milestone M4 scope: external kernel, root disk (virtio-blk), virtio console on
//! the launching terminal, TSI networking (vsock), and a virtio-gpu device with
//! no 3D capsets (2D scanout only; the vfm-gpu context arrives in M8).
//!
//! SPDX-License-Identifier: MIT

use krun::DeviceManager;
use std::io;
use std::os::fd::AsFd;
use std::process::{Command, exit};

struct Args {
    kernel: String,
    disk: String,
    cpus: u8,
    ram_mib: u32,
    cmdline_extra: Vec<String>,
    selftest: bool,
    net: bool,
    gpu: bool,
}

const USAGE: &str = "usage: vfm-vmm --kernel IMAGE --disk system.img [--cpus N] [--ram-mib N]
               [--selftest] [--no-net] [--no-gpu] [--cmdline 'extra kernel args']";

fn parse_args() -> Args {
    let mut a = Args {
        kernel: String::new(),
        disk: String::new(),
        cpus: default_cpus(),
        ram_mib: default_ram_mib(),
        cmdline_extra: Vec::new(),
        selftest: false,
        net: true,
        gpu: true,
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
            "--cpus" => a.cpus = value("--cpus").parse().unwrap_or_else(|_| bad("--cpus")),
            "--ram-mib" => a.ram_mib = value("--ram-mib").parse().unwrap_or_else(|_| bad("--ram-mib")),
            "--cmdline" => a.cmdline_extra.push(value("--cmdline")),
            "--selftest" => a.selftest = true,
            "--no-net" => a.net = false,
            "--no-gpu" => a.gpu = false,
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
    a
}

fn bad(name: &str) -> ! {
    eprintln!("invalid value for {name}\n{USAGE}");
    exit(2)
}

fn sysctl_u64(name: &str) -> Option<u64> {
    let out = Command::new("/usr/sbin/sysctl").args(["-n", name]).output().ok()?;
    String::from_utf8(out.stdout).ok()?.trim().parse().ok()
}

/// Default vCPUs: the performance cores (at least 2), as measured by sysctl.
fn default_cpus() -> u8 {
    let p = sysctl_u64("hw.perflevel0.physicalcpu").or_else(|| sysctl_u64("hw.ncpu")).unwrap_or(4);
    p.clamp(2, 16) as u8
}

/// Default RAM: half of physical memory, between 4 and 16 GiB.
fn default_ram_mib() -> u32 {
    let mib = sysctl_u64("hw.memsize").unwrap_or(8 << 30) >> 20;
    (mib / 2).clamp(4096, 16384) as u32
}

/// IPv4 resolvers configured on the host (from `scutil --dns`), at most three.
fn host_dns() -> Vec<String> {
    let Ok(out) = Command::new("/usr/sbin/scutil").arg("--dns").output() else {
        return Vec::new();
    };
    let mut servers: Vec<String> = Vec::new();
    for line in String::from_utf8_lossy(&out.stdout).lines() {
        let line = line.trim();
        if !line.starts_with("nameserver[") {
            continue;
        }
        if let Some((_, addr)) = line.split_once(':') {
            let addr = addr.trim();
            if addr.parse::<std::net::Ipv4Addr>().is_ok() && !servers.iter().any(|s| s == addr) {
                servers.push(addr.to_string());
            }
        }
    }
    servers.truncate(3);
    servers
}

fn fail(what: &str, e: impl std::fmt::Display) -> ! {
    eprintln!("vfm-vmm: {what}: {e}");
    exit(1)
}

fn main() {
    let args = parse_args();

    let mut cmdline = vec![
        "console=hvc0".to_string(),
        "root=/dev/vda".into(),
        "rootfstype=ext4".into(),
        "rw".into(),
        "init=/usr/lib/systemd/systemd".into(),
        "quiet".into(),
        "loglevel=4".into(),
    ];
    let dns = host_dns();
    if args.net && !dns.is_empty() {
        cmdline.push(format!("vfm.dns={}", dns.join(",")));
    }
    if args.selftest {
        cmdline.push("vfm.selftest".into());
    }
    cmdline.extend(args.cmdline_extra.iter().cloned());
    let cmdline = cmdline.join(" ");

    krun::init_log(None, krun::LogLevel::Warn, krun::LogStyle::Auto, krun::LogOptions::empty())
        .unwrap_or_else(|e| fail("init_log", e));

    let payload = krun::Payload::load_external(&args.kernel, krun::KernelFormat::Raw, None, &cmdline)
        .unwrap_or_else(|e| fail("load kernel", e));

    let mut devices = krun::MmioDeviceManager::new();

    let disk = krun::BlockDevice::new("root", &args.disk, krun::DiskFormat::Raw)
        .unwrap_or_else(|e| fail("root disk", e));
    devices.add(disk);

    let stdin = io::stdin();
    let stdout = io::stdout();
    let stderr = io::stderr();
    let mut console = krun::ConsoleDevice::builder();
    console
        .add_default_console(Some(stdin.as_fd()), Some(stdout.as_fd()), Some(stderr.as_fd()))
        .unwrap_or_else(|e| fail("console", e));
    devices.add(console.build().unwrap_or_else(|e| fail("console", e)));

    if args.net {
        // TSI: the guest kernel forwards AF_INET sockets to host sockets over vsock.
        let vsock = krun::VsockDevice::new(3, krun::TsiFlags::HIJACK_INET)
            .unwrap_or_else(|e| fail("vsock/TSI", e));
        devices.add(vsock);
    }

    if args.gpu {
        let mut gpu = krun::GpuDevice::new(krun::GpuCapset::empty()).unwrap_or_else(|e| fail("gpu", e));
        gpu.set_display_backend(krun::DisplayBackend::new_noop());
        devices.add(gpu);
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
    vmm.run();
}
