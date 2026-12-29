# Repository structure

Status: **current** for directories that exist; **proposed** for the rest, which are created when
their first real content lands. Empty placeholder directories are not created.

```
vrchat-for-mac/
├── README.md, LICENSE, CLAUDE.md, .gitignore, .gitattributes      [exists]
├── install.sh                   installer (curl … | sh): download the release, install VRChat.app;
│                                --in-place for the Homebrew cask (ADR-0032), --disk-only for
│                                guest disks added in Settings (ADR-0049)                   [exists]
├── uninstall.sh                 uninstaller (curl … | sh): remove the app and, after asking, its data;
│                                --from-app for VRChat > Uninstall (ADR-0063)        [exists]
├── installer/                   what the installer package shows and runs (ADR-0047)   [exists]
├── deps/sources.lock            pinned upstreams (ADR-0001)                        [exists]
├── scripts/                     fetch-deps.sh, build, release and install scripts     [exists]
├── tools/hwprobe/               host capability probe (Swift)                      [exists]
├── tools/guide-screenshots/     captures the launcher windows for site/guide.html (ADR-0037) [exists]
├── docs/                        architecture, decisions, roadmap, risks, specs     [exists]
│   ├── research/                upstream studies (DXMT, libkrun, ARM64EC/EAC, SteamAC)
│   └── measurements/            dated benchmark and test results (from M5)
├── patches/<upstream>/          NNNN-*.patch per upstream, with LICENSE-NOTE        [M4/M8/M10]
├── gpu/                         vfm-gpu remoting (the project's core)              [M5-M10]
│   ├── proto/                   vfm_gpu_proto.h + Rust mirror crate
│   ├── executor/                host executor (Rust + thin ObjC/C glue to DXMT)
│   ├── client/                  guest client: libvfmgpu + winemetal.so (C)
│   └── tests/                   native triangle, loopback, fuzz targets, benchmarks
├── vmm/                         vfm-vmm (Rust): libkrun runner, context proxy, devices [M4/M8]
├── guest/                       guest system                                         [M4]
│   ├── kernel/                  kernel config fragment (+ patches/linux)
│   ├── rootfs/                  baseline rootfs build (container) → later buildroot/
│   ├── agent/                   guest agent (lifecycle, launch, focus/cursor info)
│   ├── discord/                 Discord Rich Presence relay and Wine pipe bridge (C)  [exists]
│   └── buildroot/               configuration and boot probe for the minimal guest [M16]
├── app/                         SwiftUI launcher; Updater.swift checks for releases (ADR-0033) [M15]
│                                GameSidebar.swift was the game window's Settings panel (ADR-0048), unused since ADR-0069
│                                SoundField.swift is its field for the microphone, Counter.swift the
│                                numbers that roll, GlassDrops.swift the shape of the bar's glass, and
│                                GlassLens.* the clear glass that bends what is under it (ADR-0054)
│                                widgets/ is the widget extension; WidgetExport.swift writes what it
│                                shows, and both use WidgetData.swift (ADR-0060)
│                                viewer/ is VRChat Pictures; ArtworkStore.swift gets new artworks (ADR-0062)
│                                SoundControls.swift has the names, symbols and limits of the microphone's settings
├── site/                        project website and guide, static HTML/CSS/JS (ADR-0027, ADR-0065) [exists]
├── .github/workflows/pages.yml  publishes site/ to GitHub Pages                    [exists]
├── .github/workflows/release.yml builds the prebuilt release (ADR-0031)            [exists]
├── external/                    fetched upstream sources (ignored)
└── build/                       build outputs (ignored)
```

Rationale:

- The root **Cargo workspace** covers `vmm`, `audio`, and the GPU protocol, provider, executor,
  and host IPC crates in `gpu/`.
  The C client is built with a small Makefile or Meson file per target triple: `x86_64-linux-gnu`
  for Path X and `aarch64-linux-gnu` for Path E.
- `gpu/` is separate from `vmm/` because the remoting protocol and executor must be testable without
  a VM (transports T0/T1).
- Guest artifacts (kernel images, rootfs images) are build outputs, never committed (`.gitignore`).
