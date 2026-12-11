# VRChat for Mac

An unofficial, lightweight execution environment for running the official
Windows build of VRChat on Apple Silicon Macs.

> **This is not an official macOS port of VRChat** and is not affiliated with
> or endorsed by VRChat Inc., Valve, or Epic Games (Easy Anti-Cheat).

## Status

Research and design phase (milestones M1-M3 of [the roadmap](docs/roadmap.md) done).
No runnable components yet apart from a host capability probe (`tools/hwprobe`).
Start with the [documentation index](docs/README.md).

## Approach (summary)

```
VRChat (x86-64, unmodified, genuine EAC)
  -> x86-64 Proton (Wine) under FEX (x86-64 -> ARM64 translation, user mode only)
  -> ARM64 Linux microVM (libkrun + Hypervisor.framework)
  -> Direct3D 11 -> DXMT -> our own GPU remoting protocol over virtio-gpu
  -> macOS host: Metal on the Apple GPU, presented in a native window
```

## License

Original code in this repository is licensed under the [MIT License](LICENSE).
Third-party components keep their own licenses; see
[`docs/licensing.md`](docs/licensing.md). The MIT License of this project does
not relicense any upstream component.

VRChat, Steam and Easy Anti-Cheat are proprietary and are never redistributed
by this project; they are installed through their official channels.
