# VRChat for Mac

An unofficial, lightweight execution environment for running the official
Windows build of VRChat on Apple Silicon Macs.

> **This is not an official macOS port of VRChat** and is not affiliated with
> or endorsed by VRChat Inc., Valve, or Epic Games (Easy Anti-Cheat).

## Status

Development builds only ([roadmap](docs/roadmap.md), [latest results](docs/measurements/2026-12-13-m11-m18.md)).
VRChat's Windows build starts from Steam inside the VM with genuine Easy Anti-Cheat and renders
on the Mac's GPU in a native window (Direct3D 11 through DXMT and our own remoting protocol).
VRChat's sound plays on the Mac. The development app starts the VM and VRChat, and Steam sign-in
uses macOS Screen Sharing. The microphone needs macOS permission for the app that starts the VM (System Settings →
Privacy & Security → Microphone).
Start with the [documentation index](docs/README.md).

## Trying it (development)

Needs Xcode (with its Metal toolchain), Docker Desktop and Homebrew (`libslirp`, `mingw-w64`,
`meson`, `ninja`). The scripts fetch pinned sources into `external/` and build into `build/`.

```sh
scripts/build-kernel.sh && scripts/build-fex-rootfs.sh && scripts/build-fex-eac.sh
scripts/build-dxmt-host.sh && scripts/build-wine-pieces.sh && scripts/build-dxmt-pe.sh
gpu/client/guest/build.sh && guest/input-agent/build.sh
scripts/build-rootfs.sh            # once: creates build/guest/system.img (your Steam data lives there)
scripts/build-vmm.sh
scripts/build-app.sh
```

Double-click `build/VRChat for Mac.app` in Finder. A borderless splash shows startup progress as the
app boots the VM from the existing guest disk and launches VRChat in desktop mode through
Steam. The native game window replaces the splash as soon as it is ready to appear.
Click **VRChat for Mac** in the Dock to bring the game forward.
The game window remembers its size, position, and fullscreen mode between launches.
Quit from inside VRChat or click the game window’s red close button to shut down the game,
Steam, and the VM. Press Command-Q during startup to cancel and shut down the VM.

For first-time setup, open **VRChat for Mac → Settings** and choose **Open Steam Desktop**.
Use **Copy Desktop Password** for Screen Sharing (`vnc://127.0.0.1:5905`). Sign in to Steam,
install VRChat, and pin it to the `proton-dxmt` compatibility tool with Steam stopped:
`/usr/libexec/vfm/steam-set-compat-tool 438100 proton-dxmt`. If startup needs attention, the
splash offers **Try Again** and **Settings** has both logs. The optional shared folder is
mounted at `/mnt/vfm-share` in the guest.

Click the focused game window to engage the mouse for gameplay. The window recenters the hidden
pointer as you move it during gameplay. Mission Control can take over the Mac pointer. Open an
in-game menu to move the pointer outside the window or use the native window buttons.
Press Shift-Command-Escape to release the pointer manually, then click the game to re-engage it.
After rebuilding guest-side pieces, `scripts/guest-install-dev.sh` installs them into the running VM
without rebuilding the image.

In VRChat's **Main Menu → Settings → Graphics**, set **FPS** to **VSync** to pace frames at
the refresh rate of the Mac display showing the game window. The limit follows the window
when it moves to another display. Use **Capped** and **FPS Limit** for a manual limit.
[VRChat graphics settings](https://wiki.vrchat.com/wiki/Settings#Graphics)

Use the Mac window's green button or **Graphics → Full Screen** in VRChat to enter or leave
fullscreen. The in-game toggle follows Mac fullscreen changes while VRChat is focused in the
guest. Fullscreen preserves the game's render aspect ratio. A matching aspect ratio fills the
display, and a different ratio leaves black bars along the unused edges. In windowed mode,
the game fills the frame behind the macOS window buttons. Drag a window edge to change the render
size or use **Graphics → Screen Resolution** in VRChat to change the window size. The window fits
within the usable area of its current display. Moving between Retina and standard displays updates
the backing pixel size and switches the guest monitor to the current display's usable
fullscreen resolution. The same switch applies when you open the built-in display in clamshell mode.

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
