# VRChat for Mac

An unofficial, lightweight execution environment for running the official
Windows build of VRChat on Apple Silicon Macs.

> **This is not an official macOS port of VRChat** and is not affiliated with
> or endorsed by VRChat Inc., Valve, or Epic Games (Easy Anti-Cheat).

## Status

Research and design phase. No runnable components yet.
See [`docs/`](docs/) for architecture, research findings and the roadmap.

## Approach (summary)

```
VRChat (x86-64, unmodified, genuine EAC)
  -> Proton (Wine) + FEX (x86-64 -> ARM64 translation, user mode only)
  -> ARM64 Linux microVM (libkrun + Hypervisor.framework)
  -> Direct3D 11 -> DXMT -> custom GPU remoting over virtio-gpu
  -> macOS host: Metal on the Apple GPU, presented in a native window
```

## License

Original code in this repository is licensed under the [MIT License](LICENSE).
Third-party components keep their own licenses; see
[`docs/licensing.md`](docs/licensing.md). The MIT License of this project does
not relicense any upstream component.

VRChat, Steam and Easy Anti-Cheat are proprietary and are never redistributed
by this project; they are installed through their official channels.
