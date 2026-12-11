# Steam in the guest: native ARM64 client (M12 spike)

Status: in progress, 2026-12-11. Labels as in docs/README.md.

## Installation (official source)
- Valve publishes the ARM64 Linux client as the public beta manifest
  `https://client-update.steamstatic.com/steam_client_publicbeta_linuxarm64` (VDF). It lists 22
  archives (531 MiB on 2026-12-11), each with `size` and `sha2` (SHA-256). **[V]**
- `guest/rootfs/overlay/usr/libexec/vfm/install-steam-arm64` (ours, MIT) downloads them from Valve's
  CDN, verifies size and SHA-256, unpacks into `~/.local/share/Steam`, writes `package/beta`
  (`publicbeta`) and `.steam-enable-steamrt64-client`, links `steamrt64 → steamrtarm64` and
  `~/.steam/{root,steam,sdkarm64}`. Approach learned from community installers (aurora-steam-native,
  UbuntuAsahi/steam-arm64, both MIT); no code copied. Valve calls the client unsupported outside
  Steam Frame **[R]**.
- Some archive entries carry no Unix mode bits (`steamwebhelper.sh`); the installer marks ELF
  binaries and `#!` scripts executable. **[V]**
- The client self-updates through its own updater (`-noverifyfiles`) and runs natively
  (`steamrtarm64/steam`: ELF aarch64). **[V]**

## Guest requirements found
- Libraries not in a minimal Fedora 45 install: `pipewire-libs` (steamui.so), `ibus-libs`,
  `NetworkManager-libnm`, `libvdpau`, `bzip2-libs` plus the Debian soname link
  `libbz2.so.1.0 → libbz2.so.1` (bundled libavformat). **[V]**
- 4 KiB guest pages (our kernel) **[V]**.
- **TSI networking breaks Steam:** the client verifies its loopback TCP IPC peers with
  `lsof -i TCP@127.0.0.1:<port>`, which cannot see TSI's vsock-backed sockets ("command failed"), so
  the web helper UI never attaches. Replaced TSI with virtio-net on libslirp NAT (ADR-0012). **[V]**

## Result
- Steam reaches its sign-in window (account name / password and QR) in the development desktop,
  software-rendered (`-cef-disable-gpu`, llvmpipe). **[V]** Screenshot taken 2026-12-11.

## VRChat with genuine EAC: first run (2026-12-11)
Chain verified working: ARM64 Steam → Steam's FEX tool (app 3127680, **FEX-2612**) → Steam Linux
Runtime 4 (pressure-vessel, arm64 wrapper) → Proton Experimental (x86-64, under FEX) →
VRChat's Windows depot 438101 (`launch.exe` → `EasyAntiCheat_EOS_Setup.exe` →
`start_protected_game.exe`). **[V]**

Two guest requirements found on the way:
- Steam's FEX tool needs an x86-64 sysroot at `/usr/share/guestos/fex-mesa` (SteamOS layout) with a
  steam-runtime-tools `graphics_provider.json`; otherwise "RootFS path doesn't exist". Built by
  `scripts/build-fex-rootfs.sh` (Fedora 45 x86-64: glibc, ld.so.cache, Mesa llvmpipe). Fedora 45
  has no i686 multilib, so there is no i386 sysroot (VRChat is 64-bit). **[V]**
- Proton's `lsteamclient` loads the x86-64 `steamclient.so` from `~/.steam/sdk64`; the ARM64 client
  ships it in `linux64/` (and i386 in `linux32/`); the installer now links `sdk64`/`sdk32`. **[V]**

EAC bootstrapper log (identifiers redacted): `System name: 'linux64'`, `bootstrapper version 1.9.4,
architecture: x86-64`, module download from Epic's CDN `Response Code: 200`, then
`Starting Wine module mapping, Wine version: 11.0` → **`Launcher finished with: 210, 'Unexpected
error. (#1)'`**. **[V]**

Interpretation: not a VM rejection (EAC never got far enough to inspect the environment). The
third-party EAC-on-ARM64 research reports exactly this error without its FEX `ptrace`-emulation
patch (0001), and `210` from a missing `/proc/<pid>/maps` fidelity fix (0033). **[R]** → Stock FEX-2612
lacks behaviour EAC's launcher relies on (risk R-EAC-2 confirmed).

## VRChat with genuine EAC: second run with the fidelity FEX (2026-12-11)
With FEX `eac-2611.1` (ADR-0013) installed into Steam's FEX tool, the EAC bootstrapper logs
`Starting Wine module mapping` → **`Launcher finished with: 301, 'Easy Anti-Cheat successfully
loaded in-game'`** and `Successfully initialized the Easy Anti-Cheat module`. **[V]**
`VRChat.exe` (Unity 6000.0.67f1) then starts, initializes Steam (`AppID: 438100`), creates a
Direct3D 11.1 device (WineD3D on llvmpipe — diagnostic software rendering) and opens its window at
the login loading screen. **[V]** No VRChat or EAC file was modified and no environment masking was
used.

## Open items
- `steam-runtime-launcher-service possible problem, disabling` and a D-Bus "Unknown address type"
  error in the web helper log — investigate before games are launched.
- VRChat: force the compatibility tool to **Proton Experimental (x86-64)**, not `(ARM64)`, so Steam
  installs the Windows depot (otherwise ARM64 Steam installs the Android build **[R]**); confirm Steam
  fetches its FEX tool (app 3127680), Steam Linux Runtime 4 (x86-64) and the Proton EasyAntiCheat
  Runtime (app 1826330).
- Until vfm-gpu exists the guest has no GPU path; EAC can be tested with WineD3D on llvmpipe
  (`PROTON_USE_WINED3D=1`), which is diagnostic only.
