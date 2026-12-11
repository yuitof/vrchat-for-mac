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

## Open items
- `steam-runtime-launcher-service possible problem, disabling` and a D-Bus "Unknown address type"
  error in the web helper log — investigate before games are launched.
- VRChat: force the compatibility tool to **Proton Experimental (x86-64)**, not `(ARM64)`, so Steam
  installs the Windows depot (otherwise ARM64 Steam installs the Android build **[R]**); confirm Steam
  fetches its FEX tool (app 3127680), Steam Linux Runtime 4 (x86-64) and the Proton EasyAntiCheat
  Runtime (app 1826330).
- Until vfm-gpu exists the guest has no GPU path; EAC can be tested with WineD3D on llvmpipe
  (`PROTON_USE_WINED3D=1`), which is diagnostic only.
