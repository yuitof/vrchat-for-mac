# CLAUDE.md: VRChat for Mac

Durable guidance for working in this repository. Details live in `docs/`. Read `docs/README.md`
first, then the document relevant to your task.

## What this is
An unofficial, lightweight runtime that runs the official Windows build of VRChat on Apple silicon
macOS:

    VRChat (x86-64) → Proton x86-64 + FEX → ARM64 Linux microVM (libkrun + Hypervisor.framework)
    D3D11 → DXMT → our vfm-gpu remoting over virtio-gpu → host executor → Metal → Apple GPU

It is not an official port. VRChat, Steam and EAC are installed by the user through Steam.

## Hard rules
- **Easy Anti-Cheat and VRChat:**
  - Never modify, disable, spoof, hide from or short-circuit EAC.
  - Never modify VRChat binaries.
  - Never present fake hardware identity (SMBIOS/DMI, hypervisor vendor, "realism" scripts).
  - Emulator (FEX) fixes are allowed only when they make the emulator behave like Linux on x86-64
    (ADR-0010).
- **Untrusted guest:**
  - Never interpret guest-supplied values as host pointers, file paths, Mach ports or selectors.
  - Copy messages out of shared memory before validating them.
  - Validate every size, handle (type + generation), arena range and enum (`docs/gpu-remoting-poc.md` §9).
- **Primary rendering path:** no Vulkan intermediate. No DXVK, Venus, MoltenVK or virglrenderer.
- **Independent remoting:** do not use code, headers or protocol definitions from SteamAC's `wmtr`.
  Studying it is fine. Record lessons in `docs/research/steamac-study.md`.
- **Third-party files:** Keep proprietary Steam, VRChat and EAC runtime files out of the repo, guest
  images and build caches. Keep VRChat Press Kit artwork and marks outside the checkout for local
  previews. Commit or distribute them only after documenting permission covering the exact assets,
  edits, launcher use and distribution channels in `docs/licensing.md`. This applies to derived
  icons and packaged resources too. **No credentials or personal data** in commits.
- **DXMT:** LGPL-2.1+. Keep changes as local patch files. Never submit AI-generated patches upstream
  (DXMT `AGENTS.md`). libkrun accepts AI-assisted contributions only with an `Assisted-by:` trailer.

## Repository conventions
- Git object format is **SHA-256**. Never reinitialise as SHA-1. Upstreams are SHA-1, so **no
  submodules** (Git refuses them). Pin upstreams in `deps/sources.lock`, then fetch with
  `scripts/fetch-deps.sh` (`--verify` to check). Fetched sources go in `external/` (ignored).
  Patches go in `patches/<upstream>/` (ADR-0001).
- Original code is MIT, with `SPDX-License-Identifier: MIT` in new files. Upstream licenses are
  preserved (`docs/licensing.md`).
- Small, coherent local commits with descriptive messages. Never push, force-push, rewrite history or
  delete branches without explicit instruction.
- Don't add speculative scaffolding. Create directories when real content lands
  (`docs/repository-structure.md`).
- Label claims in docs **[V]** verified / **[R]** reported / **[I]** inferred, and cite
  `external/<upstream>/<path>:<line>` at the pinned commit.
- Keep docs in sync with code. Record decisions as ADRs in `docs/decisions.md` and measurements in
  `docs/measurements/`.

## Languages (ADR-0008)
- Rust: vmm, context proxy, executor core, protocol crate.
- C: guest client `winemetal.so` (built for x86_64-linux-gnu and aarch64-linux-gnu), thin glue to
  DXMT.
- Swift: macOS app.
- The protocol layout is canonical in the C header and mirrored in Rust with layout tests.

## Environment notes
- Dev machine: M1 Max, macOS 26.6, Xcode 26.2 at `/Applications/Xcode.app`. `xcode-select` points to
  the Command Line Tools, which have no `metal` compiler, so use
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun metal`. Scripts find Xcode with
  `scripts/find-xcode.sh` (any name or folder; `--metal` for one whose Metal compiler works).
- Rust 1.100 (Homebrew). Swift 6.3. Docker Desktop available for Linux builds. Homebrew: meson,
  ninja, mingw-w64, libslirp.
- Host page size 16 KiB. Guest must use 4 KiB pages (FEX). Blobs mapped into the guest are 16 KiB
  aligned.

## Commands
- `scripts/fetch-deps.sh [names…] | --verify | --list`: fetch and verify upstream sources.
- `swift tools/hwprobe/hwprobe.swift`: print host capabilities as JSON.
- Releases: `.github/workflows/release.yml` builds them on GitHub Actions; a tag `v*` publishes.
  `scripts/build-pkg.sh` packs a release's app and system image into `VRChat-for-Mac.pkg`, which the
  website links to (ADR-0047). `install.sh` installs the latest release, `install.sh --from-source`
  builds locally, `uninstall.sh` removes everything (ADR-0031). No LLVM is compiled (ADR-0030).
- `scripts/check-proton.py`: tell whether Valve changed the Wine source that our modules replace or call (ADR-0067).
- `scripts/check-site.py`: check the website's links and anchors and the order of the guide's pages (ADR-0065).
- Prebuilt image locally: `scripts/build-rootfs.sh --image FILE`. Test it as a separate instance
  (`VFM_INSTANCE=name`); never overwrite the default instance's disk.

## Current state
See `docs/roadmap.md`, `docs/measurements/2026-12-12-m10-m13.md` and `2026-12-13-f2-airconv.md`.
M4-M10 and M12-M15 done; VRChat runs on the GPU path at 60 fps in the home world, with sound (virtio-snd +
CoreAudio); shaders are translated in the guest (`vfm-airconv`, ADR-0014). Next: heavier worlds and long sessions
(M18), other Macs (M17), ARM64EC and a Unity sample (M11), the minimal guest (M16).
- The VM disk holds the user's Steam login and VRChat. Preserve the live `system.img` and SSH
  key pair in `~/Library/Application Support/VRChat for Mac/Instances/default/`;
  use `scripts/guest-install-dev.sh` and `scripts/vm-restart.sh` (stops Steam cleanly first).
- Fuzz the executor after validation changes: `target/release/vfm-gpu-fuzz
  build/dxmt-host/src/nativemetal/winemetal_noairconv.dylib [sessions] [calls] [seed]` (F2).
- After changing the protocol schema: `python3 gpu/proto/gen/winemetal_schema.py` (0 problems)
  and `gen_tables.py`; rebuild client and executor together (the digest must match).
