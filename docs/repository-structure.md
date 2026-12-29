# Repository structure

Status: **current**. Directories are created when their first real content lands, never as empty
placeholders.

```
vrchat-for-mac/
├── README.md, LICENSE, CLAUDE.md, .gitignore, .gitattributes
├── install.sh                   installer (curl … | sh): download the release, install VRChat.app;
│                                --in-place for the Homebrew cask (ADR-0032), --disk-only for
│                                guest disks added in Settings (ADR-0049)                   [exists]
├── uninstall.sh                 uninstaller (curl … | sh): remove the app and, after asking, its data [exists]
├── installer/                   what the installer package shows and runs (ADR-0047)   [exists]
├── deps/sources.lock            pinned upstreams (ADR-0001)                        [exists]
├── scripts/                     fetch-deps.sh, build, release and install scripts     [exists]
├── tools/hwprobe/               host capability probe (Swift)                      [exists]
├── tools/guide-screenshots/     captures the launcher windows for site/guide.html (ADR-0037) [exists]
├── tools/camera-probe/          Windows program that opens cameras as VRChat does, and a relay for tests [exists]
├── tools/audio-probe/           Windows program that lists and measures audio devices in Wine [exists]
├── docs/                        architecture, decisions, roadmap, risks, specs     [exists]
│                                guest disks added in Settings (ADR-0049)
├── uninstall.sh                 uninstaller (curl … | sh): remove the app and, after asking, its data
├── installer/                   what the installer package shows and runs (ADR-0047)
├── deps/sources.lock            pinned upstreams (ADR-0001)
├── scripts/                     fetch-deps.sh, build, release and install scripts
├── tools/hwprobe/               host capability probe (Swift)
├── tools/guide-screenshots/     captures the launcher windows for site/guide.html (ADR-0037)
├── docs/                        architecture, decisions, roadmap, risks, specs
│   ├── research/                upstream studies (DXMT, libkrun, ARM64EC/EAC, SteamAC)
│   └── measurements/            dated benchmark and test results (from M5)
├── patches/<upstream>/          NNNN-*.patch per upstream (licenses: docs/licensing.md)
├── gpu/                         vfm-gpu remoting (the project's core)
│   ├── proto/                   vfm_gpu_proto.h + Rust mirror crate; gen/ makes the call tables
│   ├── client/                  guest client winemetal.so (C); native-shim/ runs it on the host
│   ├── provider/                the VMM's side of the virtio-gpu transport (Rust)
│   ├── link/                    messages between the VMM and the executor processes (Rust)
│   ├── executor/                host executor (Rust + thin ObjC glue), game window, fuzzer
│   └── tests/                   D3D11 programs, a guest test of the protocol
├── vmm/                         vfm-vmm (Rust): libkrun runner and devices
├── audio/                       sound and microphone on the Mac (Rust, docs/audio.md)
├── guest/                       guest system
│   ├── kernel/                  kernel config fragment
│   ├── rootfs/                  files laid over the Fedora image, and their tests
│   ├── airconv-helper/          vfm-airconv, the shader compiler (ADR-0014)
│   ├── audio/, camera/          the guest's side of sound and the camera (C)
│   ├── input-agent/             keyboard, mouse, clipboard and display size (C)
│   ├── discord/                 Discord Rich Presence relay and Wine pipe bridge (C)
│   └── buildroot/               configuration and boot probe for the minimal guest (M16)
├── app/                         SwiftUI launcher; Updater.swift checks for releases (ADR-0033)
│                                SettingsForm.swift is the Settings window (ADR-0069)
│                                SoundControls.swift has the names of the microphone's settings
├── site/                        project website and guide, static HTML/CSS/JS (ADR-0027, ADR-0071)
├── .github/workflows/pages.yml  publishes site/ to GitHub Pages
├── .github/workflows/release.yml builds the prebuilt release (ADR-0031)
├── external/                    fetched upstream sources (ignored)
└── build/                       build outputs (ignored)
```

Rationale:

- The root **Cargo workspace** covers `vmm`, `audio`, and the GPU protocol, provider, executor,
  and host IPC crates in `gpu/`.
  The C client is built by `gpu/client/guest/build.sh` for `x86_64-linux-gnu` (Path X) and
  `aarch64-linux-gnu` (Path E).
- `gpu/` is separate from `vmm/` because the remoting protocol and executor must be testable without
  a VM (transports T0/T1).
- Guest artifacts (kernel images, rootfs images) are build outputs, never committed (`.gitignore`).
