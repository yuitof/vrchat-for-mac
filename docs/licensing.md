# Dependencies and licensing

Status: analysis as of 2026-12-11. This is engineering guidance, not legal advice. Re-check every
license at each pin update. Labels: **[V]** verified against a pinned upstream license or a cited
primary source, **[R]** reported from crate metadata or a third party, **[I]** inferred, **[U]** not yet
verified.

## 1. This project

Original code in this repository is MIT-licensed (`LICENSE`). New source files carry
`SPDX-License-Identifier: MIT`. The MIT License covers only our original work. **It does not relicense
any upstream component.** Each upstream keeps its own license, notices and attribution requirements,
including when we carry patches against it.

## 2. Components

| Component                                                                               | Use                                                                                                                                   | License                                                                                                                                                         | How we combine                                                                                                                                                                    | Obligations when distributing binaries                                                                                                                  |
| --------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **libkrun**                                                                             | VMM library (host)                                                                                                                    | Apache-2.0 **[V]**                                                                                                                                              | linked into `vfm-vmm`, plus our patch set                                                                                                                                         | Include the license and any NOTICE. State changes in modified files                                                                                     |
| rutabaga_gfx 0.1.90                                                                     | via libkrun (host)                                                                                                                    | BSD-3-Clause (crate metadata; LICENSE text) **[V]**. `src/remote/*` files are SPDX MIT **[V]**                                                                  | transitive dependency                                                                                                                                                             | Reproduce copyright and license                                                                                                                         |
| WebRTC audio processing 2.1 (freedesktop.org fork), with Abseil 20240722.0 | echo cancellation in `vfm-audio` (host, ADR-0046) | BSD-3-Clause with WebRTC's additional patent grant (`external/webrtc-apm/COPYING`, `webrtc/PATENTS`) **[V]**. Abseil Apache-2.0 (`subprojects/abseil-cpp-20240722.0/LICENSE`) **[V]** | linked statically into `vfm-vmm`, unmodified, through our MIT shim `audio/src/aec3.cc` | Reproduce WebRTC's copyright, license and patent grant. Include Abseil's license and any NOTICE. `release-assemble.sh` adds the texts to `THIRD-PARTY-NOTICES.md` and both sources to `upstream-sources.tar` |
| Other Rust crates of libkrun                                                            | host                                                                                                                                  | mostly MIT/Apache-2.0 **[U]**                                                                                                                                   | transitive                                                                                                                                                                        | Generate a notices file from `Cargo.lock` with `cargo about` or `cargo deny` before release                                                             |
| **DXMT** (`v0.81`)                                                                      | d3d11/dxgi PE DLLs and `vfm-airconv` (guest), `winemetal_noairconv.dylib` (host executor); full native build for host reference tests | **LGPL-2.1-or-later** **[V]** (MIT up to v0.80)                                                                                                                 | separate shared libraries, unmodified except for our patch files. The executor loads DXMT's Unix library dynamically. The guest helper links airconv statically as detailed below | Provide DXMT source + our patches (or a written offer). Allow relinking or replacement of the DXMT libraries. Keep DXMT notices                         |
| **vfm-gpu client** (`gpu/client`, our code, MIT)                                        | guest `winemetal.so` / host test `winemetal.dylib`                                                                                    | MIT sources; the binaries also compile DXMT's LGPL thunk sources (`winemetal_thunks.c`, `airconv_thunks.c`) and include DXMT headers for struct layouts **[V]** | the combined library is a DXMT-derived work: distribute it under LGPL-2.1-or-later                                                                                                | Ship our client sources with it (they are MIT, so compatible) and keep it a separate, replaceable shared library                                        |
| mingw-directx-headers (DXMT submodule `include/native/directx`, `9df86f23`)             | build-time headers                                                                                                                    | MinGW-w64 headers; README states LGPL v2.1 with a note that projects using them are not bound by it **[V]** (README.md, COPYING.MinGW-w64.txt)                  | build only                                                                                                                                                                        | include notices if headers end up in distributed sources                                                                                                |
| LLVM 15 (airconv)                                                                       | guest `vfm-airconv` (static, aarch64; ADR-0014); host test helper                                                                     | Apache-2.0 WITH LLVM-exception **[R]**                                                                                                                          | statically linked with DXMT's airconv into `vfm-airconv` from Ubuntu 24.04's `llvm-15-dev` (Ubuntu's patched 15.0.7), plus a header patch (`patches/llvm-project/`)                | Notice                                                                                                                                                  |
| `vfm-airconv` (`guest/airconv-helper`, our code, MIT)                                   | guest shader compiler helper                                                                                                          | MIT sources; the binary statically links DXMT's airconv and DXBCParser (LGPL-2.1+) and LLVM                                                                     | a DXMT-derived work: distribute under LGPL-2.1-or-later, with sources and object files for relinking (it is static)                                                               | as for DXMT, plus LLVM's notice. Static glibc/libstdc++ (LGPL / GPL with runtime exception): provide relinkable objects                                 |
| **FEX**                                                                                 | guest (x86-64 translation)                                                                                                            | MIT **[V]**                                                                                                                                                     | installed by Steam's FEX tool, or built from a pinned source plus a reviewed patch set (ADR-0010)                                                                                 | Notice                                                                                                                                                  |
| EAC fidelity patches for FEX (third party, `StonkGuy/FEX`)                              | maybe, guest                                                                                                                          | MIT **[R]**                                                                                                                                                     | only if needed, after review                                                                                                                                                      | Notice                                                                                                                                                  |
| **Proton**                                                                              | guest                                                                                                                                 | Valve's top-level license (BSD-style, `LICENSE.proton`) **[V]**. Bundled components under their own licenses (Wine LGPL-2.1+, DXVK zlib, …) **[V]** (`LICENSE`) | **installed by Steam**, not redistributed by us                                                                                                                                   | none for us, since we do not redistribute it                                                                                                            |
| **Wine** (inside Proton)                                                                | guest                                                                                                                                 | LGPL-2.1-or-later **[V]**                                                                                                                                       | Steam installs Proton. The development tool builds two audio modules locally from pinned Valve Wine                                                                               | Keep the Wine source pin, local audio patch and build instructions. If distributing module binaries, provide corresponding source and the LGPL notices. |
| **Linux kernel**                                                                        | guest kernel                                                                                                                          | GPL-2.0-only with syscall note **[R]**                                                                                                                          | we build and ship it inside the app or image                                                                                                                                      | Provide the corresponding source, config and patches                                                                                                    |
| Asahi TSO kernel patches                                                                | guest kernel (maybe)                                                                                                                  | GPL-2.0 **[R]**                                                                                                                                                 | patch files                                                                                                                                                                       | as for the kernel                                                                                                                                       |
| **BusyBox** (M16)                                                                       | guest userland                                                                                                                        | GPL-2.0-only **[R]**                                                                                                                                            | shipped in the minimal image                                                                                                                                                      | corresponding source                                                                                                                                    |
| **glibc**                                                                               | guest userland                                                                                                                        | LGPL-2.1-or-later **[R]**                                                                                                                                       | shipped in the image                                                                                                                                                              | source availability, relinking possibility                                                                                                              |
| Fedora packages (baseline, M4-M13)                                                      | guest userland                                                                                                                        | various                                                                                                                                                         | development baseline. Shipping a Fedora-derived image requires a per-package license manifest                                                                                     | generate the manifest from the RPM database before any release                                                                                          |
| **Buildroot** (M16)                                                                     | build tool                                                                                                                            | GPL-2.0 (tool) **[R]**                                                                                                                                          | build-time only. Output packages keep their own licenses. Buildroot's `make legal-info` produces source and license bundles                                                       | use `legal-info` output for releases                                                                                                                    |
| Steam client, Steam Linux Runtime, Steam's FEX tool                                     | guest                                                                                                                                 | proprietary / mixed, Valve **[R]**                                                                                                                              | **downloaded by the user through Steam**. Never redistributed                                                                                                                     | none. The user accepts Valve's terms                                                                                                                    |
| **VRChat**                                                                              | guest                                                                                                                                 | proprietary                                                                                                                                                     | installed by Steam. Never modified or redistributed                                                                                                                               | none                                                                                                                                                    |
| **Easy Anti-Cheat** (Proton EAC Runtime, app 1826330)                                   | guest                                                                                                                                 | proprietary (Epic)                                                                                                                                              | installed by Steam. Never modified                                                                                                                                                | none                                                                                                                                                    |
| SteamAC / SteamAC Lite                                                                  | study only                                                                                                                            | Apache-2.0. `wmtr/` BSD-3-Clause **[V]**                                                                                                                        | **no code used**                                                                                                                                                                  | none (no code copied). Credit as prior art in docs                                                                                                      |
| virtio-spec                                                                             | reference                                                                                                                             | OASIS (spec text)                                                                                                                                               | reference only                                                                                                                                                                    | none                                                                                                                                                    |
| Apple frameworks (Hypervisor, Metal, MetalFX, QuartzCore, IOSurface, AppKit, CoreAudio) | host                                                                                                                                  | Apple SDK terms                                                                                                                                                 | system frameworks                                                                                                                                                                 | none beyond the SDK terms                                                                                                                               |

## 3. Implications by artifact

Optional webcam forwarding uses the v4l2loopback module, licensed GPL-2.0-or-later
(`external/v4l2loopback/v4l2loopback.c:11` at the pin) **[V]**. A distribution that includes
the compiled module must provide its license and corresponding source. FFmpeg is supplied
by the user as a separate macOS executable.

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
   a goal and conflicts with some of these terms. Releases (ADR-0031) include the sources; the app
   is signed ad hoc, not notarized, and installed with `curl`, which sets no quarantine.

3. **Guest image.** Never contains Steam, VRChat or EAC files. A first-boot provisioning step lets
   Steam install them under the user's account. A release image built by us needs a license manifest
   (Buildroot `legal-info`, or the RPM manifest for the Fedora baseline).
4. **Patched dependencies.**
   - Patches stay under the upstream license.
   - DXMT: local only, and no AI-generated upstream submissions (DXMT `AGENTS.md`, ADR-0011).
   - libkrun: upstream submissions allowed with an `Assisted-by:` trailer (`CONTRIBUTING.md`).
   - FEX: check its contribution policy (`external/FEX/AGENTS.md`, `CLAUDE.md` exist **[V]**, not yet
     reviewed) before submitting.

## 4. Release checklist

Releases are built by `.github/workflows/release.yml` (ADR-0031). `scripts/release-assemble.sh`
adds the items below to every release.

- [x] Notices: `THIRD-PARTY-NOTICES.md` (components, licenses, where each source is) and
      `rust-crates.tsv`, generated from `Cargo.lock`.
- [x] DXMT source at the pinned commit (`upstream-sources.tar`), our patches and build scripts
      (`vrchat-for-mac-<version>-source.tar.gz`).
- [x] Kernel source (libkrun's tree), base config (libkrunfw), our config fragment, v4l2loopback.
- [x] Wine sources for the static Wine libraries in `winemetal.dll` and the audio modules.
- [x] Fedora 45 package manifests (`guest-packages.tsv`, `fex-mesa-packages.tsv`) and their
      source RPMs (`fedora-sources.tar.part*`).
- [x] `vfm-airconv` (static glibc and DXMT): Ubuntu's glibc source (`ubuntu-sources.tar`) and
      relinkable objects with a relink script (`vfm-airconv-objects.tar.gz`).
- [x] Homebrew libraries in the app (libslirp, GLib, libintl, PCRE2): sources and versions
      (`homebrew-sources.tar`). They remain replaceable dylibs.
- [x] mingw-directx-headers: header-only, and the README notes that projects using them are not
      bound by the LGPL; their source is included anyway.
- [x] Proprietary runtime files excluded: `build-rootfs.sh` fails if the image contains Steam,
      VRChat or EAC files.
- [ ] Use “VRChat” descriptively and state the launcher’s unofficial status. Check bundled
      resources, repository media and published artifacts for third-party logos and artwork. Verify
      documented permission for any included asset. See [Press Kit artwork and marks](#5-press-kit-artwork-and-marks).
      Release files, including the installer package, contain no VRChat or Steam artwork (ADR-0029). The app's display name
      "VRChat" is the project owner's open decision.

## 5. Press Kit artwork and marks

Reviewed 2026-12-14 for the unofficial macOS launcher’s Dock icon and startup splash.

- **[V]** The [official press page](https://hello.vrchat.com/press) links to the
  [Press Kit](https://drive.google.com/drive/folders/1eo1-ZGCdGXhL8b5cO0Q8BC6tfZl7H3nK) and lists
  `press@vrchat.com` for media inquiries. We found no redistribution terms for launcher use on
  that page, in the kit’s fact sheet or in the four selected source files’ metadata.
- **[V]** Section 6 of the [VRChat Terms of Service](https://hello.vrchat.com/legal), effective
  2026-11-10, gives a limited trademark license for uses within the terms and brand guidelines.
  Uses that suggest affiliation, review or approval are excluded. Section 17 reserves rights in
  Platform materials except as expressly authorized by the terms.
- **[V]** The [VRChat Partnership Brand Guide][vrchat-brand-guide] covers promotion of VRChat
  experiences and content filmed in VRChat (slides 4 and 6–8). It prescribes clear space around
  the mark (slides 5 and 9–10) and advises against applying effects or changing the logo (slide 11).
  The guide gives no example or express approval for using the wordmark as an unofficial app icon.
- **[V]** The [Video Content Guidelines](https://hello.vrchat.com/video-content-guidelines) address
  videos and screenshots users create in VRChat. The instruction to label an unaffiliated group as
  unofficial applies to VRChat Groups. [VRChat Creator Guidelines](https://hello.vrchat.com/creator-guidelines)
- **[I]** The published sources do not establish permission to commit the selected assets to Git
  or bundle them in a distributed launcher, including a free, unofficial launcher. Using the
  wordmark as the launcher’s Dock icon can suggest affiliation. The current Icon Composer prototype
  applies a glass effect to the wordmark. The README’s existing unaffiliated notice makes the
  relationship clear to its readers. Authorization to redistribute the images remains a separate
  question.

**[V]** The app is built and published without the artwork. On each Mac, the installer runs
`scripts/install-artwork.sh` from the app. It downloads the files from VRChat's official Press Kit
to a temporary local folder, adds the splash images and the icon made from the wordmark to the
installed app, signs it again and removes the temporary files. The picture viewer inside the app gets the same icon with a
white gradient in place of the blue one. The `--press-kit` option reads files
the user supplies. Use of the artwork remains subject to the applicable VRChat terms and brand
guidelines.

Before making an asset exception, document the rights holder’s published license or written grant,
the assets and approved treatments (including the crop, splash overlays and wordmark rendering),
and the allowed channels (repository source, binaries or both). Include any required notices and
identify the artwork’s terms separately from the project’s MIT license. Keep private correspondence
out of Git. [U.S. Copyright Office guidance on obtaining permission](https://www.copyright.gov/circs/m10.pdf)

[vrchat-brand-guide]: https://docs.google.com/presentation/d/e/2PACX-1vRlm7h3Vh5sjRVS478amvSywI1D7GWuMzv_kYkxOPW8dELnAVJq9Fbiqp_hnE1o2N-v2NyKOntdiaOz/pub?slide=id.g7ca235226a_0_13

## 6. Steam sign-in logo

- **[V]** On each Mac, `scripts/install-artwork.sh` (run by the installer and by default by
  `scripts/build-app.sh`) fetches the
  [SVG from Valve’s About page](https://cdn.akamai.steamstatic.com/store/about/logo_steam.svg).
  It checks the SHA-256 hash with Unix line endings: on 2026-12-17 the CDN served the file with
  CRLF, and the pinned hash matches the same bytes with LF. It changes the white fill to black and
  adds `Contents/Resources/SteamLogo.svg` to the installed app. Published apps do not contain it.
  The window displays the logo in white in Dark Mode
  and includes [Valve’s attribution](https://partner.steamgames.com/doc/marketing/branding/attribution).
  Neither SVG belongs in Git. The logo is outside the project’s MIT license.
- **[V]** The [Steam Brand Guidelines](https://shared.akamai.steamstatic.com/community_assets/images/steamworks_docs/english/steam_brandGuidelines.pdf#page=5)
  require a separate license (p. 5). Pages 7–8 describe black and white variants, spacing
  and minimum size for games. The [general guidelines](https://partner.steamgames.com/doc/marketing/branding)
  restrict prominent placement and uses suggesting Valve endorsement.
- **[I]** No permission is documented for this unofficial launcher’s sign-in form, the fill
  change or distribution of a bundle containing it. Downloading on the user's Mac does not
  establish permission. Use `--press-kit` or `scripts/build-app.sh --no-artwork` to omit the
  Steam logo. Confirm rights with Valve at `steambranding@valvesoftware.com` before using or
  distributing the branded version.

## 7. Photos on the website

- **[V]** The website's gallery (`site/index.html`, ADR-0035) embeds seven photos by VRChat players
  from Flickr, using the markup that Flickr's oEmbed endpoint returns, without Flickr's script. The
  images load from `live.staticflickr.com` at 1024 px, the largest size the photo pages offer. Each
  slide credits the photographer and links to the photo's Flickr page. The Flickr gallery images
  are served by Flickr.
- **[V]** Checked 2026-12-19: all seven are "All Rights Reserved" on Flickr, and each photo page
  reports `canShare: true`. None has a border, watermark or VRChat interface. 51813476663 shows a
  world's own music player panel in the background. The photo 54559717894, also suggested, was left
  out because it has a white border.
- **[R]** Flickr's guidelines ask that photos shown on other sites link back to their Flickr page.
- **[I]** 55490229723 shows avatars of characters from the animated series *Hazbin Hotel*, which
  belong to their creators. The site does not suggest any connection with them.
- Remove a photo from the site if its photographer asks, deletes it or turns off sharing.

### Social preview

- **[V]** The Twilight social preview (`site/vrchat-for-mac-og-twilight.png`, ADR-0040) and the
  install guide's version with other text (`site/vrchat-for-mac-og-guide.png`) use
  [Solo's pink avatar](https://knowbody.online/image/WCiM9),
  [HeliusRift's festival atrium](https://knowbody.online/image/7KA6K) and
  [HeliusRift's blue stage](https://knowbody.online/image/7KaFN). All three uploads follow the
  April 28, 2025 license change. The photographs and adapted previews are under
  [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). [Knowbody Online License](https://knowbody.online/page/terms)
- **[V]** The photos were resized proportionally, encoded as JPEG for embedding, cropped into
  window frames and rotated in the composition. The avatar crop excludes letterboxing. The landing
  page footer and PNG metadata record the credits, source URLs, modifications and license.
- **[V]** The [editable SVG](social-preview/A-Twilight.editable.svg), [outlined SVG used to render the
  PNG](social-preview/A-Twilight.svg) and [full-resolution photographs](social-preview/originals/)
  are stored in `docs/social-preview/`. The pink avatar source retains its original pixels and omits
  the VRCX metadata containing player and instance identifiers. Both HeliusRift files are byte-for-byte
  copies of the downloads. The editable SVG embeds Inter. Editors can also load the included
  [Inter.ttf](social-preview/Inter.ttf), which is distributed under the
  [SIL Open Font License 1.1](social-preview/OFL.txt).
- **[V]** The guide's version has its own [editable](social-preview/A-Twilight-guide.editable.svg) and
  [outlined](social-preview/A-Twilight-guide.svg) SVGs. Only the
  text differs, in its words and position. Both PNGs are the outlined SVG rendered at
  2400 × 1260 with `rsvg-convert` and reduced to 1200 × 630 with a Lanczos filter.

## 8. Screenshots in the guide

- **[V]** `site/guide/*.webp` (ADR-0037, ADR-0065) show only macOS and Installer windows and VRChat for Mac's own
  windows, without the Press Kit artwork or the Steam logo. `tools/guide-screenshots/capture.sh` captures the app's
  windows with sample data. The QR code in the sign-in screenshot encodes a sentence calling it a sample; it is not a
  Steam sign-in code. The pictures of the game window's controls have a plain gradient in place of the game.
- **[V]** `pictures.webp` and `widget-pictures.webp` show photos of the widget
  ([next section](#9-photos-in-the-widget)), which are under CC BY-SA 4.0. So are these two pictures. `site/guide/pictures.html`
  names the photographers, the license and the changes under each, and `site/guide/licenses.html` lists all photos.
- **[I]** The window titles and text name VRChat and Steam to say what the app works with, as the
  README does. They use no logo, artwork or game interface.
- **[I]** The guide's layout imitates Apple Support articles in type sizes, spacing and structure
  only. It copies no Apple code, fonts, icons or images and does not suggest a connection with
  Apple.
- Do not add screenshots of the game, of Steam's or VRChat's pages, or of an app with the artwork
  to the site without first documenting permission as §5 describes.

## 9. Photos in the widget

- **[V]** The *Pictures* widget (ADR-0060) contains 20 photos by HeliusRift, Solo, ASHWOLF3, Hallow O'
  Kin, santirovi, Maple_syrup7 and Hecka from Knowbody Online, selected 2026-12-26 and 2026-12-27 at
  the owner's request. [CREDITS.md](../app/widgets/Artworks/CREDITS.md) has their pages, dates, changes and the hashes of the originals. It is also in the app.
- **[V]** The [Knowbody Online License](https://knowbody.online/page/terms) is
  [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). Uploads before its change of
  April 28, 2025 stay under CC BY-NC-SA 4.0, so none of those is used. The dates are in the
  addresses of the files.
- **[V]** The widget shows the photographer's name on the photo, and a click opens the viewer, which has the name and a link to the license. The photo's page is in
  CREDITS.md, in the repository and the app. The viewer does not link to it, because later photos can come from elsewhere (the project owner). The
  release's `THIRD-PARTY-NOTICES.md` lists the photos.
- **[V]** The files are new encodings of the pixels alone. VRChat's and VRCX's metadata can name
  players and instances.
- **[I]** The photos show avatars and a festival world (Furality Somna), whose designs belong to
  their creators. The license covers the photographs. Photos with logos or well-known characters were
  left out.
- Remove a photo from the app if its photographer or the owner of an avatar in it asks.
