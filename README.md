# VRChat for Mac

An unofficial, lightweight execution environment for running the official
Windows build of VRChat on Apple Silicon Macs.

> **This is not an official macOS port of VRChat** and is not affiliated with
> or endorsed by VRChat Inc., Valve, or Epic Games (Easy Anti-Cheat).

## Status

Early prebuilt releases, built by GitHub Actions ([releases](https://github.com/yuitof/vrchat-for-mac/releases),
[roadmap](docs/roadmap.md), [latest results](docs/measurements/2026-12-13-m11-m18.md)).
VRChat's Windows build starts from Steam inside the VM with genuine Easy Anti-Cheat and renders
on the Mac's GPU in a native window (Direct3D 11 through DXMT and our own remoting protocol).
VRChat's sound plays on the Mac. The development app starts the VM and VRChat and opens a
native Steam sign-in window when needed. The microphone needs macOS permission for the app that starts the VM (System Settings →
Privacy & Security → Microphone). The game's sound from the Mac's speakers is cancelled from the
microphone, so other players do not hear it back; other apps' audio is left as it is. The
microphone's gain follows how loud you speak. Its noise gate, voice isolation and echo suppression are under the
speaker button in the game window.
Start with the [documentation index](docs/README.md).

## Installing

The [guide](https://yuitof.github.io/vrchat-for-mac/guide.html) walks through each step,
from installing to the first launch, and explains the app's features and settings.

You need an Apple silicon Mac with macOS 26 or later and at least 16 GB of free space, which
the installer checks. With 60 GB or more, VRChat can keep more worlds and avatars. No developer tools
are needed.

Download and open
[VRChat-for-Mac.pkg](https://github.com/yuitof/vrchat-for-mac/releases/latest/download/VRChat-for-Mac.pkg).
The package is not signed or notarized, so macOS blocks it until you click **Open Anyway** in
System Settings → Privacy & Security
([steps](https://yuitof.github.io/vrchat-for-mac/guide.html#open-anyway)). It carries the same
app, Linux system and `install.sh` as below and installs them without an administrator password
(ADR-0047). Its log is `~/Library/Logs/VRChat for Mac/pkg-install.log`.

Or run this in Terminal, which macOS does not block:

```sh
curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/install.sh | sh
```

This downloads the latest [release](https://github.com/yuitof/vrchat-for-mac/releases),
which GitHub Actions builds from this repository (`.github/workflows/release.yml`, ADR-0031):
`VRChat.app.zip` and `system.img.tar.xz`, the Linux system for the virtual machine (about
300 MB together). It checks both against the release's `SHA256SUMS`. Then it adds the Press Kit
artwork and the Steam logo for the icon, splash and sign-in window on your Mac
(`scripts/install-artwork.sh`, shipped in the app); the release never contains them. See
[Press Kit artwork and marks](docs/licensing.md#5-press-kit-artwork-and-marks). A new install
unpacks the virtual disk into `~/Library/Application Support/VRChat for Mac/Instances/default/`
with a new SSH key pair, and installs `/Applications/VRChat.app`. The log goes to
`~/Library/Logs/VRChat for Mac/`.

From version 0.1.2 on, the app updates itself: each launch checks for a newer release before
the virtual machine starts and, if there is one, installs it the same way as the command above
and opens the new version (ADR-0033). The splash shows each step; the log goes to
`~/Library/Logs/VRChat for Mac/app-update.log`. If the update fails, you can start the current
version, and the next launch tries again. Offline launches skip the check. Updating needs write
access to the folder that holds the app. To turn it off, run
`defaults write org.vfm.launcher checkForUpdatesAtLaunch -bool false`. Apps built from source never
update themselves.

To update by hand, quit VRChat, then run the same command. An update starts the existing virtual disk
once with the new system attached read-only and copies VRChat for Mac's files from it
(`/usr/libexec/vfm/update-system`). The Steam sign-in and VRChat stay on the disk. The app is
replaced only after the disk update succeeded. To pass options, run `curl -fsSL … | sh -s -- OPTIONS`:

- `--check` checks the Mac without installing.
- `--app PATH` installs the app somewhere other than `/Applications/VRChat.app`.
- `--press-kit DIR` uses local Press Kit files, as described below.
- `--version TAG` installs that release instead of the latest one.
- `--in-place` keeps the app already at `--app` and only adds the artwork and creates or updates
  the disk for the app's release. The Homebrew cask uses it.
- `--release-files DIR` uses `VRChat.app.zip`, `system.img.tar.xz` and `SHA256SUMS` in `DIR`
  instead of downloading them. The installer package uses it.
- `--from-source` builds everything on your Mac instead (`scripts/install-from-source.sh`).
  It needs Xcode 26 or later with its Metal toolchain, [Homebrew](https://brew.sh) and
  [Docker Desktop](https://www.docker.com/products/docker-desktop/) storing images with
  containerd, and at least 60 GB free. It resolves the `fedora:45`, `debian:trixie` and
  `ubuntu:24.04` builder images once, tags what it pulls in `vfm-ephemeral/`, labels its build
  volumes `org.vfm.installer=ephemeral` and removes both afterwards.

### With Homebrew

```sh
brew install --cask yuitof/tap/vrchat-for-mac
```

The cask in [yuitof/homebrew-tap](https://github.com/yuitof/homebrew-tap) installs the same
release's `VRChat.app`, then runs the `install.sh` inside the app with `--in-place`: it adds the
artwork and creates or updates the virtual disk with the system of the same release, as above.
The release workflow updates the cask for each release. The app updates itself at launch, so the
cask is marked `auto_updates` and `brew upgrade` skips it; `brew upgrade --greedy` still updates
it (quit VRChat first). The app is signed ad hoc, not notarized, so the cask removes the quarantine
attribute that Homebrew sets, as the `curl` installer never sets it. Homebrew's official cask
repository does not accept apps that fail Gatekeeper (ADR-0032).

`brew uninstall --cask vrchat-for-mac` quits VRChat and removes the app but keeps the virtual
disk with the Steam sign-in and VRChat. `brew uninstall --zap --cask vrchat-for-mac` moves the
disk, logs, shader cache and settings to the Trash too. Use either Homebrew or the scripts for
one installation: `uninstall.sh` does not tell Homebrew that the app is gone.

### Removing

To remove VRChat for Mac installed with the package or the command above, choose **VRChat → Uninstall
VRChat for Mac…** in the menu bar while the app is open (ADR-0063). It moves the app and, unless you choose to
keep them, the guest disks to the Trash. Moving only the app to the Trash leaves the disks behind, which take many
gigabytes. If the app does not open, run:

```sh
curl -fsSL https://raw.githubusercontent.com/yuitof/vrchat-for-mac/main/uninstall.sh | sh
```

It quits VRChat and removes the app with its widgets, logs, shader cache, settings and camera and microphone
permissions. It asks before deleting the virtual disk, which holds the Steam sign-in and VRChat;
`--keep-data` keeps it and `--yes` deletes it without asking. Docker data from source installs is
removed too. Your screenshots folder stays. The widgets' play time goes with the virtual disk.

## Trying it (development)

Needs Xcode 26 or later (with its Metal toolchain), Docker Desktop, Rust and Homebrew (`libslirp`, `meson`,
`ninja`). The scripts fetch pinned sources into `external/` and build into `build/`.
When run directly, the scripts use locally cached release tags if available. To refresh them,
run `docker pull fedora:45`, `docker pull debian:trixie` and `docker pull ubuntu:24.04` before building.

```sh
scripts/build-kernel.sh && scripts/build-fex-rootfs.sh && scripts/build-fex-eac.sh
scripts/build-dxmt-host.sh && scripts/build-metal-shaders.sh
scripts/build-wine-pieces.sh && scripts/build-dxmt-pe.sh && guest/airconv-helper/build.sh
gpu/client/guest/build.sh && guest/input-agent/build.sh
scripts/build-rootfs.sh            # once: creates the guest disk in Application Support
scripts/build-app.sh
```

No LLVM is compiled (ADR-0030). The Mac only compiles DXMT's four Metal shaders
(`build-metal-shaders.sh`) and the executor's `winemetal_noairconv.dylib`. The DXMT Windows DLLs
are cross-built with Fedora's UCRT mingw-w64 in a container, and `vfm-airconv` links Ubuntu
24.04's LLVM 15.0.7 package. `scripts/build-dxmt-host.sh --full` builds the native DXMT
reference libraries for the host test loop with the official LLVM 15.0.7 macOS binaries.

`build-app.sh` calls `build-vmm.sh` and embeds the VM executable, GPU executor and host libraries
in `VRChat.app`. It also copies the guest kernel and the helper scripts the app runs, so the app
works after the checkout is gone. To test kernel or script changes in the app, rebuild it.
The app writes `app-vm.log` and `app-launch.log` to `~/Library/Logs/VRChat for Mac/`.
In the game's macOS menu bar, **Help → VM Log** and **Help → Launch Log** reveal those files in Finder.
Run `scripts/build-vmm.sh` on its own to build the runtime for `scripts/run-vm.sh`.

The launcher and development scripts use the default instance in
`~/Library/Application Support/VRChat for Mac/Instances/default/`. It holds `system.img`
and the SSH key pair in `ssh/`. `build-rootfs.sh` generates the key pair on a fresh installation.
Other folders in `Instances/` hold more disks, each with its own Steam sign-in and VRChat
installation. To create one, use **New Disk…** in the **Disk to use** list in the game window's
Settings or in the menu of **Disk to use** in the Settings window. The rows then ask for the new disk's name
and capacity: press Return to create it, or Escape to go back. VRChat can keep running while the
Linux system is downloaded. The new disk becomes the **Disk to use** when it is ready, from the next
launch, unless you choose another one. To stop creating it, delete it. A release updates a disk with another version's system before starting it. To delete a disk, point at it
in the list and click the trash button, or choose it and then **Delete…** in the same menu in the Settings window. After you confirm, its folder
goes to the Trash with its Steam sign-in and VRChat installation. The disk that VRChat is running
with and the only disk can't be deleted.
An app built from a checkout gives new disks the Linux system of the last release before its commit. If
you changed the guest's files, build the disk with `VFM_INSTANCE=name scripts/build-rootfs.sh`
instead. Scripts select an instance with `VFM_INSTANCE`.
To move an existing disk and key pair, quit VRChat, stop the VM, then run
`scripts/guest-disk.sh --migrate` from the original checkout on the same volume.
The shared `Window State/` folder stays at the top level of Application Support.

Open **VRChat** from `/Applications` in Finder. A borderless splash shows a short progress bar with
the current milestone below it as the app boots the VM and launches VRChat through Steam.
The splash, or Settings on the first launch, centers on the primary display (the one with the menu
bar). If you move the splash to another display, it centers there after the move. The splash
cycles through its three images every eight seconds independently of the milestone. The Steam
sign-in and agreement windows open where the splash was, on the display the user left it on.
Each agreement document opens at the previous document's position and size.
The launcher checks that the guest can reach Steam, then checks the Steam client version and
installs or updates the client as needed. After Steam signs in, the launcher checks the installed
Windows build of VRChat against Steam's catalog, queues any download, and prepares Proton and
FEX. The splash reports each milestone through the game window handoff.
The native game window replaces the splash as soon as it is ready to appear. Until then the
launcher appears in the Dock and app switcher. The game owns the Dock entry and app menu during
play.

The app is built without VRChat or Steam artwork. `build-app.sh` then adds it the way the
installer does, with `scripts/install-artwork.sh`. That script ships inside the app
(`Contents/Resources/Runtime/scripts/`) so the installer can run it on each Mac. It downloads four
files from the official [VRChat Press Kit](https://hello.vrchat.com/press) and the
[Steam logo](https://cdn.akamai.steamstatic.com/store/about/logo_steam.svg), checks their SHA-256
hashes (SVG files with Unix line endings) and removes the downloads when it exits. It changes the
logo fill to black for the sign-in window. Dark Mode displays it in white.
See [Steam logo licensing](docs/licensing.md#6-steam-sign-in-logo) before using the artwork.

The app's `vfm-icon` tool (`app/IconTool.swift`) places the wordmark on the blue gradient
as an Icon Composer package. With Xcode 26 or later installed (any name or folder,
whichever `xcode-select` points to), `actool` compiles it into the Liquid Glass icon and a
flat one. Without Xcode, or if it fails, `vfm-icon` draws a plain icon with the same
design. A file that cannot be downloaded is left out with a warning, and the app shows the
plain splash or sign-in window. Running the script again replaces what it can download.

```sh
scripts/build-app.sh "$HOME/VRChat.app"              # adds downloaded artwork
scripts/build-app.sh --no-artwork "$HOME/VRChat.app" # as published, without artwork
scripts/install-artwork.sh /Applications/VRChat.app  # add or refresh the artwork of an app
```

To use your own local copies, open each file in Google Drive and click **Download**.
Save the four originals together outside the checkout and keep their filenames.

- [VRChat Logo Black.svg](https://drive.google.com/file/d/1cFZ5AFkMBX_vwPk4MXPXNtOU1XDaS9Hm/view)
- [Landscape_CoverArt_Blue.png](https://drive.google.com/file/d/1fIF59RY6h_G-yzBrs3Cj-1YeAzMOmMbb/view)
- [VRC_Campfire_1440.png](https://drive.google.com/file/d/14fEtqFJOg5A9St62lnvLSdJHHfs_cqtQ/view)
- [VRC_Treehouse_5_1440.png](https://drive.google.com/file/d/1DN78zdSY9C6UZzlZHOPeeZAwJTqnReqM/view)

Pass that folder with `--press-kit` to `build-app.sh`, `install-artwork.sh` or `install.sh`:

```sh
scripts/build-app.sh --press-kit "$HOME/Downloads/VRChat Press Kit" "$HOME/VRChat.app"
```

`--press-kit` keeps the files in the supplied folder and leaves out the Steam logo, so the
sign-in window uses its original layout. See
[Press Kit artwork and marks](docs/licensing.md#5-press-kit-artwork-and-marks) before sharing an
app with the artwork added.

The first time the app opens, it shows Settings before starting the VM. Review the settings,
then click **Launch VRChat** to save them and start. The red close button exits without
starting, and Settings appears again at the next launch. This window has a fixed size. The app records the completed setup as
`completedFirstRunSetup` in the `org.vfm.launcher` preferences. Run
`defaults delete org.vfm.launcher` to reset all launcher settings and show first-run Settings again.

Click the game in the Dock to bring its window forward.
The first game window opens at 16:9, about 80% of the display, centered on the splash's display.
After that, the game window remembers its size, position, and fullscreen mode between launches.
Settings opens inside the game window. The three dots in the window's top right
corner become a bar with buttons when the pointer comes close. Click the gear there, or choose **Settings…** in the
game's app menu (Command-comma). A Liquid Glass panel opens under the bar, which is three dots again until
the pointer is over it. Changes are saved as you make them.
**Applies next launch** beside a section's title marks what the running session does not use yet. To
close the panel, click the gear again or beside the panel, press Escape, or swipe to the right with two fingers on the
trackpad. Drag from the gear to the speaker, or back, to change between their panels. For the camera's quality,
hold the camera button, slide to the left, then up or down to a quality, and let go. For the noise gate, swipe up or down with two
fingers while the speaker's panel is open. All the way down, the gate is off. Press the
disk or the screenshots location for a list of the others, and drag to one or click it. **New
Disk…** and **Add Location…** are at the end of the lists. Hold **−** or **+** to change the number
of CPU cores faster and faster. Drag a slider to change the guest's memory or the disk's maximum
capacity. The one for memory stops at common sizes from 8 GB up to all of the Mac's memory. That is a
limit: the VM takes only what VRChat uses, and macOS gets back what it frees. Capacity
has marks at 16, 32, 48, 64, 128 and 256 GB, as far as the Mac's volume is larger, and at **Max**,
the size of the volume. A slider is saved when you let go. For any other size, click the number,
type and press Return. If the Mac does not have the space, a warning says how much fits, and the
largest mark that fits is used. Below what the disk's files need, a warning says how much that is, and
it is used. The arrow in the top left corner (**Reset**) returns to this Mac's recommended settings at
once and keeps the chosen disk, and **i** under the bar opens the website. The game gets no
keyboard or mouse input while the panel is open, and the panel takes on some of the game's color.
The dots show
whenever the pointer is free, and not during mouse-look.
Before the first launch and after a startup error, Settings is a window of its own. It has only
the guest disk, CPU cores, memory and screenshots folder, and **Reset** leaves the other settings as they are. The
first launch uses the `default` disk, so only the disk's capacity is there.
That window, Steam sign-in and the agreements have no title bar, Liquid Glass buttons and
the game window's corners, and what scrolls under their titles and buttons is blurred.
The top of Settings shows the app's version and your Mac's chip and memory. A build from a checkout
adds the number of commits since the last release and the commit.
The launcher's windows open on the desktop you are viewing.
**Clear Cache…** in the same menu asks for confirmation, then quits VRChat, deletes its caches of
downloaded worlds, avatars and images (the `*Cache-WindowsPlayer` folders, and
`Cache-WindowsPlayer` under `cache_directory` when `config.json` names one), gives their space back
to the Mac and starts VRChat again. The VM and Steam keep running, so Steam stays signed in. The splash shows the restart on
the game window's display (`scripts/guest-quit-vrchat.sh --clear-cache`).
Sound from the VM stays muted on the Mac until the game window appears, so Steam's sounds
during startup are silent.
Quit from inside VRChat, press Command-Q, or click the game window’s red close button
to shut down the game, Steam, and the VM.

If Steam asks you to sign in, the launcher opens **Steam Sign-In — VRChat** on the Mac. Enter your
Steam account name and password, or scan the QR code with Steam Mobile. In Dark Mode the QR code
appears in white against the window background. **Remember me** lets
Steam save the sign-in, from a password or the QR code, on the guest disk. Without it, Steam asks
again at the next launch, but not twice in one launch. If Steam rejects a password or Steam Guard
code, the window stays open so you can try again. Click the red close button to cancel startup.

The launcher installs and updates VRChat through Steam. When the signed-in account has an
outstanding agreement, **VRChat Terms and Policies** opens a scrollable license pane on the Mac
with **Agree** and **Disagree** buttons. A declined agreement, a closed sign-in or agreement window,
or a failed agreement check shuts down the VM and quits the launcher.
Other startup errors close the splash and open a macOS alert. **Try Again** launches a fresh
copy of the app if the guest disk is free. If the disk is open, the alert asks you to shut down
the previous VM. Choose **Open Settings** to review your configuration. Closing Settings brings
the alert back. **Quit** closes the app.

You can edit **Guest disk** and **Virtual machine** settings during a session. **Applies next
launch** appears below each section with changes for the next launch. A camera quality applies to the
current session. In the Settings window, click **Apply**, then **Permit** to save. **Keep Editing** returns to the
draft, and **Cancel** closes Settings and discards unapplied edits. For a camera quality change
alone, **Apply** is enough.
**Maximum data capacity** is how much Steam, VRChat and its cache can take on the chosen disk. Each guest
disk has its own, and the list of disks shows it. It applies at startup. The disk only takes space on
the Mac as data is written. The capacity is at least 16 GB, or what the files on the disk need, and at
most what fits on the Mac: its free space and what the disk takes already. It is 64 GB by default, or
48, 32 or 16 GB on a Mac without space for that. GB are counted as macOS shows storage, so a disk of
64 GiB from version 0.1.5 or earlier shows 69 GB. Lowering the capacity deletes nothing, and
**Clear Cache…** can make room for a lower one.
VRChat's cache takes up to 30 GB, so it can fill a small disk. If less than 3 GB is free at launch, a
warning offers to clear the cache.

VRChat camera photos and keyboard screenshots appear in `~/Pictures/VRChat/` on the Mac
within a few seconds. Choose a different folder under **Settings → Screenshots → Save to**. The new
folder takes effect the next time the app starts.

Two widgets come with the app. Control-click the desktop, choose **Edit Widgets** and search for
VRChat:

- **Pictures** shows your 30 newest pictures from the screenshots folders, mixed with 20 photos taken in
  VRChat by seven of its players, from [Knowbody Online](https://knowbody.online/). They come in random
  order, a different one each hour. Click the widget to open **VRChat Pictures**.
- **Play Calendar** shows how long you played today, or this month in the small size. As in GitHub's graph,
  each day's blue shows how long you played compared with your longest days. Time counts while the game window is open,
  but not while the Mac sleeps, from the first launch of a version that has the widget. Click it to start
  VRChat.

**VRChat Pictures** shows all your screenshots and the photos, and does not start VRChat. You can also open it with
the picture button at the top of the game window's Settings. Its menu in the top right corner sets what all *Pictures*
widgets show and how often they change, from every 10 seconds to never. To keep one picture in the widget,
Control-click it and choose **Show in Widget**. When the project adds photos, the app downloads them from GitHub, unless its
check for updates is off.

They appear after the app has been opened once, and change while it runs: a new picture shows within a
few seconds, and the play time is updated every 15 minutes and when you quit.

Click the focused game window to engage the mouse for gameplay. The window recenters the hidden
pointer as you move it during gameplay. Mission Control can take over the Mac pointer. Open an
in-game menu to move the pointer outside the window or use the native window buttons.
Press Shift-Command-Escape to release the pointer manually, then click the game to re-engage it.
After rebuilding guest-side pieces, `scripts/guest-install-dev.sh` installs them into the running VM
without rebuilding the image. Use `scripts/guest-install-dev.sh --input-agent` to update only
the running guest's input agent. Use Command+C, Command+X and Command+V to copy, cut and paste
plain text between the focused VRChat window and Mac apps.
Use `scripts/guest-install-dev.sh --steam-launcher` to update
only the Steam launcher files.

See [webcam forwarding](docs/camera.md) for the optional Mac camera setup and compatibility checks.

When the Discord app is running on the Mac, your Discord status shows that you are playing
VRChat. If your VRChat account is linked to Discord, VRChat's own Rich Presence with its
details appears instead, as on Windows. See
[Discord Rich Presence](docs/discord.md).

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
not relicense any upstream component. The photos in
[`app/widgets/Artworks`](app/widgets/Artworks/CREDITS.md) are licensed under
[CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).

VRChat, Steam and Easy Anti-Cheat are proprietary and are never redistributed
by this project; they are installed through their official channels.
