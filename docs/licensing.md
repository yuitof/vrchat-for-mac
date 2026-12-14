# Dependencies and licensing

Status: analysis as of 2026-12-11. This is engineering guidance, not legal advice. Re-check every
license at each pin update. Labels: **[V]** verified from the upstream LICENSE file at the pinned
revision, **[R]** reported, from crate metadata or a third party, **[U]** not yet verified.

## 1. This project

Original code in this repository is MIT-licensed (`LICENSE`). New source files carry
`SPDX-License-Identifier: MIT`. The MIT License covers only our original work. **It does not relicense
any upstream component.** Each upstream keeps its own license, notices and attribution requirements,
including when we carry patches against it.

## 2. Components

| Component | Use | License | How we combine | Obligations when distributing binaries |
|---|---|---|---|---|
| **libkrun** | VMM library (host) | Apache-2.0 **[V]** | linked into `vfm-vmm`, plus our patch set | Include the license and any NOTICE. State changes in modified files |
| rutabaga_gfx 0.1.90 | via libkrun (host) | BSD-3-Clause (crate metadata; LICENSE text) **[V]**. `src/remote/*` files are SPDX MIT **[V]** | transitive dependency | Reproduce copyright and license |
| Other Rust crates of libkrun | host | mostly MIT/Apache-2.0 **[U]** | transitive | Generate a notices file from `Cargo.lock` with `cargo about` or `cargo deny` before release |
| **DXMT** (`v0.81`) | d3d11/dxgi PE DLLs and `vfm-airconv` (guest), `winemetal_noairconv.dylib` (host executor); full native build for host reference tests | **LGPL-2.1-or-later** **[V]** (MIT up to v0.80) | separate shared libraries, unmodified except for our patch files. The executor loads DXMT's Unix library dynamically. The guest helper links airconv statically as detailed below | Provide DXMT source + our patches (or a written offer). Allow relinking or replacement of the DXMT libraries. Keep DXMT notices |
| **vfm-gpu client** (`gpu/client`, our code, MIT) | guest `winemetal.so` / host test `winemetal.dylib` | MIT sources; the binaries also compile DXMT's LGPL thunk sources (`winemetal_thunks.c`, `airconv_thunks.c`) and include DXMT headers for struct layouts **[V]** | the combined library is a DXMT-derived work: distribute it under LGPL-2.1-or-later | Ship our client sources with it (they are MIT, so compatible) and keep it a separate, replaceable shared library |
| mingw-directx-headers (DXMT submodule `include/native/directx`, `9df86f23`) | build-time headers | MinGW-w64 headers; README states LGPL v2.1 with a note that projects using them are not bound by it **[V]** (README.md, COPYING.MinGW-w64.txt) | build only | include notices if headers end up in distributed sources |
| LLVM 15 (airconv) | guest `vfm-airconv` (static, aarch64; ADR-0014); host test helper | Apache-2.0 WITH LLVM-exception **[R]** | statically linked with DXMT's airconv into `vfm-airconv`, plus a header patch (`patches/llvm-project/`) | Notice |
| `vfm-airconv` (`guest/airconv-helper`, our code, MIT) | guest shader compiler helper | MIT sources; the binary statically links DXMT's airconv and DXBCParser (LGPL-2.1+) and LLVM | a DXMT-derived work: distribute under LGPL-2.1-or-later, with sources and object files for relinking (it is static) | as for DXMT, plus LLVM's notice. Static glibc/libstdc++ (LGPL / GPL with runtime exception): provide relinkable objects |
| **FEX** | guest (x86-64 translation) | MIT **[V]** | installed by Steam's FEX tool, or built from a pinned source plus a reviewed patch set (ADR-0010) | Notice |
| EAC fidelity patches for FEX (third party, `StonkGuy/FEX`) | maybe, guest | MIT **[R]** | only if needed, after review | Notice |
| **Proton** | guest | Valve's top-level license (BSD-style, `LICENSE.proton`) **[V]**. Bundled components under their own licenses (Wine LGPL-2.1+, DXVK zlib, …) **[V]** (`LICENSE`) | **installed by Steam**, not redistributed by us | none for us, since we do not redistribute it |
| **Wine** (inside Proton) | guest | LGPL-2.1-or-later **[V]** | Steam installs Proton. The development tool builds two audio modules locally from pinned Valve Wine | Keep the Wine source pin, local audio patch and build instructions. If distributing module binaries, provide corresponding source and the LGPL notices. |
| **Linux kernel** | guest kernel | GPL-2.0-only with syscall note **[R]** | we build and ship it inside the app or image | Provide the corresponding source, config and patches |
| Asahi TSO kernel patches | guest kernel (maybe) | GPL-2.0 **[R]** | patch files | as for the kernel |
| **BusyBox** (M16) | guest userland | GPL-2.0-only **[R]** | shipped in the minimal image | corresponding source |
| **glibc** | guest userland | LGPL-2.1-or-later **[R]** | shipped in the image | source availability, relinking possibility |
| Fedora packages (baseline, M4-M13) | guest userland | various | development baseline. Shipping a Fedora-derived image requires a per-package license manifest | generate the manifest from the RPM database before any release |
| **Buildroot** (M16) | build tool | GPL-2.0 (tool) **[R]** | build-time only. Output packages keep their own licenses. Buildroot's `make legal-info` produces source and license bundles | use `legal-info` output for releases |
| Steam client, Steam Linux Runtime, Steam's FEX tool | guest | proprietary / mixed, Valve **[R]** | **downloaded by the user through Steam**. Never redistributed | none. The user accepts Valve's terms |
| **VRChat** | guest | proprietary | installed by Steam. Never modified or redistributed | none |
| **Easy Anti-Cheat** (Proton EAC Runtime, app 1826330) | guest | proprietary (Epic) | installed by Steam. Never modified | none |
| SteamAC / SteamAC Lite | study only | Apache-2.0. `wmtr/` BSD-3-Clause **[V]** | **no code used** | none (no code copied). Credit as prior art in docs |
| virtio-spec | reference | OASIS (spec text) | reference only | none |
| Apple frameworks (Hypervisor, Metal, MetalFX, QuartzCore, IOSurface, AppKit, CoreAudio) | host | Apple SDK terms | system frameworks | none beyond the SDK terms |

## 3. Implications by artifact

1. **Source repository (MIT).** It contains only our code, documentation, manifests and patch files.
   Patch files against an upstream are derivative works of that upstream and carry that upstream's
   license. Each patch directory (`patches/<upstream>/`) will hold a `LICENSE-NOTE` naming it.
2. **macOS app bundle.** Contains:
   - our MIT binaries;
   - libkrun (Apache-2.0) and Rust crates;
   - DXMT host libraries (LGPL), as separate dylibs;
   - the guest kernel (GPL) and possibly a guest image.

   Required: a third-party notices file, and source for the GPL/LGPL parts, either included or by
   written offer. The DXMT dylibs must be replaceable by the user. Mac App Store distribution is not
   a goal and conflicts with some of these terms. Use direct distribution with notarization.
3. **Guest image.** Never contains Steam, VRChat or EAC files. A first-boot provisioning step lets
   Steam install them under the user's account. A release image built by us needs a license manifest
   (Buildroot `legal-info`, or the RPM manifest for the Fedora baseline).
4. **Patched dependencies.**
   - Patches stay under the upstream license.
   - DXMT: local only, and no AI-generated upstream submissions (DXMT `AGENTS.md`, ADR-0011).
   - libkrun: upstream submissions allowed with an `Assisted-by:` trailer (`CONTRIBUTING.md`).
   - FEX: check its contribution policy (`external/FEX/AGENTS.md`, `CLAUDE.md` exist **[V]**, not yet
     reviewed) before submitting.

## 4. Release checklist (to complete before any binary release)

- [ ] Notices for every Rust crate, generated from `Cargo.lock`.
- [ ] DXMT source tarball at the pinned commit, our patches, and build instructions.
- [ ] Kernel source, config and patches. BusyBox and glibc sources, or Buildroot `legal-info`.
- [ ] mingw-directx-headers license verified.
- [ ] No proprietary files in any artifact (scripted check against `steamapps`, `*.exe`, EAC paths).
- [ ] Trademark use: "VRChat" appears only descriptively, with the unofficial status stated
      (README). No VRChat, Valve or Epic logos.
