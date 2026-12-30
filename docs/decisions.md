# Architecture decision records

Each record: context → decision → consequences. Status is **accepted**, **provisional** (pending
evidence from a named milestone), or **superseded**. Add new records at the end and never renumber.

---

## ADR-0001: SHA-256 repository with pinned, script-fetched upstreams (accepted)

**Context.** This repository uses SHA-256 object IDs. Every upstream we depend on is SHA-1. Verified
with Git 2.56.1: `git submodule add` of a SHA-1 repo fails with *"cannot add a submodule of a
different hash algorithm"*, and `git fetch` from one fails with *"mismatched algorithms: client
sha256; server sha1"*. That rules out submodules and `git subtree`.

**Decision.** Pin every upstream in `deps/sources.lock` by full commit ID (git) or SHA-256 (archives).
`scripts/fetch-deps.sh` fetches them into the ignored `external/` directory and verifies them. Our
modifications live as patch files in this repository (`patches/<upstream>/NNNN-*.patch`) and are
applied by the build scripts. CI uses the same script.

**Consequences.** No cross-format Git plumbing. Updating a dependency means editing the pin and
re-testing. Patch sets stay reviewable as files. See [dependency-management.md](dependency-management.md).

## ADR-0002: Remote the GPU at DXMT's unixlib boundary (accepted)

**Context.** Two required candidates (DXMT-internal vs D3D11 API) are compared in
[remoting-boundary.md](research/remoting-boundary.md).

**Decision.** Remote DXMT's `__wine_unix_call` table (winemetal unix calls). The guest uses DXMT's PE
DLLs with a replacement `winemetal.so`. The host executor reuses DXMT's Unix-side Metal functions and
airconv after validation.

**Consequences.** DXMT's D3D11 front end runs in the guest, translated by FEX under x86-64 Proton
(cost to be measured in M18). The client is coupled to the DXMT version's call table, so it is built
per pinned DXMT. The wire protocol has its own stable opcodes.

## ADR-0003: Independent protocol with typed opaque handles and copy-then-validate (accepted)

**Context.** DXMT's in-process ABI uses host pointers as handles and process pointers in command
lists. The guest is untrusted. SteamAC's existing remoting passes DXMT handles and is explicitly not a
security boundary ([study](research/steamac-study.md)).

**Decision.** Our own wire protocol ([PoC spec](gpu-remoting-poc.md)):

- 64-bit handles = type | generation | index, allocated by the client, validated by the host.
- Memory references as `(arena, offset, length)`.
- Messages copied out of shared memory before validation.
- Sticky per-context error state.
- Protocol version negotiation.

No SteamAC code or headers are used.

**Consequences.** Most creations are asynchronous, so fewer round trips. The host needs per-type
tables and per-opcode validators, which is more code but auditable and fuzzable.

**Amendment (2026-12-29).** The proof of concept's own object and render opcodes are removed. DXMT's
calls (protocol v1) had replaced them, no released client sent them, and an untrusted guest could
still reach them.

## ADR-0004: Executor in a separate, sandboxed host process (accepted; implemented by ADR-0015)

**Context.** DXMT exposes GPU virtual addresses to its front end, and those are written into argument
buffers ([DXMT internals §3.4](research/dxmt-internals.md)). A hostile guest can make the GPU access
any address in the executor's GPU address space. airconv/LLVM parses guest bytecode.

**Decision.** Run the executor as its own process with an App Sandbox profile: no network, file access
limited to its cache directory, no Mach service registration, one per VM. The vmm and app hold no
GPU resources of the executor. An in-process mode behind the same interface is allowed for
development and the loopback tests only.

**Consequences.** Blob memory must be shared across processes, and `hv_vm_map` on such memory must be
verified (risk R-TECH-3). Doorbells and fences cost one IPC hop. Frames reach the app as IOSurfaces.

## ADR-0005: VRChat runs on x86-64 Proton under FEX; ARM64EC Proton for tests (accepted)

**Context.** [ARM64EC/EAC analysis](research/arm64ec-proton-and-eac.md): EAC's Proton module is
x86-64 Linux code that ARM64EC Proton cannot load. The x86-64 path with FEX is reported to run
genuine EAC.

**Decision.** VRChat uses Path X. The client and DXMT are built for both x86-64 and
aarch64/ARM64X. Path E is used for D3D11 test programs and as the future path if Epic supports it.

**Consequences.** Wine and DXMT's front end are translated for VRChat. FEX fidelity for EAC may need a
reviewed FEX patch set (ADR-0010). Evaluate a FEX host thunk for the client (M18).

## ADR-0006: Baseline guest userland: Fedora aarch64 rootfs (provisional, M4/M12)

**Context.** The plan calls for a working baseline on a standard ARM64 distribution before Buildroot.
Requirements: glibc and aarch64, FEX availability, a proven Steam + FEX + Proton stack on non-Valve
ARM64 Linux, and a rootfs reproducible from a container.

**Decision.** Use a Fedora aarch64 rootfs built with `dnf --installroot` in a container, with our own
kernel. Rationale: the Asahi Linux ecosystem (Fedora Asahi Remix + muvm + FEX) is where x86-64 Steam,
Proton and the VRChat/EAC proof of concept were reported working **[R]**. Alternatives:
Debian/mmdebstrap (also reasonable) and Valve's ARM64 SteamOS image (rejected for the baseline: full
desktop OS with A/B update machinery, against the minimal-system goal).

**Consequences.** Confirm by booting the rootfs in M4 and running Steam in M12. Revert to Debian if
Fedora's userland causes friction.

## ADR-0007: Hybrid storage: sparse raw system image plus virtio-fs for user data (provisional, M14)

**Decision.** `system.img` is a sparse raw image on virtio-blk with discard. Its size is set at
creation but nothing is preallocated, and APFS stores it sparsely (`supports_sparse_files: true`
measured by `tools/hwprobe`). Candidate host directories over virtio-fs are listed in
[architecture §5](architecture.md). Each moves to virtio-fs only after compatibility and performance
tests (case sensitivity: the default APFS volume here is case-insensitive per `hwprobe`; symlinks;
locks; permissions; I/O).

**Screenshots.** Mount the user-selected Mac folder as a dedicated virtio-fs share, with
`~/Pictures/VRChat` as the default. The guest exports completed images from the Proton
Pictures directory and the game installation without altering how VRChat saves them. Preserve
month folders and publish each image atomically so Finder sees the complete file. The game's
installation stays on ext4.

**Manual file sharing.** Keep the general-purpose share available through `vfm-vmm --share`
for development and troubleshooting. The launcher offers the dedicated screenshot destination.

## ADR-0008: Implementation languages (accepted)

| Component | Language | Reason |
|---|---|---|
| vmm, context proxy, executor core (decode, validate, tables, scheduling), protocol crate | **Rust** | Memory safety where untrusted input is parsed; libkrun is Rust |
| Executor ↔ DXMT Unix functions, airconv, Metal glue | **C / Objective-C** (thin) | DXMT's Unix side is C/ObjC. Call it rather than port it |
| Guest client `winemetal.so` | **C** (C11) | It is a Wine unixlib loaded into Wine's process. No runtime, trivial x86-64/aarch64 cross builds, and FEX's thunk generator consumes C headers |
| App | **Swift** (AppKit, Metal, GameController, CoreAudio) | Native platform integration |
| Protocol definition | C header as the canonical layout, mirrored by `#[repr(C)]` Rust types with compile-time size/offset assertions and a cross-language layout test | One source of truth without a code generator dependency |

## ADR-0009: Minimum macOS 15, tested on 26.6 (superseded by ADR-0059)

**Context.** [apple-silicon-compatibility.md](apple-silicon-compatibility.md): libkrun needs macOS 14+.
DXMT enables Metal 3.2 behaviour and residency sets on 15+. The HVF `ACTLR_EL1` (TSO) register is 15+.
The 4 KiB IPA granule is 26+.

**Decision.** Support macOS 15 and later. Use 26-only features (4 KiB IPA granule) opportunistically.
macOS 14 is not targeted.

## ADR-0010: No spoofing; emulator fidelity fixes only (accepted)

**Decision.**

- Never modify, disable, spoof, hide from or short-circuit EAC, and never modify VRChat binaries.
- Do not present fake hardware identity (SMBIOS/DMI strings, hypervisor CPUID vendor, hostnames
  chosen to look like physical machines).
- Patches to FEX are acceptable only when they make the emulator behave as Linux on x86-64 does, they
  are reviewed and documented, and they do not single out EAC.
- If EAC refuses our genuine, unmasked environment, we report that and do not work around it.

## ADR-0011: DXMT modifications are a local, LGPL-compliant patch set (accepted)

**Context.** DXMT is LGPL-2.1-or-later and forbids AI-generated contributions (`AGENTS.md`).

**Decision.** Keep DXMT changes minimal, as patch files under `patches/dxmt/`. Ship DXMT as separate
shared libraries, with source and patches available, to satisfy the LGPL. Do not submit AI-generated
patches upstream. If a change should go upstream, a human maintainer writes and submits it
independently. Our MIT code interacts with DXMT through its existing interfaces (the unix-call table
and its exported Unix functions).

## ADR-0012: Guest networking on virtio-net with user-mode NAT (libslirp), not TSI (accepted)

**Context.** libkrun's TSI hijacks guest AF_INET sockets onto vsock. Steam's client checks its
loopback IPC peers with `lsof`, which cannot see TSI sockets, so Steam's UI never attaches
([steam-arm64.md](research/steam-arm64.md)). TSI also publishes guest listeners on the Mac at the
address the guest binds (0.0.0.0 would reach the LAN). Running a downloaded gvproxy binary was not
acceptable in this environment.

**Decision.** virtio-net (no offloads) over a datagram socketpair to libslirp running inside
`vfm-vmm` (`vmm/src/net_slirp.c`): guest 10.0.2.15/24 by DHCP, DNS proxy 10.0.2.3, no access to the
Mac's loopback, host forwards bound to 127.0.0.1 only.

**Consequences.** Real guest TCP/IP semantics (loopback, `/proc/net`, UDP for VRChat's Photon).
libslirp (BSD-3, depends on glib) must be bundled for release. Throughput is lower than a kernel
path; measure in M18.

## ADR-0013: Linux-fidelity FEX build for Easy Anti-Cheat (accepted by the project owner, 2026-12-11)

**Context.** With Steam's stock FEX-2612, VRChat's genuine EAC stops at Wine module mapping with
`210, 'Unexpected error (#1)'` ([steam-arm64.md](research/steam-arm64.md)); the cause is FEX
emulation fidelity (ptrace view, signals, `/proc`), not VM detection.

**Decision.** Build FEX from the third-party branch `StonkGuy/FEX` tag `eac-2611.1`
(`ca1beb465ff625fc1cf223918a9b03af537a0f4a`, MIT; FEX-2611.1 plus Linux/x86 fidelity patches, each
with a test against native behaviour) with `scripts/build-fex-eac.sh`, and install it into Steam's
FEX compatibility tool in the guest (`install-fex-eac`, Valve's binaries backed up, re-applied on
every Steam start). EAC and VRChat stay unmodified; no environment masking (ADR-0010). Chosen by the
project owner over writing a minimal patch set or waiting for upstream.

**Consequences.** We depend on a third-party patch series until upstream FEX includes equivalent
fixes; track both and switch back to Steam's FEX when it suffices. The fork's DiskCache format
differs from Valve's. Result: EAC `301, 'Easy Anti-Cheat successfully loaded in-game'` (M13 partial).

## ADR-0014: Shader translation runs in the guest, in a native helper (accepted by the project owner, 2026-12-12)

**Context.** DXMT's shader compiler, airconv (DXBC → Metal AIR, built on LLVM 15), ran inside the
host executor on bytecode supplied by the guest: the largest body of complex parsing code on the
Mac fed with untrusted input (user-made avatars and worlds bring their own shaders). airconv needs
no GPU, its input comes from the guest, and its reflection output is consumed by DXMT's front end
in the guest; only the finished AIR has to reach Metal.

**Decision.** Translate in the guest. The vfm-gpu client answers DXMT's airconv calls
(`thunk_SM50*`, marked "guest-local" in the schema) itself, through `vfm-airconv`
(`guest/airconv-helper/`): DXMT's airconv and LLVM 15 linked into a static, native aarch64 binary
that the client starts next to the game (double fork, socketpair on fd 3, one connection per
compiling thread at a time, pooled; protocol in `gpu/client/vfmg_airconv.h`). It is built in an
arm64 Fedora container with clang (as DXMT is), LLVM 15 built there with GCC, DXBCParser with
exceptions (it throws) and a header-only LLVM patch (`patches/llvm-project/0001`): where
`uint64_t` is `unsigned long`, DXMT's `0ull` element indices match no `IRBuilder` overload exactly. Native, because the game process is
x86-64 under FEX (ADR-0005) and LLVM translated by FEX would make shader stutter worse; FEX runs a
native executable started from a translated process directly, also inside Steam's runtime
container (verified). The executor refuses the airconv calls with a clean `Unsupported`; the Mac
receives AIR through `DispatchData_alloc_init` and hands it to Metal (`newLibrary`), whose own
compiler runs in Apple's compiler service. The host test loop uses a macOS build of the same helper.

**Consequences.** The host no longer parses DXBC; about a dozen special protocol calls and the
host-side shader, bitcode and error objects are gone. AIR from the guest remains untrusted input to
Metal's compiler (unavoidable: the GPU must run the game's shaders). The guest ships one more binary
(`vfm-airconv`, installed next to `winemetal.so` in `proton-dxmt`). A missing or crashed helper
makes shader creation fail (the game sees compile errors), and a new helper is started on the next
connection. The protocol digest changed: the Mac side and the guest client must be deployed
together. DXMT's host shader cache (SQLite) is unchanged; it stores AIR.

## ADR-0015: One sandboxed executor process per guest GPU context (accepted by the project owner, 2026-12-13)

**Context.** ADR-0004 decided a separate, sandboxed executor, but until now the executor ran as a
thread inside `vfm-vmm`. There, anything going wrong in the GPU path took the whole VM with it: a
Metal or DXMT crash ended the VM, a macOS GPU ban (after GPU hangs) left the VM running with a frozen
picture until it was restarted, and guest-controlled GPU work and executor bugs shared a process
with the VM, its disk images and the network.

**Decision.** The vfm-gpu provider stays in `vfm-vmm` (libkrun calls it), but each guest context
gets its own `VRChat --link` process. `gpu/link/` provides shared-memory and IPC
support to both processes without linking the VMM provider to Metal or AppKit.

- The provider allocates blobs as shared memory with no name, maps them for libkrun, and passes each
  to the executor as a descriptor over a Unix socket (the executor's fd 3). Doorbells use a pipe
  written without blocking; the executor reports progress (`WAKE`) so the provider completes
  fences, which it checks against the control blob as before.
- The executor is spawned with nothing of the VMM but that socket (`POSIX_SPAWN_CLOEXEC_DEFAULT`)
  and enters a Seatbelt sandbox before it maps guest memory or loads DXMT. Metal, AppKit and the
  window server need much of the system, so the profile starts from the system's defaults and takes
  away the user's files (nothing in the home folder but preferences, fonts, its own binaries and
  DXMT, and the shader cache), writes elsewhere than its caches, starting programs, and the network
  except the input port on loopback. It does not restrict Mach services or IOKit.
  Since 2026-12-28 it can read its whole app bundle, not only the programs in it: in an app in the home
  folder, Metal's lookup of the main bundle crashed every executor when it started. **[V]** On macOS 26.6 the
  same app then ran `gpu/tests/guest-v1` 20 times out of 20 from the home folder (0 before), and VRChat reached
  the home world in two of three starts there. In the first, the game paused for 105 s while signing in and then
  could not connect to its network region. The cause is not known; **[R]** the project owner believes that this
  happens with VRChat on Windows too. **[V]** `sandbox_check` on the running executors: the
  bundle is readable and not writable, and Documents, `.ssh`, the keychains, the guest disk, its SSH key and a file
  next to the app are not readable.
- The executor owns the context's windows (AppKit on its main thread); `vfm-vmm` no longer runs an
  AppKit loop.
- If the executor dies, the provider marks the context LOST in the error record and completes every
  fence; the guest client then ends the program (DXMT cannot recover a lost device). A new program
  gets a new executor.

**Consequences.** An executor failure has a separate process lifecycle. In a forced-exit test, the
VM kept running and the next test launch rendered with new executors. The sandbox limits what
an executor can access on the CPU. Guest-controlled AIR still reaches Apple's compiler service,
and submitted shaders run on the host GPU. Per-process GPU memory isolation is unverified
(R-SEC-1). Synchronous round trips gain one local hop (VRChat measured at 60 fps in the home
world). Game windows appear under the executor's name in the Dock. An allow-list of Mach services
and IOKit classes is future work.

## ADR-0016: Window backing pixels drive desktop render resolution

**Decision.** The macOS executor supplies the content view's backing dimensions in the
existing layer query. The local DXMT patch requests a Win32 resize when those dimensions
change, and the game resizes its own swapchain. The VM sizes the Xvnc desktop at startup
using the connected displays' backing dimensions, with an explicit `--geometry` override.

**Reason.** Moving a window or entering macOS fullscreen changes the number of pixels the
game needs to render. Changing the Xvnc display mode during play caused Wine to rescale its
X11 window, which in turn triggered further guest desktop growth in the pointer path **[V]**.
Keeping the desktop mode stable lets the game window and its render surface resize together.
[Apple's Metal window guidance](https://developer.apple.com/documentation/metal/managing-your-game-window-for-metal-in-macos) · [Implementation](m10-dxmt-integration.md) · [Measurements](measurements/2026-12-13-f2-airconv.md#vrchat-render-resolution-follows-the-mac-window)

**Follow-up.** AppKit handles requests from both the Mac and game window controls. The guest
monitor mode follows the focused Mac window's display, in both directions between smaller and
larger displays. Only AppKit display geometry drives those changes. DXMT synchronizes Wine
to the acknowledged desktop size before issuing the Win32 window resize.

## ADR-0017: Let the game view release a gameplay pointer lock on idle (superseded by ADR-0044)

**Superseded.** The idle release also fired on ordinary pauses. It was removed. The
launcher now reports Mission Control and system panels from Accessibility events (ADR-0044).

**Decision.** A gameplay click arms the focused game view and disconnects physical mouse
movement from the macOS pointer. The view forwards the motion deltas to the guest and assigns a
transparent cursor to the game image. Pointer visibility stays scoped to that view.

**Idle release.** The view checks every 100 ms and reconnects the pointer after 300 ms with no
gameplay motion. An ordinary pause also releases the lock. A fresh movement event inside the
armed game view resumes the lock while the guest is confined. Menu entry, focus loss, and
Shift-Command-Escape clear the armed state, so a new click is needed to start gameplay capture.
The first event after locking is discarded because it can include earlier pointer movement.

**Reason.** Mission Control can receive movement while VRChat remains active and its window
remains key. The game view received no motion events during the earlier overview probe **[V]**.
A previous implementation moved the associated cursor back to the game center on gameplay
events. System cursor hiding covered shake-to-locate, and affected the display cadence in an
immediate-presentation trace **[V]**.
[Idle pointer lock measurements](measurements/2026-12-21-idle-pointer-lock.md)
[Presentation measurements](measurements/2026-12-16-frame-pacing.md#december-21-comparison-of-system-and-transparent-cursor-hiding)

**Confinement updates.** The focused view subscribes on its existing input connection. The guest
sends a snapshot and subsequent changes based on X11 structure and cursor notifications. Closing
the connection on focus loss releases guest input and ends the subscription. Refocusing gets a
fresh snapshot. Pre-subscription agents use the legacy query protocol.

## ADR-0018: Forward Mac audio devices over virtio-vsock (accepted)

**Decision.** Enumerate and open devices in the VM launcher using Core Audio. Carry device snapshots
and per-endpoint PCM over a private Unix socket mapped to a guest vsock port. Publish the endpoints
through PipeWire and its PulseAudio interface for Proton. Remove the earlier two-stream virtio-snd
device from the launcher and the libkrun patch set.

**Reason.** The earlier ALSA card exposed a fixed playback and capture pair **[V]**. The separate
service can add and remove named endpoints without changing guest hardware topology. The current
Valve Wine build caches its PulseAudio device lists, so the derived Proton tool refreshes them and
reports Windows endpoint state changes. See [audio forwarding](audio.md).

**Consequences.** The primary Fedora guest needs PipeWire, its PulseAudio server and WirePlumber.
The audio-only Wine patch must be validated against later Proton releases. macOS microphone
permission still belongs to the app responsible for launching the VM.

## ADR-0019: Keep Press Kit branding out of shared builds until cleared

**Context.** The prototype uses VRChat’s wordmark for the Dock icon and three images from its
Press Kit for the splash. The public terms and brand guide cover limited trademark uses and
give examples for promoting VRChat experiences **[V]**. They do not establish permission for
our launcher branding and redistribution **[I]**. [Licensing review](licensing.md#5-press-kit-artwork-and-marks)

**Decision.** Keep these assets and their derivatives outside the checkout as local build inputs.
Ship the splash and icon build support independently. Require documented clearance for the exact
files, treatments and distribution channels before adding a branding exception.

**Consequences.** A checkout can build the launcher without obtaining the Press Kit. Public source
and binary releases can use original artwork. The local build can continue to use supplied artwork
for previewing the chosen design.

## ADR-0020: Forward the webcam through virtio-vsock and v4l2loopback (accepted; capture replaced by ADR-0066)

**Context.** Windows camera consumers in the guest need a Linux capture device that the
Proton build can expose through Windows APIs. The audio bridge provides a host-to-guest
transport that can carry camera data independently of guest networking.

**Decision.** FFmpeg captures the selected Mac webcam and sends fixed-size BGR frames over
virtio-vsock to a Linux receiver. The receiver uses v4l2loopback and its capture-usage
event to open and close the stream on demand. The launcher exposes the guest webcam at boot
and asks macOS for camera permission when the VMM receives the first capture request.
The launcher publishes one guest webcam per camera in its startup inventory. VRChat selects the
device and the launcher selects the transport quality live. Framed camera streams let the
VMM switch resolution and frame rate while the guest preserves the format of the open webcam.

**Consequences.** The guest kernel supports modules, and enabling forwarding requires the
matching v4l2loopback module and FFmpeg on the Mac. The default 320×240, 15 fps mode keeps the
uncompressed stream at about 3.5 MB/s. See [camera forwarding](camera.md) for setup and
compatibility checks.

## ADR-0021: Use Desktop Steam for managed startup and sign-in

**Context.** The ARM64 Steam client in the guest owns authentication, app licenses, downloads,
and the saved session. The launcher needs to check those prerequisites before starting VRChat.

**Decision.** The launcher boots the guest with Steam autostart deferred. It uses Valve's ARM64
client manifest for guest HTTPS preflight and client version checks, then waits for a sign-in
record from the running Steam process. When the English sign-in dialog stays visible, the
launcher opens a native Mac window with Steam's QR code and a password form. A guest helper talks
to the Steam sign-in page over the guest-local Chromium debugger during sign-in. The Mac exchanges
fixed sign-in operations with the helper over guest SSH. The helper sends credentials and the
**Remember me** choice to Valve's form. Steam handles Steam Guard and any session storage.
A rejected password or Steam Guard code keeps the window available for another attempt.

The launch script waits for Steam's metadata refresh and reads the selected branch build ID from
Steam's console output. It compares that ID with the local app state, which must include Windows
depot 438101 and a Windows x86-64 executable. Desktop Steam queues installs and updates. The
launcher maps VRChat to `proton-dxmt` before Steam starts and fills the tool from Proton
Experimental in the same session (ADR-0025).

**2026-12-15 [V].** Steam's guest-local browser API reports outstanding agreements for the
signed-in account. The launcher checks app 438100 before installation or launch. When Steam
requests a document, the Mac window loads its Steam Store page and lets the user agree or
disagree. The guest helper sends only the explicitly accepted document ID and version to Steam
and checks whether Steam recorded the decision. The tool mapping is set before Steam starts, so
a fresh installation no longer restarts Steam to select it (ADR-0025).
Declining, closing the agreement or sign-in window, or failing to load or confirm an agreement
stops startup and shuts down the VM before the app quits.

**2026-12-19 (requested by the project owner).** Steam always runs with its guest-local
debugger (`-cef-enable-debugging`), and the launcher no longer restarts Steam before requesting
the game. Earlier, it restarted Steam with the debugger off unless the session was a one-time
sign-in. A QR sign-in without **Remember me** was not recognized as one, so the restart
discarded it and Steam asked to sign in a second time in the same launch **[V]**
([measurements](measurements/2026-12-19-startup-window-placement.md#real-app-on-a-fresh-disk)).
Keeping the debugger removes that restart and its sign-in round trip from every launch, and the
launcher no longer tracks whether a session is one-time. A restart remains only as a fallback
when VRChat's tool mapping is missing, and when a running Steam lacks the debugger.

**Consequences.** Steam can change its sign-in markup, log format or console commands. The
development desktop remains available via the VMM's loopback VNC forward. Steam's debugger
listens on guest loopback during play, so any process in the guest, including the game under
Wine, could drive the signed-in Steam client. It is not forwarded to the Mac or the network,
and the guest runs only Steam and VRChat. The launcher uses the
regular macOS activation policy for Dock and app-switcher access until the game window appears,
including while the sign-in and agreement windows are open. See the
[launcher measurements](measurements/2026-12-13-m11-m18.md) for verified behavior.

## ADR-0022: Bundle the macOS VM runtime with the launcher

**Context.** The launcher and the terminal VM runner both use the host runtime built by
`scripts/build-vmm.sh`. The launcher also uses the development workspace for the guest disk
and SSH helpers.

**Decision.** `scripts/build-app.sh` builds the host runtime and embeds its executables in
`Contents/MacOS` and its shared libraries in `Contents/Frameworks`. It relocates library load
paths and signs the nested code before signing the app. The launcher starts the bundled VMM
with the bundled GPU provider. The provider finds the executor beside the VMM, and the VMM
finds the host DXMT library beside the provider.

**Dock registration.** The VMM embeds `LSBackgroundOnly` and the executor embeds `LSUIElement`.
Display queries can register either helper with Launch Services before it opens a window **[V]**.
The launcher owns the Dock entry during startup. It switches to accessory policy and allows
600 ms for its tile to clear before acknowledging the game window. The executor then switches
to regular policy as it shows that window.
[Dock handoff measurement](measurements/2026-12-19-startup-window-placement.md#helper-registration-and-dock-handoff)

**Consequences.** A launcher build carries its own host runtime. The development checkout supplies
the guest kernel and scripts. The terminal runner can continue to use the separate runtime
in `build/bin`. See ADR-0024 for the current disk location.

## ADR-0023: Store the live guest disk in Application Support (location superseded by ADR-0024)

**Decision.** The launcher, rootfs builder and CLI use
`~/Library/Application Support/VRChat for Mac/system.img`. Creation publishes the finished
sparse image only when the destination is free. Migration takes the same exclusive disk
lock as the VMM and moves an existing checkout image on the same volume without replacing
another disk.

**Consequences.** The disk survives app replacement and changes to build outputs. A development
checkout still needs the SSH key the guest authorizes.

## ADR-0024: Group each guest disk and key pair under Instances

**Decision.** Store the disk and its SSH key pair under
`~/Library/Application Support/VRChat for Mac/Instances/default/`. Launcher and development
scripts select `default`. Keep the game window preferences in the shared `Window State/` folder.
Migration supports both earlier disk locations and preserves the existing keys.

**Consequences.** A guest can keep its matching identity across checkout and app updates.
The current launcher and loopback endpoints serve one running instance.

**Amendment (2026-12-19).** **Disk to use** in Settings (at first **Guest disk**) chooses which
instance the launcher boots, from the next launch. The launcher passes the name to its helper scripts
in `VFM_INSTANCE`. One instance still runs at a time.

**Amendment (2026-12-29).** The migration is gone. Every release since v0.1.0 uses this layout.

## ADR-0025: Register proton-dxmt before Steam starts (requested by the project owner, 2026-12-15)

**Context.** `proton-dxmt` is derived from Steam's Proton Experimental by hard links, with DXMT and
the locally built Wine modules swapped into the copy. Steam reads `compatibilitytools.d` only
when it starts. On a fresh guest, Steam downloads Proton Experimental during its first session.
The launcher then restarted Steam to register the derived tool and write the VRChat mapping,
because `config.vdf` is edited only while Steam is stopped. The restart discarded a sign-in made
with **Remember me** off. Building Proton from source instead was tried and rejected: under x86-64
emulation the build takes several hours and about 20 GB.

**Decision.** Before Steam's first process, `install-proton-dxmt` registers `proton-dxmt` as a
placeholder holding only its Steam manifests (`compatibilitytool.vdf` and Proton 11's x86-64
`toolmanifest.vdf`). The launch script maps app 438100 to it. After sign-in and the agreement
check, and before it requests the game, it has Steam install Proton Experimental and FEX. It then
fills the same directory from Proton Experimental, requests the Steam Linux Runtime named by the
tool's manifest and applies the Linux-fidelity FEX (ADR-0013). All of this happens in the same
Steam session. Requesting the game first crashed Steam while it resolved the tool's missing
requirements.

**Consequences.** Steam must accept a registered tool whose files arrive after startup. The
placeholder manifest names Proton 11's runtime app until the real copy replaces it. Steam's own
Proton Experimental remains the source, so the tool follows Valve's updates as before. See
[the first-run measurement](measurements/2026-12-15-first-run-tool.md).

## ADR-0026: Share clipboard text over the game input connection

**Decision.** macOS editing shortcuts share clipboard text by default in the focused native
game window. The existing loopback input connection advertises clipboard support alongside
display capabilities. The guest owns the X11 clipboard before injecting Paste. For Copy and Cut,
the guest watches for a fresh X11 selection update and replies asynchronously. If the window
loses focus during a copy, the guest releases held input while the copy finishes. The host honors
the reply for up to one second and writes to the Mac clipboard only if its ownership has stayed
the same since the shortcut. Clipboard transfers start only when the user requests Copy, Cut or
Paste in the focused game window.

**Consequences.** Transfers carry up to 64 KiB of plain UTF-8 text. Command+A, Command+Z and
Command+Shift+Z send the corresponding Control shortcuts in the guest. The launcher and game
window expose the same VRChat, Edit and Help menus. The game routes Edit commands through the
same input path as their shortcuts. Launcher text fields use native editing, including the
Settings window when the launcher is an accessory app. Older agents still handle the previous
input protocol. Other Command shortcuts in the game window are dropped silently, without the
alert sound, and never reach the guest. A game key released while Command is held still
releases in the guest: an app-level monitor catches the key-up that AppKit would otherwise
withhold. See
[clipboard verification](measurements/2026-12-16-clipboard.md).

## ADR-0027: Publish a static project website from site/ with GitHub Actions (accepted)

**Context.** The README is the only introduction to the project. A website gives non-developers an
overview of what the runtime does, its integrity rules, current status and how to install it.
The repository uses SHA-256 object IDs (ADR-0001), and `actions/checkout` runs `git init` with
the default SHA-1 format before fetching.

**Decision.** Keep the site as hand-written HTML, CSS and JavaScript in `site/`, with no build step,
web fonts, analytics or external requests. `.github/workflows/pages.yml` clones the repository
with `git clone`, which detects the remote's object format, checks that every local file the page
references exists, and deploys `site/` with `actions/upload-pages-artifact` and
`actions/deploy-pages`. It runs on pushes to `main` that change `site/` or the workflow, and on
demand. The site uses only original illustrations: no VRChat Press Kit artwork, Steam logo or
other third-party marks (`docs/licensing.md` §5–6), and it states that the project is unofficial.

**Consequences.** Repository Settings → Pages → Source must be set to **GitHub Actions** once.
Figures quoted on the site come from `docs/measurements/` and must be updated with them. ADR-0035 adds
players' photos embedded from Flickr. ADR-0040 adds the licensed Open Graph image.

## ADR-0028: Resolve Docker release tags once per installation (accepted)

**Context.** **[V]** Both `scripts/build-rootfs.sh` and `scripts/build-fex-rootfs.sh` target
Fedora 45 with `--releasever=45`. The Wine audio build targets the glibc generation of Steam
Linux Runtime 4 (`scripts/build-wine-audio.sh`). **[I]** A builder that advances to a new
distribution release could link against glibc symbols missing from those runtimes.

**Decision.** Follow rebuilds of `fedora:45` and `debian:trixie`. Keep distribution upgrades
explicit. On each install or update, resolve each tag once through Docker Buildx, record the
image index digest in the install log and use that digest for both architectures throughout
the build. Accept explicit digest overrides. Stop if a tag cannot be resolved, and say so when
Docker Hub's download limit caused it. **[V]** The lookup reads only the image index
(`imagetools inspect --raw`) and hashes its bytes: one Docker Hub download per tag. A formatted
inspect also read each platform's manifest and cost 5 downloads for `fedora:45` and 9 for
`debian:trixie` (measured 2026-12-16 with the registry's `ratelimit-remaining` header, against an
anonymous limit of 100 per hour).

**Consequences.** Installations depend on the registry and can pick up different base images
on different days. Pulling by digest preserves local release tags. Temporary Docker tags
record the parent digest so cleanup can find an interrupted build's images after a release
tag moves. Direct builds use Docker's local cache until developers refresh the tags.

## ADR-0029: Add the VRChat and Steam artwork on each Mac at install time (requested by the project owner, 2026-12-17)

**Context.** Installs are moving to prebuilt apps built by GitHub Actions. The splash images,
the wordmark for the icon and the Steam logo have no documented redistribution permission
(`docs/licensing.md` §5–6), so a published app cannot contain them. A Mac without developer tools
has no working `python3` or `actool`.

**Decision.** Build and publish the app without artwork. `scripts/install-artwork.sh`, shipped in
the app, downloads the files on each Mac, checks their SHA-256 hashes (SVG files with Unix line
endings), adds them to the installed app and signs the app again ad hoc. The app's `vfm-icon`
tool (`app/IconTool.swift`, replacing `prepare-app-icon.py`) prepares the Icon Composer package.
With Xcode, `actool` compiles the Liquid Glass icon. The script tries any installed Xcode in the
order `scripts/find-xcode.sh` gives: the one `DEVELOPER_DIR` or `xcode-select` names, then
`/Applications/Xcode*.app` and those Spotlight finds, so an Xcode under another name or with
`xcode-select` on the Command Line Tools still counts. The source build finds Xcode the same way. Without a working Xcode, `vfm-icon` draws a plain `.icns` as the fallback, with the same
shape and layout (**[V]** bounds within 1 px of actool's fallback at 256 px). A failed
download leaves that piece out with a warning. The app does not download artwork itself.

**Consequences.** The app reads the artwork from its bundle as before, so the first launch shows
it. Changing the bundle after the build requires ad hoc re-signing, which works for apps
downloaded with `curl` (no quarantine). A future notarized release would need the artwork outside
the bundle. `build-app.sh` adds the artwork by default; `--no-artwork` builds the published form.

## ADR-0030: Compile no LLVM; build DXMT's Windows side on Linux (requested by the project owner, 2026-12-17)

**Context.** Builds compiled LLVM 15.0.7 twice: for macOS (`build-llvm15.sh`, 1.1 GB) and for
the guest helper in a Fedora container. DXMT's Windows DLLs were cross-built on the Mac with
Homebrew mingw-w64, because DXMT's meson build compiles one Metal shader with `xcrun`. CI and
installs should keep the Mac's share small. **[V]** The executor's `winemetal_noairconv.dylib`
does not link LLVM, the Windows DLLs only use airconv's headers, and the only macOS-only inputs
are four Metal shaders (`dxmt_command.metal` and airconv's three helper shaders).

**Decision.**
- `scripts/build-metal-shaders.sh` compiles the four shaders on a Mac into headers, with the
  commands of DXMT's meson generators, from copies in a neutral folder (**[V]** AIR records the
  source's absolute path, which revealed the home folder).
- `patches/dxmt/0009` adds `-Dnative_airconv=false` (no airconv, no LLVM) and
  `-Dmetal_shader_headers=DIR` (no `xcrun`). `build-dxmt-host.sh` builds only
  `winemetal_noairconv.dylib` by default; `--full` builds the reference libraries with the
  official LLVM 15.0.7 macOS release binaries (pinned in `deps/sources.lock`).
- `build-dxmt-pe.sh` cross-builds the DLLs in the `fedora:45` arm64 image of
  `build-wine-pieces.sh` with Fedora's UCRT mingw-w64 (`scripts/dxmt-cross-win64-ucrt.txt`).
  **[V]** Fedora's default `mingw64` toolchain links `msvcrt.dll`; DXMT's DLLs import the UCRT
  (`api-ms-win-crt-*`) as Homebrew's toolchain did.
- `guest/airconv-helper/build.sh` builds `vfm-airconv` in `ubuntu:24.04` against Ubuntu's
  `llvm-15-dev` `1:15.0.7-14build3` (pinned), with zlib, zstd and terminfo linked statically.
- `scripts/apply-dxmt-patches.sh` applies the DXMT patches for all of these.

**Consequences.** **[V]** Measured on the M1 Max (`docs/measurements/2026-12-17-no-llvm-build.md`):
the default host build takes 5 s and produces a `winemetal_noairconv.dylib` with the same
exports and dependencies; the DLLs have the same exports and imports (`winemetal.dll` imports one
UCRT module fewer); `vfm-airconv` produces byte-identical AIR for the five sample shaders. The
DLLs and `vfm-airconv` come from different compilers than before and still need a run in VRChat
(**[U]**). Ubuntu's LLVM carries Debian's packaging patches. Installs from source no longer need
Homebrew `cmake` or `mingw-w64`, or the `vfm-llvm15-aarch64` volume. Supersedes the build
environment of ADR-0014.

## ADR-0031: Install from prebuilt releases built by GitHub Actions (requested by the project owner, 2026-12-17)

**Context.** Installing built everything on the user's Mac: Xcode, Homebrew, Docker Desktop, 60 GB
and a long build. The project owner asked for installs with as little work on the Mac as
possible, with the builds done by GitHub Actions and a prebuilt `system.img`.

**Decision.**
- `.github/workflows/release.yml` builds the release on GitHub-hosted runners: the Metal shaders
  and the app on macOS, the guest pieces on Linux arm64 and x86-64, then the system image
  (`build-rootfs.sh --image`, 4 GB sparse, xz-compressed to about 260 MB **[V]** locally). A tag
  `v*` publishes the release; other runs keep artifacts.
- `install.sh` downloads `VRChat.app.zip` and `system.img.tar.xz`, checks `SHA256SUMS`, adds the
  artwork on the Mac (ADR-0029) and installs the app. It needs no developer tools.
- The image carries no SSH key, machine ID, host keys or random seed. `vfm-vmm
  --ssh-authorized-key` passes the instance's public key on the kernel command line, and
  `vfm-ssh-key.service` installs it. A preset file keeps our services enabled through systemd's
  first-boot presets. The root file system grows to the sparse disk (`x-systemd.growfs`).
- Updates keep the user's disk. The installer boots it with the new image attached read-only
  (`--update-image`, `/dev/vdb`), and the new image's `update-system` copies the files listed in
  `usr/share/vfm/system-files`, removes files a newer list drops, installs packages the new image
  adds and enables its services. Fedora packages already on the disk are not upgraded.
- The release page starts with `docs/release-notes/TAG.md`, written by hand before the tag, if there is one.
- Each release includes the license notices and corresponding sources: the project, the pinned
  upstreams, the Fedora and Ubuntu source packages, the bundled Homebrew libraries and the
  relinkable objects of `vfm-airconv`, plus package and crate manifests.
- `install.sh --from-source` keeps the full local build (`scripts/install-from-source.sh`).
  `uninstall.sh` removes the app, its data after asking, and source-install Docker leftovers.

**Consequences.** **[V]** Measured on the M1 Max with a locally built image
(`docs/measurements/2026-12-17-no-llvm-build.md`): first boot with the key from the command line
answers SSH in about 4 s, `/` grows to 63 GB on a 64 GB disk, and `update-system` runs from a
read-only `/dev/vdb`. The project now distributes binaries; `docs/licensing.md` §4 records how
each obligation is met. Releases depend on GitHub Actions and on the distribution mirrors at
build time. The Fedora packages on an existing disk age until a new install.

## ADR-0032: Install with a Homebrew cask in our own tap (requested by the project owner, 2026-12-19)

**Context.** The project owner asked for installs with Homebrew. Homebrew's official cask
repository does not accept apps that fail Gatekeeper (Homebrew 7's `fails_gatekeeper_check`), and
`VRChat.app` is signed ad hoc, not notarized. The install also needs more than the app: the
artwork is added on each Mac (ADR-0029), and the virtual disk is created or updated from the
release's system image (ADR-0031). Homebrew 7 deprecates `postflight` blocks for
`postflight_steps`, which run in Homebrew's sandbox with a temporary `HOME`, no access to the
home folder except listed writable paths, and no network unless allowed.

**Decision.**
- The cask lives in the tap `yuitof/homebrew-tap` (`Casks/vrchat-for-mac.rb`), so users run
  `brew install --cask yuitof/tap/vrchat-for-mac`; naming the cask trusts it for Homebrew's tap
  trust. `scripts/release-cask.sh` writes the cask. The release job writes it to the tap after
  publishing, with the secret `HOMEBREW_TAP_TOKEN` (a fine-grained token that can write only the
  tap's contents); without the secret it skips this with a warning. `vars.HOMEBREW_TAP` names
  another tap.
- The cask installs the release's `VRChat.app.zip`, which carries `install.sh`
  (`Contents/Resources/Runtime/install.sh`). Its `postflight_steps` remove the quarantine
  attribute and run `install.sh --in-place --app {{appdir}}/VRChat.app` with network access and
  the writable paths `~/Library/Application Support/VRChat for Mac` and
  `~/Library/Logs/VRChat for Mac`. `--in-place` keeps the app where Homebrew put it, installs the
  system of the app's own release (`v` + `CFBundleShortVersionString`), and finds the real home
  folder with `id -P`, because the sandbox sets `HOME` to a temporary folder and denies `dscl`.
- Removing the quarantine attribute keeps the trust model of the `curl` installer, which never
  sets it: the user trusts this project's releases, verified by checksum. Without it Gatekeeper
  blocks `vfm-vmm` and the app.
- `uninstall` quits the launcher (`org.vfm.launcher`), which shuts Steam and the VM down, and
  waits up to 3 minutes for `VRChatForMac` and `vfm-vmm` to exit. `zap` moves the instances,
  logs, shader cache and settings to the Trash. A plain uninstall keeps the disk.

**Consequences.** **[V]** Homebrew 7.0.21 on the M1 Max, with a local tap, the v0.1.0 app
carrying the new `install.sh` and a separate instance: `brew install` removed the quarantine,
added the artwork, downloaded and checked v0.1.0's system image and created the disk and SSH key
in the real Application Support folder from inside the sandbox; `brew style` reports no
offenses. **[V]** v0.1.1 (2026-12-19), the first release the cask can install: the release job
wrote the cask to the tap; `brew upgrade` from a v0.1.0 test install to the published v0.1.1
app, with a separate instance holding a v0.1.0 disk, booted that disk inside Homebrew's sandbox
and `update-system` copied 1749 files; `brew uninstall` ran the wait script. Homebrew can
tighten its sandbox again; the steps then fail with the installer's log in
`~/Library/Logs/VRChat for Mac/`, and `install.sh` still works directly.

## ADR-0033: Update the app from its release at each launch (requested by the project owner, 2026-12-19)

**Context.** The project owner asked the app to check for updates at each launch and install
them. An update is more than a new bundle: the artwork is added on the Mac (ADR-0029), and the
virtual disk gets the new release's system files by booting it with the new image attached
(ADR-0031). `install.sh` already does all of this, and must not run while VRChat runs.

**Decision.**
- Release builds carry `VFMUpdateRepository` (owner/name) in `Info.plist`; the release workflow
  sets it with `VFM_UPDATE_REPOSITORY` for tags. Builds without it, such as builds from source,
  never update themselves. `defaults write org.vfm.launcher checkForUpdatesAtLaunch -bool false`
  turns the check off.
- Before the VM starts, the launcher reads where `github.com/OWNER/NAME/releases/latest`
  redirects (a HEAD request that stops at the redirect, 8 s timeout, no API rate limit), takes
  the tag `vX.Y.Z` and compares it numerically with `CFBundleShortVersionString`. Offline or
  unexpected answers start VRChat as usual (`app/Updater.swift`).
- For a newer release it runs its bundled `install.sh --version vX.Y.Z --app <its bundle>
  --launcher-pid <its PID>` for the selected instance. `--launcher-pid` keeps the waiting
  launcher from counting as a running VRChat. The splash shows the installer's steps and the
  output goes to `app-update.log`. On success a helper reopens the bundle path, now the new
  version, with the same arguments, and the old launcher quits. On failure an alert offers to
  start the current version (the installer replaces the app only after the disk update
  succeeded), show the log or quit; the next launch tries again.
- An app whose folder is not writable, or that runs translocated, keeps its version.
- The Homebrew cask is marked `auto_updates true`, so `brew upgrade` leaves the app to update
  itself (ADR-0032).

**Consequences.** **[V]** On the M1 Max (2026-12-19): an app built from this code and labelled
0.1.0, launched with a separate instance holding a v0.1.0 disk, found v0.1.1 in under 3 s,
ran the installer (download, artwork, `update-system` copied 1749 files, app replaced) and
reopened as v0.1.1 with the same arguments in about 100 s; that version then booted the updated
disk. `app/Updater.swift` passed tests for tag parsing, other hosts and repositories, a
repository without releases and version ordering. The first release that updates itself is
0.1.2; earlier apps update by hand or with Homebrew. Only the selected instance's disk gets the new system; another instance chosen
later in Settings gets it when the app first starts that disk (ADR-0049). Updates replace
the app in place, so Homebrew's recorded version can lag behind the installed one.

## ADR-0034: Relay the game's own Discord Rich Presence to Discord on the Mac (requested by the project owner, 2026-12-19)

**Context.** The project owner asked for VRChat for Mac sessions to show as a status on
Discord. VRChat ships the Discord Social SDK and sets its own Rich Presence through Discord's
local IPC (`\\?\pipe\discord-ipc-N` on Windows) **[V]**. Here Discord runs on the Mac, outside
the VM and outside Wine. A status set by the launcher would need an application of our own and
would lack the game's details, so the owner chose to relay the game's own status instead.

**Decision.**
- A Windows pipe bridge (`vfm-discord-bridge.exe`, ours, C, MIT) serves `discord-ipc-0` in the
  game's Wine session. It connects to a guest relay (`vfm-discord`) over loopback TCP, because
  Wine's Winsock at the pin has no `AF_UNIX`. The relay forwards over vsock to `vfm-vmm`, which
  connects to `$TMPDIR/discord-ipc-N` on the Mac.
- The bridge is a Wine system process, as Proton's `steam.exe` is, so it never keeps the game
  "running" in Steam. The derived `proton-dxmt` tool's manifest runs `vfm-proton`, which starts
  the bridge with `proton runinprefix` once Proton's `steam.exe` runs, then runs Proton
  unchanged. Steam's own Proton files, VRChat and EAC are not modified, and nothing is injected
  into the game process.
- `vfm-vmm` treats every guest frame as untrusted. It forwards only the handshake and the
  Rich Presence commands, each rebuilt from validated fields. It replaces the guest's `pid`
  with its own and refuses everything else, including the OAuth commands `AUTHORIZE` and
  `AUTHENTICATE` (`docs/discord.md`).
- On by default. `vfm-vmm --no-discord` turns it off.

**Consequences.** Three small components (bridge, relay, host proxy) and a wrapper in the
compatibility tool. Discord features beyond Rich Presence that the SDK may use through the
client, such as account linking, lobbies and invites sent from the game, are refused until a
reviewed decision adds them. The refusals are logged by command name. If Proton changes its
manifest's command, `install-proton-dxmt` keeps Proton's own command and Rich Presence is off.
**[V]** 2026-12-19: with the VRChat account linked to Discord, Discord on the Mac shows
VRChat's status with details. Without the link, VRChat sends no `SET_ACTIVITY`. The owner
chose to allow VRChat's undocumented `SET_SUPPRESS_NOTIFICATIONS` too, limited to its two fields
(`docs/discord.md`).

## ADR-0035: Show players' VRChat photos from Flickr on the website (requested by the project owner, 2026-12-19)

**Context.** The project owner asked for a landing page led by VRChat photography: a gallery of
photos by VRChat players on Flickr, chosen by the owner, in a macOS-style window above the install
options. ADR-0027 allowed no external requests and only original illustrations on the site.

**Decision.**
- Embed the photos with the markup from Flickr's oEmbed endpoint: a `data-flickr-embed` link to the
  photo page around an image served by `live.staticflickr.com`, at the largest size Flickr serves
  for them (1024 px). Each photo carries a visible credit with the photographer's name and links to
  its Flickr page. No image file is in the repository or the Pages artifact.
- Leave out Flickr's `client-code.js`: it replaces each image with an iframe sized to the photo,
  which cannot be cropped to the gallery's 16:9 frame, and it would run third-party script on the
  page.
- Before adding a photo, check that its page allows sharing and that it has no border, watermark or
  game UI (`docs/licensing.md` §7). The site still uses no VRChat Press Kit artwork, no Steam logo,
  no web fonts and no analytics.
- This amends ADR-0027: visitors' browsers now request these images from Flickr.

**Consequences.** The photos stay their photographers' property under Flickr's terms. If a
photographer deletes a photo or turns off sharing, its slide breaks and the photo must be removed
from `site/index.html`. Photos are hand-picked, so changing the gallery means editing the HTML and
§7.

## ADR-0036: Show the game as playing when it sets no Discord status (requested by the project owner, 2026-12-19)

**Context.** VRChat sets its Rich Presence only when the VRChat account is linked to a Discord
account **[I]** (ADR-0034). Without the link it connects to Discord, receives READY and
subscribes to activity events, but sets no status, so Discord on the Mac shows nothing. On
Windows, Discord's own game detection would still show "Playing VRChat". It cannot here, because
the game's process runs in the VM. The owner asked for the status to be set in VRChat's place
when the account is not linked.

**Decision.**
- When READY arrives on a game connection, `vfm-vmm` sets a status of its own on it before the
  game sees READY. The status has the game's application ID (from the validated handshake),
  `vfm-vmm`'s pid and a start time only. Discord supplies the name and icon.
- The game's own `SET_ACTIVITY` always wins. It comes later on the same connection. On another
  connection the proxy first clears its own status. An application has at most one proxy status,
  and none while the game's own is set.
- Discord's replies to the proxy's requests are kept from the game. No guest data beyond the
  application ID goes into the status. No setting of its own; `--no-discord` turns it off with
  the relay.

**Consequences.** A game that connects to Discord's IPC but deliberately sets no status is
still shown as playing. Discord's activity privacy setting still applies. **[V]** 2026-12-19:
Discord accepted the status for VRChat's application and reported it as "VRChat", type
Playing. **[V]** 2026-12-20: with the VRChat account unlinked, the owner saw VRChat as their
Discord status while it ran in the VM. Fake-Discord tests in `vmm/src/discord.rs` cover the
ordering, the hidden replies and the clearing on another connection.

## ADR-0037: Show the launcher's own windows in an install guide on the website (requested by the project owner, 2026-12-19)

The single page became a guide of several pages in ADR-0065.

**Context.** The owner asked for a detailed guide on the website, from installing the app to
starting the game, with screenshots and a sample QR code on the Steam sign-in window, laid out
like Apple's own support articles. ADR-0027 allows only original images on the site, without
VRChat Press Kit artwork or the Steam logo. A real sign-in window shows a live QR code that signs
in whoever scans it.

**Decision.**
- `site/guide.html` follows the layout of Apple Support how-to articles (support.apple.com, studied
  2026-12-19): one text column, plain numbered steps, screenshots left-aligned at the window's size
  inside the steps, notes in small grey type, commands in bordered code boxes, a "Learn more" list
  and a published date. The sizes and spacing follow that site's stylesheet and its measured layout.
  The statement that the project is unofficial sits in the small print at the end of the article,
  where Apple Support places its notice about products it does not make. It uses no Apple code,
  fonts or images.
- It has two screenshots (`site/guide/*.webp`), of the launcher's own windows as the app looks
  without the artwork: first-run Settings and Steam sign-in. The owner chose to leave out the
  splash, the Terminal output and the game window. Text describes those steps.
- Two more pictures show macOS windows: the Accessibility prompt and Privacy & Security in
  System Settings (requested by the project owner, 2026-12-23). They are made by hand and not
  edited. A sample app named VRChat with its own bundle identifier triggers the prompt. The
  Privacy & Security page is used rather than the list of apps, because it shows no app names or
  icons. As in Apple Support's articles, the picture shows the whole window in light mode with
  nothing behind it. A white backdrop keeps the wallpaper from tinting the sidebar, which is
  scrolled past the account name.
- Four pictures show installing with the package (ADR-0047, requested by the project owner,
  2026-12-23): macOS's alert that blocks it, Open Anyway in Privacy & Security, and the
  Installer's first and last pages. They are made by hand in the same way. The alert is captured
  over white, because on its own its translucent background turns grey. The pages name no version.
- `tools/guide-screenshots/capture.sh` makes the launcher's screenshots. It compiles copies of the launcher's
  sources with a driver that opens each window with sample data and captures it with
  `screencapture`. The harness has its own bundle identifier, starts no VM, does not contact
  Steam and does not write the launcher's preferences. A shell loop answers the sign-in window in
  place of the guest, with a QR code that encodes a sentence saying it is a sample, not a Steam
  sign-in.

**Consequences.** The screenshots go stale when the windows change: run `capture.sh` after
changing what first-run Settings or the sign-in window show. It needs Screen Recording permission
for the terminal. Its windows stay behind the others (since 2026-12-29). Settings shows the capturing Mac's
chip, core count and memory. Update the guide's published date when its content changes. The Pages
workflow checks local references in every HTML page.

## ADR-0038: Size the VM from this Mac's cores and memory, as measured with VRChat (requested by the project owner, 2026-12-19)

**Context.** The defaults lived in three places and disagreed: the app gave `min(6, all cores)`
vCPUs and half the memory (2–24 GiB), `vfm-vmm` gave the performance cores (2–16) and half the
memory (4–24 GiB), and `apple-silicon-compatibility.md` described a third rule. Settings allowed
1 vCPU and 2 GiB, and guest memory up to the Mac's memory minus 2 GiB. A value saved on a larger Mac stopped the launch with an error. The project owner asked for
defaults chosen by measurement and for limits that follow the Mac, so that no setting asks for more
than the Mac has.

**Decision.**
- `app/HostResources.swift` holds the rules; `vfm-vmm` applies the same ones (`Host` in
  `vmm/src/main.rs`).
- vCPUs: default = performance cores − 2, between 6 and 8; Settings allows 6 up to all cores
  (fewer only on a Mac with fewer). VRChat never reached a world with 4 vCPUs (0 of 3); it is
  limited by its main thread, so more than 6 did not raise the frame rate while the VMM used more of
  the Mac's CPU.
- Guest memory: any whole number of GiB from 8 to all of the Mac's memory. It is a limit, not what the
  guest takes: an idle guest of 64 GiB took 1.4 GB of the Mac and one of 24 GiB 0.6 GB, and what a guest
  frees goes back to macOS ([measurements](measurements/2026-12-25-guest-memory-limit.md)). Until 2026-12-25
  the most was physical − 4 GiB, kept for macOS, the GPU executor and Metal resources; the project owner
  asked for the whole. The slider in Settings stops only at sizes that memory usually comes in, and other
  sizes are typed (both requested by the project owner). Its marks are 8 GiB, those of 12, 16, 24, 32, 48, 64,
  96, 128, 256, 512 and 1024 GiB that are below the Mac's memory and a multiple of the Mac's step, and the
  Mac's memory. The step is 4 GiB on a Mac with up to 24 GB, 8 up to 64 GB, 16 up to 128 GB and 32 above that.

  | Mac | Marks in GiB | Default |
  |---|---|---|
  | 8 GB | 8 | 8 |
  | 16 GB | 8, 12, 16 | 8 |
  | 18 GB | 8, 12, 16, 18 | 8 |
  | 24 GB | 8, 12, 16, 24 | 16 |
  | 32 GB | 8, 16, 24, 32 | 24 |
  | 36 GB | 8, 16, 24, 32, 36 | 24 |
  | 48 GB | 8, 16, 24, 32, 48 | 24 |
  | 64 GB | 8, 16, 24, 32, 48, 64 | 24 |
  | 96 GB | 8, 16, 32, 48, 64, 96 | 32 |
  | 128 GB | 8, 16, 32, 48, 64, 96, 128 | 32 |
  | 192 GB | 8, 32, 64, 96, 128, 192 | 32 |
  | 256 GB | 8, 32, 64, 96, 128, 256 | 32 |
  | 512 GB | 8, 32, 64, 96, 128, 256, 512 | 32 |

  The default is the first mark from 24 GiB on, or on a smaller Mac the largest one that leaves 8 GiB. In a
  world that needs more than the Mac can spare, a guest at the default runs out by itself, and a guest with
  all of the memory makes macOS swap **[I]**. The least is 8 GiB instead of 4: with 4, Linux ran out of
  memory and ended VRChat before it reached a world
  ([measurements](measurements/2026-12-24-guest-memory.md)). A Mac with 8 GB has no choice and also gets
  8 GiB, which is untested **[I]**.
- Disk: from 16 GB, or what its files need, to what fits on the Mac (ADR-0051, in GB since ADR-0079). At first the only upper
  limit was the size of the volume. New disks have 64 GB (`install.sh`). The disk is sparse and other
  files can fill the Mac later under any limit, so the launcher warns before booting when the volume's
  free space is below both what the disk can still grow and 20 GB (Continue or Quit; once per launcher
  session).
- Saved values outside this Mac's limits load as the nearest allowed value. The label for the CPU cores
  shows the Mac's total ("CPU cores: 6 of 10"). The one for memory did too, until the project owner asked
  for the number alone (2026-12-25); the title of Settings has the Mac's memory. The recommended values are
  in the help.
- **Reset** in Settings (first named Restore Defaults) fills the form with this Mac's defaults:
  vCPUs, vCPU QoS on, guest memory, the standard screenshots folder, the chosen guest disk's default
  capacity (ADR-0051) and Balanced camera quality. Apply saves them and Cancel discards them. It chose
  the `default` disk too until each disk had its own capacity (2026-12-25). Then it would have changed
  a disk that Settings did not show, and another disk has another Steam sign-in.
  A setting equal to its default is stored as no value, so a later default (another Mac, a new
  release) applies to it.
- `vfm-vmm` refuses `--cpus` above the Mac's processors and `--ram-mib` above its memory (or 8 GiB, if
  that is more); development guests may still be smaller than the app allows.
- **vCPU QoS** in Settings defaults to on and applies at the next launch. When on, libkrun
  requests user-interactive QoS for vCPU threads so macOS prefers performance cores.
  When off, vCPU threads inherit their QoS (`patches/libkrun/0004` and `0005`). The project owner
  chose this after one run with it gave the lowest 99th-percentile frame interval (16.2 ms).
  Three app launches with and three without it, at the defaults and VRChat's 60 fps limit, gave
  a small, consistent gain: the 95th-percentile interval 17.6–17.8 ms instead of 18.5 ms, the
  guest's CPU wait 3.4–3.9% instead of 4.1–4.5%, at the same Mac CPU **[V]**. It does not pin
  threads: under load macOS still uses efficiency cores. It takes effect only when the app is
  opened through Launch Services: a `vfm-vmm` started from a shell (`scripts/vm-restart.sh` from
  a Claude Code session) kept its vCPU threads at priority 31 **[V]**.

**Consequences.** **[V]** On the M1 Max (8P + 2E, 64 GB) the defaults are 6 vCPUs and 24 GiB
([measurements](measurements/2026-12-19-vm-resources.md)). Values already saved in Settings are
kept, so existing users see a change only when theirs exceed the new limits. On an 8 GB Mac the
guest got 4 GiB at first and gets 8 GiB since 2026-12-24; those Macs remain unsupported in practice
(R-ENV-8).
Base chips with 4 performance cores get 6 vCPUs, so two run on efficiency cores. Not measured:
busy instances, other Mac models and why 4 vCPUs fails.

## ADR-0039: Let the Mac pace the guest's audio graph and adapt the playback buffer (requested by the project owner, 2026-12-20)

**Context.** The guest's audio graph ran on PipeWire's timer driver at the guest clock. After the
VM was held up on a busy Mac, that driver ran the missed cycles back to back and PipeWire abandoned
those still running, losing audio. A fixed 1024-frame quantum and larger fixed rings (c6027ac)
made this rare at about 35 ms more latency, in every condition. The owner asked for the Mac to
set the pace, for a buffer that is small when there is little work and grows under load, and, if
possible, for VRChat's 256-frame quantum again.

**Decision.**
- Each Mac output's PipeWire sink is a driver with its own timer, one cycle per quantum. While
  connected, the timer runs up to 5 % slower or faster to keep about one period queued for the
  Mac. Missed cycles are skipped. The wire protocol is unchanged: the Mac's acknowledgment is the
  pace signal.
- Host playback keeps an adaptive target (10–100 ms, starting at 40 ms): it grows by a period on
  each underrun and shrinks by one after a window in which one period less would not have run dry.
- The quantum stays at 1024 frames. Starting a cycle per acknowledgment, one at a time, broke
  asynchronous followers and fell behind. At 256 frames the clocked driver still lost cycles every
  few seconds on an idle Mac
  ([measurements](measurements/2026-12-20-mac-paced-audio.md)).

**Consequences.** Latency at rest falls to about 100 ms and grows only while the Mac is busy.
Outputs with their own clocks (USB, Bluetooth, displays) should no longer slowly over- or
underflow; this is not yet measured. A smaller quantum needs the guest's audio processes to wake
reliably within a few milliseconds. The microphone still follows whichever driver its graph has.

## ADR-0040: Use Twilight as the website's Open Graph image (accepted, 2026-12-20)

**Context.** The project owner selected the Twilight composition for shared website links. It
uses photographs by Solo and HeliusRift from Knowbody Online.

**Decision.** Serve the approved 1200 × 630 PNG from GitHub Pages. The landing page and install
guide each use their own Open Graph URL and image. Both images share the Twilight composition;
the landing page's says "Your world. Your Mac." and the guide's says "Setup guide"
(changed 2026-12-23; they shared one image before, which said "From your Mac to anywhere."
and had a rule above the subtitle). The previews and their source photographs are licensed
CC BY-SA 4.0. See [photo credits and modifications](licensing.md#social-preview).

**Consequences.** The PNGs ship with the Pages artifact. The landing page credits the
photographers and links to the originals. The install guide links to those credits.

## ADR-0041: Queue a reopen during VM shutdown

**Context.** Opening VRChat as the previous session was shutting down could bring up the splash
with a shutdown message. The launcher then quit, leaving the user to open it again.

**Decision.** The launcher uses the macOS reopen event to queue one launch during shutdown.
The splash shows that VRChat will open automatically. Closing the splash or quitting clears the
request, and another reopen during shutdown can queue it again. While the game is running,
reopening still focuses the game window.

**Consequences.** After the VM exits successfully, the same launcher runs normal startup from the
visible splash. Startup reads the current settings and checks that the guest disk is available.
If shutdown fails, the launcher shows the shutdown error.

**Verification. [V]** On macOS 26.6, a separate launcher bundle used a simulated VM with an
exclusive lock on a disposable guest disk. Actual macOS reopen events sent the game-window
activation notification while the session was running, queued one launch across repeated opens
during shutdown, and replaced a pending native quit. The splash kept its window through the next
startup. The Quit menu, native quit, and splash close each cancelled the request. Another reopen
restored it, and a nonzero VM exit showed the shutdown error.

## ADR-0042 — Try a virtio-input device for relative mouse motion

Superseded on the experimental branch by ADR-0043.

**[V]** The `experiment/virtio-input` branch can attach a relative-motion
device when the VMM starts with `VFM_EXPERIMENT_VIRTIO_INPUT=1`. The
executor sends each relative delta as a four-byte Unix datagram to the
VMM. The VMM publishes Linux relative-axis events followed by
`SYN_REPORT` through libkrun's input backend. The guest input agent
reads the matching evdev device and injects one XTest motion per report
while the guest pointer is confined and the host has a cursor subscription.
[Pinned libkrun input ABI](../external/libkrun/include/libkrun_input.h#L25)
[Guest relay](../guest/input-agent/vfm-input-agent.c)

**[V]** TCP carries the existing control connection, including cursor
state, keys, clicks, menu positions, layout, and clipboard. A guest
without the device continues receiving relative motion over TCP. The
device and the control connection both run without a playback buffer.

**[I]** The experiment is opt-in because it introduces a second input
route with independent scheduling. The same route's latency varied
between passes even when the order and values of all measured events
matched. [Measurements](measurements/2026-12-22-virtio-input.md)

## ADR-0043 — Move desktop input off the TCP forward

**[V]** On `experiment/virtio-input`, the desktop VMM sends every keyboard
and pointer event through one virtio-input device. The private host Unix
datagram carries a session and sequence with each event. The guest agent
consumes the evdev reports and preserves the existing XTest and X pointer
warp behavior. The session prevents queued events from a closed window
session reaching the next one. The sequence allows the guest to apply a
clipboard edit after earlier evdev reports. [Pinned libkrun input
ABI](../external/libkrun/src/input/libkrun_input.h#L56)

**[V]** Clipboard text and editing requests, cursor updates, and display
layout use virtio-vsock. The VMM's host Unix stream listener forwards to
the guest agent's vsock listener. This boot config creates no TCP input
forward and the guest opens no TCP input listener. The guest agent
retains the legacy TCP listener when booted by an older VMM without the
virtio-input kernel flag. [Pinned libkrun vsock listener setup, f6f5811a](../external/libkrun/src/devices/src/virtio/vsock/muxer_thread.rs#L229)
[Measurements](measurements/2026-12-22-virtio-window-input.md)

**2026-12-29:** the TCP listener is gone, with the single-display request and the cursor query that
only VMMs before v0.1.3 used. The app updates a disk that has another version's system before it
starts it, so an agent never meets such a VMM.

## ADR-0044 — Release game input when system UI takes it

**Event-driven, no polling.** The macOS launcher uses its Accessibility
access to watch the system UI that takes the keyboard and pointer from a
focused game. It shares one open/closed state with its game executor over
a per-session host notification, plus a one-off release signal. While the
state is open, the executor blocks gameplay input and uses the normal
input-session cleanup to release held keys, held buttons and pointer capture.

- **Mission Control and App Exposé:** the Dock's `AXExposeShowAllWindows`
  and `AXExposeShowFrontWindows` open the state, and `AXExposeExit` closes
  it. Input is not released when a swipe begins, only when the gesture
  resolves. A completed swipe opens the overview at finger lift. A
  cancelled swipe never opens it, but the Dock still sends
  `AXExposeExit`. The launcher then sends the release signal, because keys
  lifted during the gesture can have lost their key-up to the Dock.
- **Notification Center, Control Center and Spotlight (including Apps):**
  a focused-window change in the panel's process means it took the
  keyboard and opens the state. The destruction of that window, or
  Spotlight hiding, closes it. A notification banner creates a window
  without taking focus, so it does not count.
- **Cmd-Tab app switcher:** the Dock focuses its `AXProcessSwitcherList`
  when the switcher appears, which opens the state. The list's destruction,
  when the user switches or dismisses it, closes it. A key lifted while the
  switcher was up can no longer stay held in the game.
- On app switches, Space changes and clicks addressed to the game, the
  launcher rechecks the Dock and the panels, so a missed callback cannot
  leave input blocked.

**[V]** for the launcher's events (see the measurements). Without
Accessibility there is no detection. Focus loss, a hidden window and
Cmd-Shift-Esc still release input, but a cancelled swipe can leave a key
held until it is pressed again. Earlier revisions polled the window list
every 30 ms for the Dock's level-18 window, checked forwarded keys every
50 ms, released input when a swipe began (an event tap on WindowServer's
Dock swipe event) and, before that, released the pointer after 300 ms
without motion (ADR-0017). All of these were removed in favor of this
design. Horizontal swipes and pinches are not watched. Their effects reach
the game as focus loss, a hidden window or a Spotlight panel.

**Mouse-look follows focus.** A gameplay click starts mouse-look, and the
executor remembers it. Losing focus, hiding the window, switching Spaces
or opening the overview releases the pointer but keeps that intent.
Whenever the game window is key in the active app and visible again, and
the guest still reports a confined cursor, the executor hides and locks the
pointer without a click. The same applies when the game's menu closes.
A drag or resize that is still holding a mouse button finishes first.
Only Cmd-Shift-Esc clears the intent, so a click is needed again. ADR-0017
had made a menu visit clear it too (2026-12-21); that is reverted. **[V]** for
returning from Mission Control (see the measurements). **[I]** for other
focus returns until measured. Neither
the launcher nor the executor takes focus back. With Stage Manager on, a
cancelled swipe over a windowed game leaves WindowManager frontmost. The
game then stays unfocused with a visible, free pointer until the user
returns to it. An earlier revision took focus back, through Accessibility
or the deprecated `activateIgnoringOtherApps:`. It was removed by choice:
the pointer is hidden and locked only while the window is focused.

**[V]** The launcher shows the system Accessibility prompt itself, once per
installed build, when access is missing. Within a build, a user who
declines or revokes access turns it on in System Settings. An update has
to ask again: macOS ties the entry of an ad-hoc signed app to one code
directory hash. After an update, System Settings can show the switch on
while macOS refuses access to the new build, and toggling it changes only
the old entry. Before prompting, the launcher resets its own entry. An
earlier revision asked only once ever, except to restore a grant that an
update voided. It stayed silent when the user had turned access off
before updating, and then no switch in System Settings worked. A stable
signing identity would remove the need to ask after updates.

The launcher checks access once at launch, while the splash is up. After
that it relies on the `com.apple.accessibility.api` distributed
notification that System Settings posts, and does not poll. It observes it
with immediate delivery, because the launcher runs as an inactive
background app during play. It rechecks 0.5 s and 3 s after the
notification, because the trust state can lag. App switches and Space
changes also refresh the observer. **[V]** on macOS 26.6: a grant given
during startup brought the observer up without a restart.
[Live measurements](measurements/2026-12-22-mission-control-input.md)

## ADR-0046 — Cancel the game's echo from the microphone with WebRTC's AEC3 (requested by the project owner, 2026-12-23)

**[I]** The microphone picks up the game's sound from the Mac's speakers and sends it back
to other players. Echo cancellation needs the signal sent to the speaker as a reference.
Taking it on the host avoids the guest's late wake-ups and the varying 10–100 ms host
playback buffer (ADR-0039) that a guest-side canceller would have to follow. Apple's voice
processing was tried on `experiment/vpio`: at its minimum level it still made other apps
16 dB quieter on its output device, and the project owner wants other apps left alone. A
software canceller works with any device pair and changes nothing outside the microphone
stream.

**[V]** `vfm-audio` links the freedesktop.org fork of WebRTC audio processing, v2.1, pinned
in `deps/sources.lock` and built statically for macOS 15.0 with Meson by
`scripts/build-webrtc-apm.sh`, which `audio/build.rs` runs. Abseil comes from the
upstream's Meson wrap, which pins its archive by SHA-256. The library's API is C++, so a
small C++ shim (`audio/src/aec3.cc`) gives Rust a C ABI; this is glue in the sense of
ADR-0008. The first output queue's played periods are the reference and the first input
queue's captured periods are cancelled, on Core Audio's queue threads. Only AEC3 and its
high-pass filter are enabled. `VFM_ECHO_CANCELLATION=0` disables it. The source and
release builds already install Meson and Ninja.

**[V]** Through the VM, the cancelled microphone was 21.3 dB quieter than the raw one while
the speaker played, at its room-noise floor. A near-end sound passed with 1.1 dB loss
alone and 8.5 dB while the game played, and VRChat ran without underruns
([measurement](measurements/2026-12-23-aec3.md)).

## ADR-0047 — Publish an installer package and link to it from the website (requested by the project owner, 2026-12-23)

**Context.** Installing needed Terminal, with `curl` or Homebrew. The project owner asked for a
package that every release builds and the website links to. An install is more than copying the
app: the artwork is added on the Mac (ADR-0029), and the virtual disk is created, or updated by
booting it (ADR-0031). `install.sh` does all of this as the user, who must own the app, the disk
and the SSH key.

**Decision.**
- `scripts/build-pkg.sh` builds `VRChat-for-Mac.pkg` with `pkgbuild` and `productbuild` from the
  release's `VRChat.app.zip` and `system.img.tar.xz`. The release workflow's `pkg` job runs it,
  installs the result on its runner as a test, and the release publishes it. The name has no
  version, so `releases/latest/download/VRChat-for-Mac.pkg` always leads to the newest one.
- The package has no payload. Its scripts folder carries both files, their checksums and
  `install.sh`, and `installer/postinstall` runs `install.sh --release-files` on that folder. The
  checks, artwork, disk and app are handled as from Terminal, and the app is replaced only after
  the disk update succeeded.
- It allows only installs for the current user, with `auth="none"`. **[V]** Installer then runs
  the script as that user in their session, asks for no administrator password and leaves no
  receipt. The app still goes to `/Applications`, which administrators can write to. A standard
  user gets `install.sh`'s message that it cannot.
- The system image is in the package because **[V]** `pkgbuild` gives scripts 600 s, which a
  260 MB download can exceed, and Installer shows no progress while a script runs.
- Installer does not show why a script failed, so the script shows an alert with `install.sh`'s
  message. The output goes to `~/Library/Logs/VRChat for Mac/pkg-install.log`.
- The package is not signed. Like the app it has no Developer ID, so Gatekeeper blocks it until
  the user clicks Open Anyway in System Settings. The website says so next to the download, and
  the guide shows the steps. Homebrew and Terminal installs do not meet Gatekeeper and stay.
- The Pages workflow fails when a page links to a release file that the latest release does not
  have, so the site cannot publish the link before the first release with the package.

**Alternatives.** A package that installs the app as its payload, as root: files owned by root
would stop the app from updating itself (ADR-0033), Installer could move the install to another
copy of the app that it finds, and the disk would still have to be made as the user.

**Consequences.** **[V]** On the M1 Max with macOS 26.6 (2026-12-23), with v0.1.2's files, a
separate instance and another app name: the package is 284 MB and builds in 8 s. A new install took
27 s, and an update, which booted the existing disk and copied 1755 files, took 40 s and kept the
disk and key. Both ran with the `installer` command, and the update also in the Installer app. With
port 2222 in use the install failed, the alert named the port and the app and disk stayed as they
were. A copy marked as downloaded was blocked with the alert and the Open Anyway button that the
guide shows. **[U]** The confirmation after Open Anyway, a standard user and the `pkg` job on GitHub's
runners are untested. Since ADR-0059 the package needs macOS 26, and the `pkg` job runs on it. Every release grows by the package's size.

## ADR-0048 — Show Settings as Liquid Glass inside the game window (requested by the project owner, 2026-12-23)

On macOS 26 and later, Settings no longer opens a window in front of the game. A glass button in the
top right corner of the game window grows into a panel over the right side of the game, laid out
like a Liquid Glass sheet in iOS, and shrinks back into the button. The Settings window stays for
the first launch, for startup errors, for macOS 15 and for builds with an SDK older than macOS 26.
Both show the build version and the Mac at the top.

**The executor draws the panel, and the launcher decides.** The game window belongs to the
sandboxed executor. Glass has to be in that window to blur the game, and a window of the launcher
over it would have to follow it through moves, Spaces and fullscreen. `app/GameSidebar.swift` is
therefore a library, `libvfm_sidebar.dylib`, that the executor loads from the app's `Frameworks`
folder. The panel only edits a draft. It sends the draft to the launcher over a Unix socket in a
new private folder (`VFM_SETTINGS_SOCKET`), one JSON request of at most 8 KiB per connection. The
launcher validates and saves as it does for its own window. The executor processes guest data, so
the launcher does not trust its requests: a screenshots folder counts only if it is the default or
one that the user chose in the launcher's own panel. The launcher remembers up to eight of them
(`screenshotsFolders`) and names them to the panel, which offers them again. **[V]** The socket
rejected unknown disks, paths as disk names, out-of-range resources, unknown camera qualities,
unknown folders, malformed JSON and oversized requests.

**Input.** The game gets no keyboard or mouse input while the panel is open. The click or the
Escape key that closes it does not reach the game either, and mouse-look then resumes as in
ADR-0044. **[V]**

**Changes save themselves** (requested by the project owner). There is no Apply button and no
confirmation: the panel sends the draft 0.3 seconds after the last change, and when it closes.
"Applies next launch" marks what the running session does not use yet. It is in the line of the
section's title, so that nothing moves when it comes. The guest's memory (ADR-0038) is a slider that
stops only at its marks. The last one is all of the Mac's memory. The disk's capacity (ADR-0051)
is a slider with its marks at equal distances (requested by the project owner; at first each doubling
took the same length), between which it changes evenly, and a number that a click turns into a text
field. At its last mark the number is **Max**. It is saved when the slider is let go or the field is left.
A dragged choice is saved in the same way, not for each choice it passes. The memory's number can be typed
in the same way (requested by the project owner). The Settings window keeps Apply, with fields for both
numbers. **[V]**

**No Close button** (requested by the project owner, who chose it from three headers). A click beside the
panel or the Escape key closes it, as does an accessibility client's cancel action. The panel stays open
after a click beside it that changed a typed number, to say why. The website button is where the button
was that opened the panel, so for the Mac's double-click time after that it ignores a press. AppKit sends
the second click of a double-click to the view of the first one without a hit test, and SwiftUI's buttons
get it before the view does, so the button's action looks at when the press began. **[V]** Second clicks
0.18 to 0.56 seconds after the first did nothing, and those after 0.59 seconds or more opened the website.

**Two fingers that swipe to the right on the trackpad close it too** (requested by the project owner). The
panel goes with the fingers. When they lift, it shrinks into its button if it would have come 40% of the
way out, and springs back otherwise. This is the same close as with a click beside it. The swipe works
anywhere in the window, and the way the fingers go counts, with natural scrolling or without. The
settings' scroll view would get these events first, so a monitor in the app looks at them before it. It
holds back a gesture's events until the fingers have gone 4 points. After that, a gesture that goes more
up or down than sideways scrolls the settings and gets the held events, and the game gets nothing of a
swipe, nor of the scrolling that it leaves behind. A mouse wheel has no gesture and is left alone.
**[V]** With synthesized trackpad events over a stand-in game. **[I]** The 4 points and the 40% are
estimates, not tuned on a real trackpad.

**One center for each corner.** The window's corner, the panel's corner and the round button in it
are circles around the same point (radius 26, 23 and 16). The website button takes the button's place,
and Reset is in the same way in the panel's other upper corner. A window has the 26 pt corner of macOS 26
only with a toolbar, so the panel's library gives the game window an empty one. The red close button
is then at that point of its own corner. **[V]** The cost is a title bar of 52 pt instead of 32 pt.
The game's picture still fills the window, but a click in that strip belongs to the window. The
title bar passes clicks on the glass to the panel.

**One system glass.** Only the button and the panel that it becomes are the system's glass. Glass
cannot show what is under other glass. **[R]** (Apple, WWDC25 session 323: “glass can not sample
other glass”.) On the panel, clear and regular glass were both almost black, also joined with
`glassEffectUnion`. **[V]** The panel's lists therefore have the same look from a system material, an edge
light and a shadow. The panel's glass is regular glass
with 12% white, without which it is almost black over a dark game, and the game around it is not
shaded (both requested by the project owner). On it is 35% of a color that follows the average of the
game behind the panel between a darkest and a lightest one, so that the panel suits the game and its text
stays white (requested by the project owner). Over black, gray and white the panel is 36, 82 and 122 of
255 and a card on it 57, 99 and 135, on which white text has a contrast of at least 3.5 to 1. **[V]**
Its lists are one step lighter than the panel in its own color, at most 140 of 255 over a white game. Its
round buttons are plain, with the same 10% white as the cards and the fields in them (requested by the
project owner, after they had looked like glass, lighter than the panel over a bright game). Their icons
are always white. The panel's glass is AppKit's `NSGlassEffectView`, always dark:
SwiftUI's regular glass kept a displaced copy of the game in it after it grew quickly, and turned
light over a white game, under white text. AppKit's also stayed light, about every second time, when
the button over a bright game changed its appearance to dark and grew: the panel was then 213 instead
of 132 of 255 in sRGB, 147 even over black, and the lists on it looked like dark slabs. **[V]** The
glass of ADR-0053 is dark from the start, so nothing changes its appearance any more. The panel does not fade in or out: the button grows
into it, and it uncovers the settings. It is as high as its settings, and they scroll in a lower
window. The title, the version and the buttons then stay in place. The panel's view has no safe area: with the
title bar as one, the settings got an inset that changed while the panel grew, which left them scrolled by
up to 3 pt and sometimes drew a held slider 18 pt too low. **[V]** The system's scroll edge effect did
not blur rows inside clear glass, so each row blurs and fades by how far the header covers its text. The
cards and the lines between rows are clear behind the header, or their edges cut through the version. **[V]**

**Controls that turn into a lens** (requested by the project owner). In iOS 26 a control's thumb
becomes clear glass while it is used. **[R]** (Apple, WWDC25 sessions 284 and 323.) SwiftUI's
interactive glass works only on iOS **[R]**, and glass on the panel is almost black, so the app
draws its own. The choices of camera quality other than the current one are dim, and nothing else marks
it. A press lifts a lens from it, which is larger than the track and bends, magnifies and tints the
names under it in the Mac's accent color, and is gone once it has arrived. Less and more grow the lens
under a press, which repeats faster the longer it lasts. A slider at rest is only its bar and its marks.
Under the pointer a white capsule grows out of the end of the bar, and it shrinks back into it when the
pointer leaves. It is 20 × 16 pt, like the thumb of a slider in macOS 26 (requested by the project owner with a picture; it was an ellipse
of 30 × 18 pt before). Held, the capsule is a larger lens of the same shape, and the bar stays white (all requested by the project owner;
at first the thumb was a capsule that always showed, and a held slider's bar took the accent color).
Without a thumb the bar fills the track at the last mark.
`app/GlassLens.metal` draws
the lens over the control's own picture. A build without Metal's compiler has no
`GlassLens.metallib`, and its lens bends nothing. The disk to use and the screenshots location are fields
that grow into a list of the field's width around the current choice, for a click or a drag. The list
shrinks into the field at the width of the new name, and its glass thins out only at the end. With
Reduce Motion nothing lifts, stretches, ripples or counts.

**The disk to use turns into the new disk's name as if something touched water** (requested by the
project owner). The list closes first. Then rings run from the middle of the title and of the field to
their ends, for 0.35 seconds. They bend the old ones, which blur at once, while the new ones come out of
the blur, so there is always something in the row. They add no color. Escape does the same the other way
round. The rings are a third shader in `app/GlassLens.metal`. A shader cannot draw AppKit's text field, so it draws a picture
of the field, and the text field shows its text there once the water is still. It takes what is typed
before that too. Without Metal's compiler the texts only blur. SwiftUI animated the shader's values a
second time, so the rings lagged behind the blur and were never seen; the modifier turns that off.
The title of a slider turns into a warning, and back, in the same way (requested by the project owner). The
new disk's field is called **New disk name**, not **Disk name**: next to **Disk to use**, which begins with the
same word, the change was hard to notice.

**The fields for numbers take only digits.** Other keys do not reach them, and what else is pasted goes at once. The
letters used to stay in the field while the app left them out. An empty field also showed its title as a prompt, which ran
through the row as the field went; it has no prompt now.

**The numbers of the sliders are counters** (requested by the project owner). A number passes all
numbers on its way to the new one, on wheels like those of a mechanical counter: tens turn while the
ones go from 9 to 0. The digits flow down while the number increases and up while it decreases, also
below 0 dB, where they get smaller as the level increases. The Settings window has neither effect.

**Website.** The panel's website button sends a request without an address. The launcher opens the
one page it knows, so the sandboxed process cannot open others.

**The button comes and goes like the camera under iPhone Duo's inner display** (requested by the
project owner). There a solid dot grows from a point in 0.3 seconds, a ripple runs from it through the
picture, and its light comes on last. It goes in 0.4 seconds to a point, without a ripple. **[R]**
(Measured from the frames of two hands-on videos, youtube.com/shorts/6jRGRLQ1Z6Y and
youtube.com/shorts/XcKF-p6i0Dk. Apple does not describe it.) The button does the same, with its icon as
the light. No system effect bends the game in a wave, so while the button appears, for about 0.6
seconds, the executor copies the picture around it from each frame that is on the display, at most 512
by 512 pixels, and a second shader in `app/GlassLens.metal` runs the wave through the copy. Without
Metal's compiler there is no wave. **[V]** Its colors were within 8 of 255 of the game's.

**The button and the panel suit the game behind them.** The executor reads the
color. Four times a second, also while the button is hidden, it copies the pixels at the button's
place, or 64 small tiles from all over the open panel's place, from a frame that is on the display and
gives their average to the panel's library. The icon turned dark
and the button light above 60% brightness, and back below 50%, until ADR-0053: the icon is now always white.
The guest chooses the size and format
of its frames: the copy is clipped to the frame, at most 128 by 128 pixels, and other than 32-bit
formats are not read, which leaves the color as it was. No pixels leave the executor, and those of the
ripple go only back to the same window. **[V]** On a 120 Hz
display the stand-in picture kept 8.33 ms between frames at the 99th percentile. **[I]** The frame
pacing during the ripple is unmeasured.

**Light under the pointer** (requested by the project owner). The round buttons get a plain light that is
brightest under the pointer and moves with it. While Reset or the website button is pressed, it is a drop
of glass instead, drawn by the lens.

**A thumb must not size its track.** The slider's filled part was as wide as the thumb's place. A thumb
that sprang past the end made the track wider, which moved the end and the thumb again: the window froze.
The track is now an overlay on a view of fixed size. **[V]** A click near the right
end froze commit 4e866c6, also at the next start. Clicks at both ends, throws past them, 60 quick drags and
openings with the largest capacity saved do not freeze this version.

**The button stays out of the way of play.** It hides while the Mac's pointer is locked for
mouse-look. Otherwise it shows only while the pointer is within 80 points of it, also when VRChat draws the
pointer in its menus, and goes half a second after the pointer is 120 points away (requested by the project
owner on 2026-12-25; before, it showed wherever the pointer was). It is part of the game view, so it keeps its
place in fullscreen, which hides the title bar and the toolbar.

**[V]** marks checks with the real `window.m`, launcher and sandbox profile on macOS 26.6, with a
moving Metal picture and a scripted guest in place of VRChat. VRChat itself went to fullscreen and
back, and the window kept its size and corners. The first version of the panel also ran over VRChat
itself, where its glass blurred the live world. **[I]** The frame pacing over VRChat is unmeasured.
Until 2026-12-28 a build had to be outside the home folder, where the executor's sandbox could not read
the app (ADR-0015).

## ADR-0049 — Create guest disks from Settings (requested by the project owner, 2026-12-24)

**Context.** Settings switches between instances (ADR-0024), but creating one needed a terminal. The
app update also changes only the selected disk (ADR-0033), so with several disks, switching could
start an older system than the app expects.

**Decision.**
- **New Disk…** is in the **Disk to use** list of the game window's panel (ADR-0048), and **New…** beside
  the picker in the Settings window. The row **Disk to use** then becomes the field for the new disk's
  name, and the row below sets its capacity (ADR-0051). Return or the button at the end of the field
  creates the disk, Escape goes back, and a warning takes the place of a row's title, so the section keeps
  its size. The project owner asked for this in place of a separate dialog, without a row of buttons
  (2026-12-25). Capital letters, spaces and underscores
  become what folder names allow while the user types.
- Creating runs the app's `install.sh --disk-only --capacity GB` with that `VFM_INSTANCE`. The mode
  leaves the app alone. Creating a disk starts no VM, so it works while VRChat runs. The disk gets its
  own SSH key and appears in `Instances/` only when complete.
- Every disk starts empty, with the Linux system downloaded from the app's own release and checked
  against `SHA256SUMS`. A build from source uses the last release before its commit, which
  `scripts/build-app.sh` records as `VFMSystemRelease`, or the latest release if the build did not know
  it (a shallow clone). Such a system lacks changes to the guest made since. The first version could
  copy a `system.img` instead, and a build from source offered nothing else. The project owner
  rejected that (2026-12-25): users create new disks and need not have an image.
- **Guest disk** is a section of its own, apart from **Virtual machine** (requested by the project
  owner, 2026-12-25). **Disk to use** and the chosen disk's **Maximum data capacity** are rows in it. The
  list of disks shows each one's capacity.
- The new disk is the disk to use at once (requested by the project owner, 2026-12-25). A spinner takes
  the place of the disk's symbol until it is ready, and there is no row for the progress and no Cancel
  button. The title stays **Disk to use**: **Creating**, which never changed, looked stuck to the owner. The trash button in the list, or **Delete…** in the Settings window,
  stops it without a question. The saved disk stays the old one until the new one is ready. Then the
  launcher saves the new one, unless the user has chosen another one in the meantime. If the launcher quits
  before that, it does so at the next start (`comingDisk` in its preferences). The first launch waits for
  the disk. Only a failure adds a row, which says why and shows the log. macOS 15 has the same.
- The panel's process handles guest data and cannot open the user's files, so the launcher does the
  work and checks what the panel sends. `addGuestDisk` carries a name and a capacity. The name can only
  have the characters of `scripts/guest-disk.sh`, at most 32, and must be free, so it cannot lead out of
  `Instances/`. The capacity must fit on the Mac, and only one disk is created at a time. A panel under
  a guest's control could thus create empty disks, but not reach other files or disks. While a
  disk is being created, the open panel asks the launcher once a second whether it is ready.
- The installer writes to `app-add-disk.log`, and the launcher follows that file. Closing the game
  quits the launcher, and the installer then finishes the disk by itself.
- `install.sh` records the release of a disk's system in `Instances/NAME/system-version`, or
  `unknown` for the latest one. A release build compares it with its own version before it starts
  a disk and runs `install.sh --disk-only` when they differ, which updates the disk as an app
  update does. A disk without a record gets the app's version: until now, updates always went to
  the disk that the app starts.
- Settings deletes disks (requested by the project owner, 2026-12-25): with a trash button in the panel's
  list, which takes the place of the size on the row under the pointer, or **Delete…** beside the picker
  in the Settings window. The launcher asks first, in its own alert,
  so the panel's process cannot delete a disk by itself. The folder goes to the Trash, because
  a disk holds a Steam sign-in and a VRChat installation, and a mistake can be undone until the Trash
  is emptied. The disk of the running virtual machine, one that another program has open and the
  only disk cannot be deleted. When the chosen disk is deleted, the running or the first remaining
  one is chosen.
- The disk named `default` can be deleted too. `install.sh` without `VFM_INSTANCE`, as Homebrew and the
  install command run it, then updates the disk that Settings has saved and does not create
  `default` again.

**Consequences.** **[V]** On the M1 Max (2026-12-25, macOS 26), with a separate home folder and a
moving or plain picture in place of VRChat:

- **Panel**, in the real window code, sandbox and launcher: creating a disk by download, with the
  button and the Return key, Escape, and the refusal of a taken name and of a capacity that does not fit.
  The new disk became the disk to use, also with the panel closed and after quitting partway, but not after
  choosing another one meanwhile. Nothing was left of a disk that was stopped in the list. Deleting a disk, also the chosen one,
  cancelling that, the refusal of a disk that another program had open, and quitting while the alert was open.
- **Settings window**, which macOS 15 uses: creating a disk, stopping that, a failed download, and deleting the new
  disk and `default`. macOS 15 itself is untested.
- `install.sh` chose the saved disk only when `default` was missing and the saved one existed.
- **Installer** of a build from source: it created a 64 GiB disk with the system of v0.1.3 in 69 seconds.
  A build that did not know its release got the latest one, recorded as `unknown`. A release that does not
  exist and stopping partway left no disk. In a copy with the test's home folder and port, `--in-place`
  created a disk and updated it when it was recorded as 0.1.1, which starts the new disk once.

**[V]** With the first version (2026-12-24), whose dialog could also copy an image, and not repeated:
quitting while a disk was being added, a failure with its log, saving a new
disk in first-run Settings, the Settings window in place of a missing panel library, and the whole
app. There, a disk recorded as 0.1.1 was updated when it was chosen, then booted,
installed Steam and reached the Steam sign-in window.

Signing in to Steam and starting VRChat on an added disk were not tested.

## ADR-0050 — Isolate the voice, gate and amplify the microphone with Apple's audio units (requested by the project owner, 2026-12-24)

The project owner wants the microphone to carry only the player's voice, without background noise
or other people talking, and to set its gain. They asked for Apple's frameworks.

**[V]** Since 2026-12-29 there is no noise gate any more (ADR-0068). The rest of this record is as it was.

**[V]** Three effect units run on the host after the echo canceller: `AUSoundIsolation`,
`AUDynamicsProcessor` as a noise gate and `AUPeakLimiter` for the gain. They are plain effects
that own no audio device. Apple's voice-processing I/O unit, which made other apps 16 dB quieter
(ADR-0046), is not used. They need no new dependency.

- **Order.** Echo cancellation comes first, because its model of the speaker-to-microphone path
  needs an unprocessed microphone **[I]**. The gate follows isolation, so noise does not open it.
  The gain was last, so that it did not move the gate's level. Since 2026-12-27 it comes before the gate (requested by the
  owner), so that the gate's level, the target and the sound in the game window are on one scale (ADR-0054).
- **The gate's timing is ours.** Apple ships no gate. The expander does the opening and closing,
  but its detector has no hold and cut up to 20 % of speech frames. The service measures each
  period's level, holds the gate open for 200 ms and moves the expander's threshold.
- **The standard isolation model**, not the "high quality" one, which adds 36 ms and keeps more of
  a distant voice.
- **Limits.** The model keeps every voice, not one person's. The gate separates people by level
  only, so someone as loud as the player is still heard, and anyone may be heard faintly while
  the player talks. Recognising one voice would need another model.
- **Defaults.** Isolation is on. It delays the voice by 56 ms. The gate is on at −50 dBFS, which
  removes only what isolation leaves of noise. A level that silences other people depends on the
  microphone and could cut off a quiet player, so the player sets it.
- The gain is digital. The Mac's input volume would change other apps' recordings too.
- **The game's volume** (requested the same day, "just like the gain setting") is another
  `AUPeakLimiter`, in stereo, on the outputs. `AudioQueue` has a volume of its own, but it only
  lowers the level, and it acts after the canceller has taken its reference.

VRChat's own suppressor and activation threshold stay available. RNNoise, which VRChat uses
**[R]**, did not lower other voices in the same test.

**[V]** Measured on synthetic speech: in files, through a loopback device, through a room and the
built-in microphone, and in recordings made inside the VM
([measurement](measurements/2026-12-24-voice-isolation.md)). A person at the microphone and VRChat are
still to be tested.

**In Settings with and without Liquid Glass** (requested by the project owner; ADR-0053 later gave the
microphone a slider of its own). The rows are in the
form that the Settings window and the panel in the game window share (ADR-0048). The window, also on
macOS 15, draws the Mac's sliders, and Apply saves them. The panel draws its own slider with marks
10 dB apart and saves a level when the pointer rests, also while the slider is held, so that it can be set
by ear. The level of a gate that is off is dim and cannot be changed. The launcher checks the ranges
again, because the panel's process handles guest data. **[V]** In the real panel, launcher and sandbox with
a moving picture in place of VRChat, each control changed the file that the VMM reads, and the launcher
refused levels out of range, fractions, text and incomplete settings. Without the panel's library
the game window asked for the Settings window, whose Apply, Cancel and Reset did the same. macOS 15
itself is untested.

## ADR-0051 — Limit what the guest's files can take without shrinking the disk (requested by the project owner, 2026-12-24)

Sizes here are in GiB, as they were then. ADR-0079 made the limits, marks and warnings the same numbers of GB.

**Maximum data capacity** could only grow, because ext4 cannot shrink while it is mounted and the
launcher has no other system to shrink it from. A new disk has 64 GiB, so that was also the least.

**Decision.** The capacity is now a limit on the files in the guest, from 16 GiB to what fits on the
Mac. A larger one still extends the image and the file system. For a smaller one,
`scripts/guest-set-capacity.sh` gives the rest of the file system to one file,
`/var/lib/vfm/capacity-reserve`, with `fallocate`. Its blocks are reserved and never written, so they take
nothing in the sparse image. The launcher runs the script over SSH before Steam starts, at each
launch. It counts the 5% that ext4 keeps for root as reserved already, leaves at least
2 GiB free whatever the capacity is, and trims the file system before the file grows, so that the space
of deleted files goes back to the Mac.

- No data moves and nothing is truncated, unlike with `resize2fs` to a smaller size, which also needs
  the disk unmounted. Raising the limit removes the file or cuts it.
- Steam and VRChat see the free space that is left. `df` counts the reserve as used.
- The least is 16 GiB (requested by the project owner), or what the image takes on the Mac plus 4 GiB.
  Linux, Steam, Proton and VRChat take 10 GiB without VRChat's cache, and Steam's last updates of
  VRChat, Proton and its runtime needed 3.4 GiB together (`BytesToDownload` and `BytesToStage` in its
  app manifests). A saved limit stays when the files grow past that.
- The most is what fits on the Mac: its free space and what the image takes already. A larger choice
  shows a warning and becomes the largest mark that fits, of 16, 32, 48, 64, 128 and 256 GiB and the
  size of the volume. The launcher checks the limits again when it saves (`fitting` in
  `app/SettingsForm.swift`).
- The default, which **Reset** fills in, is 64 GiB, doubled until the files have 8 GiB to grow. It is
  lowered in steps of 16 GiB until it fits on the Mac, to 16 GiB. Without a saved limit, a launch uses the
  disk's size, or that default if the disk's size does not fit.
- `install.sh` refuses a new installation on a Mac with less than 16 GB free, before it downloads
  anything. The Homebrew cask runs the same script. An update needs 5 GB, for the download and the
  unpacked system, so a Mac that filled up later still gets updates.
- Each disk has its own limit (requested by the project owner, 2026-12-25), so that users can switch
  between disks of different sizes. It is the number in `Instances/NAME/capacity`, next to the disk, so
  it goes where the disk goes and is gone with it. Without that file the disk's own size counts. A new
  disk is created at the size that the user gives it and needs no file. At first `diskCapacityGiB` in the
  launcher's preferences was one limit for all disks, and a high one enlarged every disk that was
  started. The launcher moves a saved one to the chosen disk.
- A choice below what the files need shows a warning and becomes what they need, as a choice above
  what fits becomes what fits (requested by the project owner, 2026-12-25). The image's size does not
  count for that, because a limit below it is what this decision is for.
- **Clear Cache** lowers the least. It trims the file system at once, because the image on the Mac does
  not shrink before that and Linux trims it only once a week. Each launch trims it in the background too.
- VRChat limits its cache to 30 GB and accepts no lower limit **[R]**
  (https://docs.vrchat.com/docs/configuration-file), so with a limit below about 44 GiB the cache can
  fill the disk. When less than 3 GiB is free at launch, the launcher says so before Steam starts, and
  offers to clear the cache.
- The website and README recommend 60 GB free (2026-12-28; 64 GB before). The files take 10 GiB, a full
  cache 30 GiB and updates 4 GiB, so 44 GiB together. The default limit has steps of 16 GiB, so a Mac needs
  48 GiB (51.5 GB) free to get one that holds them; 60 GB is the next round number. With 40 GB free it is
  32 GiB, which the cache can fill.
- A version of the app without this script keeps the last limit, and can only raise the disk's size.

**[V]** (2026-12-25, a picture in place of VRChat) A saved shared limit of 128 GiB moved to the chosen disk.
Switching between disks of 128 and 32 GiB showed each one's limit. On a disk whose image took 20 GiB,
16 GiB became 25 GiB with "This disk’s files need 25 GiB", and 926 GiB became 128 GiB with "Only 153 GiB
fits on this Mac". A disk created with 32 GiB had an image of 32 GiB.

**[V]** In a VM on a copy of the prebuilt image (64 GiB, 1.1 GiB used), a limit of 20 GiB left 18.9 GiB
free in 82 ms, the image on the Mac stayed at 1.1 GiB after 3 GB were written and deleted, a limit below
the files' size left 2 GiB, 64 GiB gave everything back, and `e2fsck` found nothing.

**[V]** On a disk with VRChat (64 GiB), the files took 39.7 GiB and the image 45.1 GiB. A trim brought the
image to 40.2 GiB in 2 s. Clear Cache brought the files to 9.5 GiB and, after a trim, the image to
10.0 GiB. With a limit of 12 GiB the launcher warned about 2.4 GiB of free space, and VRChat started
after **Clear Cache** in the warning. **[I]** What VRChat does when its cache fills the disk during play is
not known.

## ADR-0053 — Sound controls in the game window that come out like water (requested by the project owner, 2026-12-25)

ADR-0054 replaces the buttons and sliders of this decision. The way of the levels, the switch for echo
suppression, the shaders and what was learned about the glass still apply.

The project owner wants to see and change the sound during play without opening Settings: two buttons and two
vertical sliders under them, in the style of Liquid Glass and without a second row of buttons. The sliders
first had no panel behind them. The owner then asked for a field of glass there, with no glass on that glass.

**Decision.** A sound button is left of the one for Settings, with the Mac's usual speaker icon.

- **It comes off the Settings button like a drop of water.** As with the camera of iPhone Duo, a
  dot becomes a capsule, which gets its height before its length. Then its middle gets thin and breaks. Both
  drops and both icons have the same size at every moment, and take the same time. Going, the same happens the
  other way round with a sharper start and end, until the size is zero: nothing fades. One ripple runs through the game around both drops, narrower in the middle than at its two ends.
  All of it takes 0.8 seconds.
- **A click** turns the two buttons into switches where they are, each over its slider: echo suppression over
  the game's volume, voice isolation over the gain. Nothing moves, also when they close: the icons change, and
  the sliders go from clear and blurred to sharp. On is white with a blue icon, and off is clear glass with a
  line through the icon. A click beside them or the Escape key closes them.
- **The Settings and sound icons are always white** on that glass, and do not turn dark over a bright game.
  The Settings menu command works meanwhile. The noise gate is off while its bar
  is at the bottom.
- **The game** is a little darker and softer around them, but can still be seen well. (Now only softer: ADR-0054.)
- **The sliders** are 4 points wide, as in the macOS display for volume and brightness, and can be taken from 12 points beside them. The bright fill is the setting,
  from −20 to +20 dB, with a mark beside it every 10 dB. The sound now is a dimmer fill over it, up to a sharp
  edge of its own. Across the microphone's
  is the noise gate's level, as a bar as wide as the slider and on the scale of the sound, −80 to 0 dBFS. While
  the gate holds the microphone back, its sound is fainter.
- **One field of clear glass** is behind both sliders, and the buttons are of clear glass too, as in Control
  Center. Clear glass makes the game lighter, so a shader puts a little black on it under white icons and
  sliders. The icons take about 40% of a button's width, as in macOS. Nothing on it is glass: the tracks are like those in the
  panel, and the thumb is a plain circle.
- **One round thumb** shows on what the pointer is close to, the setting or the bar. It is white, and can be
  seen through while it is held. It does not travel between the two: one fades out and the other one in.
- **Echo suppression has a switch**, because the button needs one. It was always on before, and
  is still on by default.
- **Settings** has the sound only in the ordinary window: the game's volume, and the same slider in the Mac's
  accent color beside three switches. The game window's panel no longer has it, because it is beside the
  panel's own button (requested by the project owner). Reset in the panel leaves the sound as it is.

**The glass** of all pieces is in one `NSGlassEffectContainerView`, which joins pieces that are close
(`app/GlassDrops.swift`). They join at half its `spacing`, as if their distances were blended over it **[V]**
(measured in captures with a spacing from 0 to 45 points). Our edge around the glass blends them the same way,
so that it also follows the necks. A small blur of the game by Core Image was tried first. It left black
specks on the screen where glass moved over it **[V]**, so the system's material is used, weakly.

**The ripple's model** is the camera under iPhone Duo's inner display, at the owner's request. **[R]** In the
frames of a hands-on video (youtube.com/shorts/6jRGRLQ1Z6Y) a dot grows for about 0.12 seconds, then stretches
to one side into a capsule in about 0.15 more. A single oval wave goes out around the whole shape, is
stronger on the side that it stretches to, and is gone about 0.4 seconds after the start of the stretch.
When the camera goes, its capsule gets shorter and lower at once: 40% of the extra length is left at 72% of
the height. From a circle it shrinks to nothing in about 0.25 seconds, without fading. Our drops have these
proportions until they part.
Our shader blends the distances to two circles, so that there is only one crest. The owner wants our wave
slower than the camera's, and with a waist.

**Clear glass has two tones. [V]** The system measures the brightness behind it and changes slowly between a
darker one, with more of the game's color, and a grayer one. Over a medium blue it took either. White icons can
be read on both, and there is no public way to choose.

**Tried before:** a drop that ran from the sound's button into the one for Settings on a click; a second drop
that came only after the first had its size; three waves, one from each drop and one from the breaking neck, which looked like two
ripples and came too late; the camera's own times and oval, which looked cheap; sliders that ran down from the buttons; the sound now brighter than the setting; one icon for all settings like the status icon of iPhone Duo, two more buttons between the
icons and the sliders, wide sliders as in Control Center, and the live levels as a soft green glow. The owner
found the dimming too strong and the glow bad.

**The levels' way.** The VMM writes them 100 times a second, and the socket to the launcher answers with all
settings each time, so they go through a small file that all map (`docs/audio.md`). Only the VMM writes it.
The executor's sandbox allows writes in the temporary folder, but not in this file's folder: truncating a
mapped file would crash the VMM and the launcher. Readers check the numbers.

**[V]** In the real sidebar and launcher and a similar sandbox, with a moving picture in place of VRChat, every
control changed the file that the VMM reads, and the launcher refused values out of range. Through a
loopback device, a gain of +6 dB put the outgoing level 5.9 dB over the incoming one, and a volume of
−12 dB put it 12.0 dB under. VRChat itself, a person at the microphone and macOS 15 are still to be tested.

## ADR-0054 — A bar beside the game window's fields (requested by the project owner, 2026-12-25)

The project owner wants the buttons in one vertical bar, without glass of their own, and the camera out of the
settings.

**Decision.** Three dots, side by side in a circle of clear glass, are in the top right corner while the
guest's pointer is free. They are gone during mouse-look.

- **The dots** come with one round ripple through the game. When the pointer is within 40 points of them they
  grow into a bar with a gear, a speaker and a camera, and a round button for the website comes off its lower
  end like a drop. That has no ripple. Nothing fades: what goes shrinks. Each icon grows out of its dot, and one of the
  two can always be seen.
- **The gear and the speaker** each open a field of glass. The icon of the open one
  is filled. So is the one under the pointer. All icons are white and none takes the accent color. There was a circle around
  the open one, which the project owner wanted only during a press.
- **Everything is on one grid.** Circles are 32 points wide and 7 from each other and from the ends of what they are
  in. Three of them make the bar 124 high, which is the height of the sound's field beside it and of the
  camera's qualities, each level with an icon. The bar is 40 wide, with less space beside its circles than at
  its ends. All glass is 10 points from the window and from other glass.
- **The settings' field goes to the window's edge, under the bar.** Its rows have the whole width, and the bar
  covers a little of their corner. Until the pointer is over it the bar is only the three dots, which look like Reset in the
  other corner: a plain circle without glass or an edge, around the center of the field's corner. That is 3 points left
  of the bar's middle. The circle takes the place of the glass while the field opens. As a bar it has the glass and
  the tone of the lists of guest disks and of folders (`PanelGlass`), because it is over the field and not in it. That fades to
  the clear glass when the sound's field takes the place of the settings. There is no button for the website there.
- **The bar and the sound's field are the same clear glass,** with the same black on it. The system makes narrow clear glass
  lighter, so the bar's container also has a piece as large as that field, outside the window.
- **A press opens a field at once,** not its release. While the button is held, a drop of clear
  glass is around it that bends the icons under it. It goes with the pointer up and down the bar, over all three icons, and what
  is beside the bar changes with it. A click on the open one closes it, on the release.
- **The camera** has no field. While the bar is held there, a second bar beside it has the qualities. Up and down left of
  the bar moves through them and leaves the icon. The one that the pointer is on is white in a pale capsule, the
  others are slightly dimmed, and letting go takes it. On the bar itself, letting go changes nothing. The quality that
  is set is beside the camera's icon when the bar opens, which is therefore up to two rows lower than the first bar. It stays
  there until it closes, also when another one is chosen, and has the new one beside the icon the next time.
  The choice that is set has a plain highlight, because a drop there looked like glass on glass (the project owner). It
  becomes a drop of clear glass only while the pointer, still held, is on the choices, and the one around the camera's icon is
  then a plain circle.
- **The game is blurred** behind the sound's field and the camera's choices, and as bright as before (the project owner
  asked for the same blur behind both, without the dimming there was). The blur follows the glass (requested by the project
  owner, 2026-12-27): it is 6 points, even behind the whole field or list, and gets weaker around its round outline until there
  is none 100 points away, so it has no edge. It grows, shrinks and moves with the glass, also when that is swiped, and
  both are there for a moment while one replaces the other. The bar and the settings' field have none of their own. The
  executor adds it to the game's frame just before it is presented (`corner-blur.m`), and only while one of the two is
  open. Before, it was strongest in the window's corner and always reached 512 × 270 points, so there was almost none at the
  sound field's left end, and it did not fit the camera's list, whose place changes; twice the strength over 760 × 520 was too
  much for the owner. **[V]** About 0.7 ms on the graphics chip of an M1 Max behind the sound's field, and 0.4 to 0.6 ms behind the
  camera's choices, in a test window of 1100 × 640 points with a still picture in place of the game.
  The system's materials add a gray of their own. A Core Animation filter has the same strength everywhere, which showed
  where it ended, took in light from beside the window, and left dark dashes at the glass while that moved.
- **The microphone's field** has three rows: echo suppression, voice isolation and the automatic gain, each with its icon and its name (requested by the owner, 2026-12-29,
  after the microphone's menu in Control Center). A click on a row turns it on or off. A row that is on is a white capsule with a blue icon. The blurred game shows a little
  through it, because a solid white was too plain for the owner. It is 86% white: 74% looked gray, and a gradient like an old glossy button. A row that is off is slightly dimmed and has nothing behind it, also under the pointer.
  A pale capsule like the one of the camera's choices was tried first. Each row is level with an icon of the bar. The field is 176 points wide. There is no picture of the
  sound (ADR-0056).
- **The game's volume and a fixed gain** are only in the Settings window, which does not open over a running game on
  macOS 26. The gain is automatic by default (ADR-0055). Without it, the gain is the one that was set there.

**Tried before:** three round switches without names over the microphone's sound, white with a blue icon while on, in a field 326 points wide (commit d13602c); a noise gate with a threshold in this field, until ADR-0068 removed it. On 2026-12-29 the threshold was a number at the top left that could be
dragged, typed after a click and swiped (commit 6ef32ad). Before that there was a slider at the left with a mark for each half dB, whose gray line went through the sound; then a slider of the system's glass that came out of the
number while that was held, with the thumb under the pointer and the level in a row over it, in the slider itself or in a drop of its own (commit f681ed6 has it without
the level). There are only 17 points over the number, and a number that is dragged needs none of it. Before those: a dial for the threshold, whose red line stayed in the middle while the marks turned under it, and before
that a white pin with the number in its head; a field of its own for the camera; dots one above the other; a threshold line that moved along a
fixed scale and through the bars of the sound; bars that grew from the bottom, and bars for the last seconds; a higher field; a ripple around the
whole bar; a bar that became the field; a drop in the accent color, and then icons in it.

**[V]** In the real sidebar with a moving picture in place of VRChat, 73 checks pass: opening, closing and changing
fields by clicks, drags, keys and swipes, the camera, the dial in both directions, and the settings.
VRChat itself, a person at the microphone and macOS 15 are still to be tested.

**[V]** Beside the sound's field, the bar's gray over a white picture is 96 of 255 and the field's 95. They were 115 and 95.

**[V]** A film of single frames showed the edge of the glass a frame behind it, up to 35 points. The window server keeps the
picture before while the GPU still draws the new one. That was so with a SwiftUI shader effect, with a synchronous canvas,
and with a Metal layer that presents with the transaction. So `DropRim` is a part of the glass's view, waits for the GPU and
then gives an ordinary layer the finished picture. Over an even gray, the edge was late in 5 to 11 of about 27 frames while
the settings opened, and in none or one after that, by 8 pixels.

**[V]** The main thread waits 0.5 ms for a picture (median; 2.5 ms at the 95th percentile). With another load that keeps the
GPU busy for 14 ms of each 16.7, it is 3.4 ms and 9.7 ms, and the edge still keeps up. Nothing is drawn while nothing moves.
With VRChat itself it is still to be measured.

**[V]** Without glass to draw, the layer has no picture. A cleared one is black by default, and covered the right half of the game
while no field was open.

**[V]** Over the settings, the bar's gray and that of the open list of disks are 89 and 90 of 255 over a mixed picture, 134 and 135
over a white one, and 64 and 67 over a black one.

**[V]** Fields and the bar keep one order: the field's glass, what is on it, the bar. When the order changed with the field, the
sound's controls were behind the glass from one frame to the next.

## ADR-0055 — Let the microphone's gain follow the voice (requested by the project owner, 2026-12-25)

The game window no longer has a gain, and the owner wants the app to set it.

**Decision.** Our own small rule sets the gain of Apple's limiter, which ADR-0050 already uses
(`audio/src/loudness.rs`, numbers in `docs/audio.md`). It is on by default, and has a switch in the game window (ADR-0054).

- Apple's automatic gain is a part of its voice-processing I/O unit, which was rejected because it makes other apps
  quieter (ADR-0050).
- **The target is fixed,** at −18 dBFS (chosen by the owner, 2026-12-27). A slider for it, from −88 to 0 dBFS, was tried in the game.
  The gain fell quickly to a low target and rose slowly from it, and only with what counted as a voice, so the player was
  quieter with the automatic gain than without it **[I]**. With at most 20 dB, high targets also made no difference to a quiet voice.
- Voice isolation decides what is a voice, so noise does not raise the gain. After it, all over −70 dBFS counts
  (requested by the owner, 2026-12-27). It was −50, and at the owner's MacBook Pro only 5% of the periods in 40 seconds
  were louder than that **[V]**; how much of that time was speech is not known. Without isolation it is still −50, and steady noise over that raises the gain **[I]**.
  The gate's level did too, until the gate came after the gain (2026-12-27). With it, a voice under that level could never come up.
- The microphone's own volume in macOS is not touched: other apps use it too.

**[V]** In unit tests, the same voice-like signal at two levels 12 dB apart came out equally loud, at −13.7 dBFS at
most, without clipping. In recordings of synthetic speech, a fan and a keyboard stayed silent, and people 15 dB
quieter than the player got the player's gain of 4 dB and no more. A real voice is still to be tested.

## ADR-0056 — Show the microphone as a spectrum (requested by the project owner, 2026-12-25)

**No longer shown** since 2026-12-29: the owner found that it did not fit Apple's design, and asked for named switches instead (ADR-0054). The VMM still writes the
spectrum and the levels, which nothing reads now. The rest of this record is about what there was (last in commit d13602c).

The microphone's field shows the pitches from low to high, and how loud each one is now. Since 2026-12-29 each is a thin bar that grows up and down from the
middle, after a picture from the owner (`SoundBars`).

- **60 bars**, 2 points wide (the owner wanted more than 40, and thinner ones). Silence is a row of gray dots.
- **All sound is white.** While there was a noise gate, pitches under its threshold were gray and those near it were split into white and gray (requested by the owner; commit 6ef32ad).
- Tried on 2026-12-29, after which the owner came back to plain white bars: a second transform over 171 ms, as green, gray or blue bars behind the white ones or inside them; 15 to
  113 bars, from 14 points to one pixel wide; and gray pills with lighter ones inside, with and without a glow (commits b58fdde to cd849e2).
- **The height is not a scale.** It goes from −80 to −15 dBFS with an exponent of 1.8, and a bar's difference from its neighbours counts 1.8 times. Without
  that, speech was one smooth hill and not like the picture. The colors use the real levels.
- **A bar rises within about 0.03 s and sinks within about 0.13 s.**

**Tried before:** plain bars from the bottom, and a wave like Siri's in black and white, in layers, as one plain shape, moving and still. From 2026-12-26 round dots from another
picture of the owner's, 55 columns of up to 12, linear in dB; and from 2026-12-28 the same dots as a fountain with gravity and air resistance, which the pointer, clicks and the
threshold's line could push (712c8ae).

**Decision.** The VMM works them out from the sound after the gain, which is what the guest gets, with Accelerate's Fourier transform
(`audio/src/spectrum.rs`), and writes them to the file that already has the levels (`docs/audio.md`).

- 60 bands (40 until 2026-12-29) of the same musical width from 80 Hz to 10 kHz, each 10 ms, from the last 43 ms. The lowest are narrower
  than the transform can tell apart, so neighbours there look alike.
- The window shows all pitches on the same scale.
- The file still has no samples. It is in a private folder, and the guest cannot read it.

**[V]** SwiftUI's canvas showed the bars 16 points too high in 1 of 140 frames, because it keeps only the part that is drawn on and that changed its size. With something almost clear all over
it, there was none in 700.

**[V]** Sines from 150 Hz to 9 kHz are in their band, at their level within 1.6 dB. With synthetic speech in real time
through the whole chain, the shape followed the words and was flat in silence.

## ADR-0057 — Liquid Glass in the launcher's windows (requested by the project owner, 2026-12-25)

The windows before the game match the game window: Settings before the first launch (and after a startup error),
Steam sign-in and the agreements. Until ADR-0059, macOS 15 kept them as they were.

- **Glass is on the controls and not on the content**, as Apple's
  [Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/materials) ask. The
  buttons are the system's glass capsules, and only the default one has the accent color. A first version with
  the whole window in glass was dropped, because the guidelines say not to use it for an app's background.
- **No title bar.** The window's buttons stay, and the title stays for the menus and VoiceOver. In Settings, the
  app's name, its version and the Mac are centered at the top, and in an agreement its title. Both are fixed.
- **What scrolls under a title or the buttons is blurred** by the system's scroll edge effect. It works only for
  SwiftUI's own scroll views and not for a web page, not even in SwiftUI's `WebView`. The agreement's page
  therefore has the full height of its text, inside such a scroll view, and passes the scroll wheel and the
  Page Up, Page Down, Home, End and arrow keys on to it. The height comes from the page, so it is limited.
- **The game window's corners** (radius 26) come from an empty toolbar, as there. The splash keeps its
  sharp corners (requested by the project owner, 2026-12-26).
- **The default button's label is white by a color on the label itself.** The system's is light blue on the accent
  color, and a color on the button does not change it.

**[V]** Seen in the light and the dark appearance on macOS 26.6 with sample data, without a VM or a real Steam
sign-in. With VRChat's real terms (17,385 points high), scrolling, the keys and a change of the window's width
worked.

## ADR-0058 — Only the essential settings before the game starts (requested by the project owner, 2026-12-26)

The Settings window had every setting, also before the first launch. The owner wants the less important ones left
out there: at least sound, microphone and camera quality.

**Decision.** The Settings window has only the guest disk, CPU cores, memory and the screenshots folder. The panel in
the game window has the rest. (Over a running game the window had everything until ADR-0059, for macOS 15.)

- **The first launch does not ask which disk to use**, only for its capacity: everyone starts with the `default` disk
  (requested by the project owner). After a startup error the choice is there, because another disk may start.
- **The first launch has only the button Launch VRChat** (requested by the project owner). The window's close button
  quits, and Reset has little to do while everything is at its default. The button is centered, large and 200 points
  wide, as in the welcome windows of Music and TV on macOS 26.6 **[V]**. Those of Photos, Mail and Feedback Assistant
  center theirs too, and Notes has it in the corner. The guidelines do not say where a single button goes.
- **That settings can change later is said under the title**, in the secondary color and without a box. Setup Assistant
  has such a sentence below a title ("You can change this later in System Settings."), and so does the system's template for
  these screens **[V]**. A box is for settings that belong together, and the first text was in one.
- **The window of the first launch does not scroll or resize** (requested by the project owner). Its height fits all
  settings and an error of two lines, so another setting there needs another height (`RuntimeSettings.setupHeight`).
- **Memory is typed like the disk's capacity**, without a stepper beside it (requested by the project owner).
- **The disk's capacity is filled in and not selected.** It starts with the saved capacity, else the disk's size (64 GB
  from the installer), else this Mac's default. The window used to open with that number selected, and what the user
  was typing at that moment replaced it (found and fixed 2026-12-26 **[V]**). Tab still goes to it first.
- **CPU cores is a pop-up button in the window**, for example "6 (recommended)" up to "10 (all)" (the project owner found
  the stepper off). The guidelines put a stepper next to the field with its value, and ours was at the other end of
  the row. The numbers are a short, fixed list, so a menu shows them all and nothing wrong can be typed.
- **New Disk… and Delete… are at the end of the menu of Disk to use**, and no longer buttons beside it (the owner found
  them off). They are needed rarely, and Delete… was always gray with one disk. macOS does the same with
  "Add Printer…" and "Edit Preset List…", and the game window's panel already had New Disk… in its list. The
  guidelines allow such an item in a pop-up button, and ask to dim what is not available.
- **vCPU QoS** is left out too: it is on by default, and few people know what it is.
- **Reset leaves settings that are not shown as they are**, as the panel in the game window already did for the sound.
  Saved values still apply.
- **Nothing in the app changes the game's volume or a fixed gain any more**, because the panel
  and the sound button have neither (ADR-0054). VRChat has its own volume settings.

**[V]** Seen on macOS 26.6 with sample data: the shorter form fits in the window without scrolling. Reset kept a
changed volume, camera quality and vCPU QoS there.

## ADR-0059 — Minimum macOS 26, for Liquid Glass (requested by the project owner, 2026-12-26)

**Context.** Each window had a second look for macOS 15, and the Settings window had a second form with the sound,
microphone and camera. None of it was ever run on macOS 15. The project is young, and the owner does not expect
people with older systems to have it.

**Decision.** Support macOS 26 and later, and only the look with Liquid Glass. This replaces ADR-0009.

- **The check before the launch is macOS's own.** With `LSMinimumSystemVersion` 26.0, an older macOS does not open
  the app and says which version it needs. A check in the app would come too late, because a program built for macOS 26
  uses parts of the system that older ones do not have. `install.sh`, the build from source and the Homebrew cask check too.
  No check of the Mac's model is needed: every Mac with Apple silicon can have macOS 26.
- **Removed:** the windows' older look, and the Settings window's sound, microphone and camera rows, which only a
  running game on macOS 15 showed.
- **Building needs Xcode 26 or later.** The files of the panel in the game window still have their marks for macOS 26,
  which do nothing now.
- **An app that is installed on macOS 15 is not protected from updating itself to this version**, after which it does
  not open. The owner chose not to handle that.

**[V]** macOS 26.6 refused an app whose minimum was above it (`-10825`) and ran nothing of it. `install.sh` stopped where
`sw_vers` said 15.7. **[I]** Neither was tried on macOS 15.

## ADR-0060 — Widgets for pictures and play time (requested by the project owner, 2026-12-26)

Withdrawn by ADR-0070.

The owner wants widgets with the pictures of the screenshots folders, and a calendar of the days VRChat was played,
colored by how long. The calendar counted launches at first, and the owner chose the time of all sessions of a day.
The pictures are the user's own and photos from Knowbody Online, mixed at random. A setting shows only one kind.
ADR-0062 changes what a click on a picture does, where the settings are, how often pictures change, where artworks
come from and the calendar's colors.

**Decision.** The app has a WidgetKit extension with two widgets, *Pictures* and *Play Calendar*. The launcher
writes what they show to `Application Support/VRChat for Mac/Widgets` (`app/WidgetExport.swift`), and the extension
only reads it (`app/widgets/`).

- macOS only loads sandboxed widgets. The usual way to share files, an app group, needs a paid developer account, and
  the app is signed ad hoc. The extension has a temporary exception instead: read access to that one folder.
- The launcher copies the 30 newest pictures there at each launch, and when the folders change while the VM runs. On
  the same APFS volume a copy is a clone and takes no space. So the extension needs no access to the folders, which
  the user can choose anywhere. A deleted picture stays in the widget until the next launch.
- It copies them only if the user has a *Pictures* widget, and deletes the copies otherwise (requested by the owner).
  macOS does not tell the app when a widget is added or removed. The launcher asks at each launch, when the folders
  change, and every 15 minutes of play. Until then a new widget shows artworks.
- The guest writes the pictures and is not trusted. The launcher copies only regular files of at most 128 MiB, opens
  them without following links, and does not decode them. The extension does, in its sandbox.
- It looks in the default folder, the saved one and those chosen before, and in their months (`2026-12`), but in no
  other subfolder.
- Time counts from the game's first window until it closes, restarts or signs out of Steam, or the VM shuts down. The
  launcher's own states say so (`startup` and `stopping`). The clock stands still while the Mac sleeps. A game that is
  open but not used counts. Only the seconds of each day are saved, at the end and every 15 minutes (chosen by the owner),
  so a crash loses no more than that. Midnight splits a session. Earlier play is not known: nothing recorded it.
- macOS limits how often widgets reload, so the calendar does every 15 minutes of play and at the end.
- A click on a picture opens the app with a link (`vfm-picture:`), which names a copy from the launcher's own list or an
  artwork. The app does not register the scheme, so web pages cannot use it. SwiftUI keeps such links from the app
  delegate and closes a window for them, so the launcher handles the Apple Event.
- The widget mixes artworks and screenshots by default. Up to half of the pictures in a timeline are screenshots,
  so that a few do not get lost among the artworks. Without screenshots it shows artworks.
- The artworks are 20 photos by seven VRChat players. The owner asked for more than the first eight, and more
  photographers. The launcher also saves them in `Widgets/Artworks` (requested by the owner), where the widget reads
  them. The extension uses its own before the first launch. Their license, CC BY-SA 4.0, asks for credit: the
  photographer's name is on the photo (`docs/licensing.md` §9). They stay out of the MIT license.
- *Pictures* has the small, medium and large sizes, and the calendar the small and medium ones. The owner found the next
  larger size of each unnecessary.
- Where macOS tints widgets, the calendar's four steps are steps of opacity.

**[V]** macOS 26 registers the ad hoc signed extension. A program with the same sandbox read the folder, and could not
read the pictures' own folder or the guest disks, or write. Links, FIFOs and other subfolders were not copied. Links from
the widget's scheme opened the listed picture and nothing else, with the app closed and open. Sessions with a pause
between them, one longer than the time between two saves (shortened for the test), and one over midnight added up as they should in a test program.

The launcher found a small *Pictures* widget that the owner had added from a test app, and copied, added and removed
pictures as the folder changed. An app without a widget deleted the copies.

Not tested yet: how the widgets look on the desktop (they were only drawn off-screen, in both appearances), and a click
there. **[V]** A session of a little over two minutes in VRChat added 138 seconds (2026-12-27).

## ADR-0061 — Keep the microphone free of gaps (2026-12-27)

**Context.** The project owner found the voice way worse than in a QuickTime Player recording. The host put 10 ms of silence
into it, and later left out 10 ms, about every ten seconds.

**Decision.** A reserve between Core Audio and the guest (`audio/src/reserve.rs`) waits for late sound instead of adding
silence. When it gets too long or short, it is corrected by 5 to 15 ms where the sound resembles itself, with a crossfade. That
also covers a microphone whose clock differs from the output's. It adds about 10 to 20 ms of delay **[I]**. The launcher log
reports a microphone that is late.

- **The automatic gain has no limit for peaks.** A target of 0 dBFS, which the slider of that day allowed, drove the voice far into the
  limiter. A limit was tried and helped, but the fixed target of −18 dBFS (ADR-0055) avoids the distortion by itself.
- **Echo suppression keeps its defaults.** Other settings hardly kept more of the voice.

Measurements are in `docs/measurements/2026-12-27-microphone-quality.md`.

## ADR-0062 — An app for the pictures, and artworks from the repository (requested by the project owner, 2026-12-27)

Withdrawn by ADR-0070.

The owner wants a small app that opens with a click on the *Pictures* widget: a viewer for screenshots and artworks,
after the look of macOS's Clock, where the user also chooses what the widget shows. The owner also asked whether artworks
could come from the repository, so that they can change without a release.

**Decision.** *VRChat Pictures* (`app/viewer/`) is an app inside the app, in `Contents/Helpers`. It is not in the
Applications folder, and **[V]** Spotlight does not list it.

- **It is a process of its own,** so that looking at pictures does not start VRChat. The launcher passes the widget's
  link on and quits if it was closed. The game window's Settings have a button beside Reset that opens the viewer. The
  sidebar is in a sandbox and asks the launcher (`openPictures`). The owner first wanted it in the bar, then in Settings.
- **Screenshots are drawn by Quick Look,** in its own process, because the guest wrote them.
- **The look is the owner's choice:** a dark window with one color for the bar and what is under it, tabs for the two kinds,
  tiles of a fixed size with the photographer or the date, Clock's smallest window (600 × 640), and a picture that
  grows out of its tile. Pictures get darker toward the top edge, under the bar. The owner tried a blur there first and
  did not keep it. macOS's own scroll edge effect gave the bar another color.
- **The settings are in the viewer's menu,** which follows Clock's menu for timers: what the widget shows, the order of
  screenshots, and the time (own, presets, recent ones or never). They are in `Widgets/settings.json`. They were an App Intent
  in the widget's **Edit** menu before, which needed a tool of Xcode in the build. With **Show in Widget** the widget
  keeps one picture. All *Pictures* widgets share the settings.
- **The time is in hours, minutes and seconds,** from 10 seconds. Apple's documentation advises against changes more often than
  about every 5 minutes, and that was the limit at first. **[V]** macOS 26.6 accepted a timeline of 240 pictures 10 seconds
  apart and changed them on time, and the extension took 15 MB at most for a small widget. macOS asks for new timelines only a
  few dozen times a day, so one lasts at least 40 minutes, and its 8 to 20 pictures come again and again until then.
- **Only the app may reload its widgets.** The viewer therefore runs the launcher's program with `--update-widgets`, which has
  no window and starts no VM.
- **Artworks come from `app/widgets/Artworks` on the repository's `main`.** `artworks.json` has a version, and the SHA-256 of
  each photo. The app downloads a list with a higher version, checks every photo, and only then replaces the saved
  ones. The photos in the app stay for use without a network. This is a request to GitHub, as for updates (ADR-0033): only
  release builds make it, and not if the check for updates is off. A list can only name files by their ID, and the app
  never runs anything from there.
- **The viewer's icon** is the launcher's with a white gradient in place of the blue one. It is made on the user's
  Mac too (`docs/licensing.md` §5).
- **The calendar follows GitHub's graph** (requested by the owner): the blue colors of its winter palette from its style
  sheets, and four equal steps up to the longest day. **[V]** Five public profiles have equal steps up to
  a maximum that leaves out unusual days. **[I]** GitHub does not publish that rule, and the calendar leaves out the longest 1% of
  days. The small calendar shows the month's total.
  The background is not black or white (the owner): Dark Mode has the blues of GitHub's "Dark dimmed"
  theme on a slate between that theme's and the dark one's, and Light Mode a light gray.

**[V]** Downloads were tested with a local server: new and older versions, a wrong hash, a missing file, a path as an ID, a
broken list and no network. In a test window, the button in Settings sent its request and the panel stayed open.

**[V]** With VRChat in a world, the launcher took the button's request and opened the viewer in front, with the user's
own screenshot, and the game went on.

Not tested yet: a download from the real repository by a release, a click on the button in the running game's window, and a click
on a widget on the desktop.

## ADR-0063 — Uninstall from the app's menu (requested by the project owner, 2026-12-27)

Withdrawn by ADR-0074. The launcher still puts its menu back after each event.

**Context.** The package (ADR-0047) is for people who do not use Terminal, but removing the app needed a command.
Moving the app to the Trash leaves the guest disks behind, which take many gigabytes, without a word about them.

**Decision.** **VRChat → Uninstall VRChat for Mac…** is in the launcher's menu and in the game window's. (Since ADR-0069 it is a
button at the bottom of Settings instead, so the game window's process no longer asks for it.)

- **The launcher asks and starts the work.** The game window's process handles guest data, so its command only posts
  an event, as for Settings. At worst, a guest that controls it can make the question appear.
- **One uninstaller.** The app carries `uninstall.sh` and runs it with `--from-app PID`. The launcher shuts down Steam and
  the virtual machine and quits. The script waits for that, removes what it removes from Terminal, and shows the result
  in an alert, because the app is gone by then. If VRChat does not quit, it removes nothing and says so.
- **The app and the guest disks go to the Trash**, as a deleted disk does (ADR-0049), so a mistake can be undone until
  the Trash is emptied. From Terminal they are still deleted.
- **A checkbox with the disks' size decides about them.** It is on: people who uninstall expect the space back, and
  the Trash keeps the disks until they empty it.
- **With Homebrew, the app shows the `brew` command instead** and can copy it. Homebrew would go on listing an app that
  something else removed.
- The command is off while an update runs, because the installer would put the app back.
- Docker data from source installs stays: an app does not have Docker's command in its path.

- **The launcher puts its menu back after each event.** When another window got the keyboard, SwiftUI took the launcher's
  items out of the menu bar and left only Enter Full Screen, so Uninstall was gone, and Settings, Edit and Quit with it.

**Consequences.** **[V]** On the M1 Max with macOS 26.6 (2026-12-27), with copies of the app that had another bundle
identifier and a separate home folder:

- From the launcher's menu, with the checkbox off: the app went to the Trash, the logs were deleted and the guest disk stayed.
- With the event that the game window's command posts, the checkbox on and the virtual machine starting: the virtual machine
  shut down, and the app and the disk went to the Trash. Both times the alert named the result. The installed VRChat, its
  settings and its disk stayed as they were.
- With stand-ins for the system's tools: a VRChat that does not quit and a Trash that refuses the app, after which everything
  was still there, and the use from Terminal as before.

**[U]** Not tried yet: a click on the command in the game's own menu, also in fullscreen, and the Homebrew message.

## ADR-0064 — Keep the 16 KiB IPA granule (2026-12-28)

**Context.** Hypervisor.framework maps guest memory in units (the IPA granule) of 16 KiB by default. macOS 26 can use
4 KiB instead, which ADR-0009 meant to use when present. It would let the memory shared with the guest's GPU driver start
at any 4 KiB boundary. Today it is aligned to 16 KiB, which costs little and which the guest kernel already checks. The
guest's own pages are 4 KiB either way, as FEX needs.

**Decision.** Keep the default, 16 KiB. The app does not set the granule.

**Consequences.** **[V]** On the M1 Max with macOS 26.6
([2026-12-27](measurements/2026-12-27-ipa-granule.md)), 4 KiB worked, but:

- VRChat in the home world without a frame limit ran at 83.3 fps against 85.8 fps with 16 KiB, 2.9% slower. Each of the
  three runs with 16 KiB was faster than each of the three with 4 KiB.
- x86-64 programs under FEX took 1-10% longer. The first use of new guest memory took twice as long, and random access
  over 4 GiB 28% longer.
- Nothing became meaningfully faster.

**[U]** Not tried: busy instances and other chips. Measure again if something needs 4 KiB alignment.

## ADR-0065 — A guide of three pages on the website (requested by the project owner, 2026-12-28)

Replaced by ADR-0071.

**Context.** The guide was one page (ADR-0037) about installing and signing in. For the camera, other ways to install and
how the app works it linked to Markdown files on GitHub, which are written for developers. The owner asked for several
pages in the manner of Apple's guides, with everything the guide links to on the website itself. A first version with 21
pages, a search field and a table of contents over the page was too much. The owner chose this one from smaller plans.

**Decision.**
- **Getting started** (`site/guide.html`) opens from the Guide link and begins with the installation. **Play VRChat** and **Help and
  more** are in `site/guide/`. The three links are at the top of each page, and the previous and next page at the end.
- **Short text.** Play VRChat explains the game window's controls in words, without pictures. Getting started shows the
  four windows that people click through.
- **Links to GitHub are only for what GitHub does:** the source code, releases and issues. The files in `docs/` stay the
  reference for developers.
- **Old links go on working.** Released installers and release notes link to `guide.html#open-anyway`, `#accessibility` and
  `#first-launch`, which are on the page. It sends the other anchors of the first version on. Do not remove them.
- **Still no build step** (ADR-0027). `scripts/check-site.py` finds broken links and anchors, links to documents on GitHub, and pages
  that are not in the order at the top. The Pages workflow runs it before it publishes.

**Consequences.** What changes in the app also has to change in the guide. Play VRChat explains the
camera since the first release that has it (ADR-0066). Do not publish that text before the release.

## ADR-0066 — The camera in releases, captured with AVFoundation (approved by the project owner, 2026-12-28)

**Context.** The game window has a camera button since v0.1.4, but no release up to v0.1.5 could show a camera to
VRChat. The guest's receiver, the v4l2loopback driver and the patched capture filter were only installed by a development
script. The Mac also needed FFmpeg 9.1 from Homebrew, and without it the camera failed with a line in the log. And the
capture filter was used with exactly one build of Proton Experimental, which Steam had replaced by 2026-12-21.

**Decision.**

- `build-rootfs.sh` puts the three parts in the system image and stops when the driver is missing. The files are in the
  list that `update-system` copies, so existing disks get them with an update.
- The VMM captures with AVFoundation, scales with VideoToolbox, and chooses pictures by their time to keep the rate. FFmpeg
  only wrapped AVFoundation. The development test pattern is drawn by the VMM.
- `install-proton-dxmt` uses the capture filter with the whole Proton series `experimental-11.0`. `dlls/qcap` and
  `include/wine/unixlib.h` are the same in the builds of 2026-12-09 and 2026-12-21 **[V]**.

**Consequences.** Users install nothing for the camera. A quality change no longer reopens it. If Valve changes the calls between
`qcap.dll` and `qcap.so` within a series, the camera breaks until the filter is built again; with the earlier rule it broke
with every Proton update. The audio modules follow in ADR-0067.

**[V]** Results are in [2026-12-28](measurements/2026-12-28-camera.md). In VRChat, Selfie Expression followed
the owner's face. **[U]** Not confirmed yet: the camera prompt on a Mac that
never gave access, unplugging a camera during use, and a build from GitHub Actions.

## ADR-0067 — The audio modules with the whole Proton 11.0 series (approved by the project owner, 2026-12-29)

*Replaced by ADR-0083: the modules are Valve's again.*

**Context.** `install-proton-dxmt` used our `mmdevapi.dll` and `winepulse.so` with exactly one build of Proton Experimental,
20261209. With 20261221 the app silently went back to Valve's modules. Windows programs then see no device that is
connected later, and the microphones include a "Monitor of …" for each output **[V]**. Choosing one would send the
game's own sound to others **[I]**.

**Decision.**

- **The series rule of the camera filter** (ADR-0066) is also used for the audio pair. The two modules call each other
  through `dlls/mmdevapi/unixlib.h`, and both are ours, so they are replaced together or not at all.
- **Valve's own changes** between our pin 957ac7cf and 99e19772 (20261221) are a patch, `0003-valve-audio-20261221.patch`: spatial
  audio objects and a simpler timestamp. The pin stays, because it has a tag and 99e19772 does not.
- **`scripts/check-proton.py`** compares Valve's current source of the replaced modules with the state that ours match. The release workflow runs it and
  shows a warning, because a difference needs a look and not always a change.

**Consequences.** Between releases, a Proton update can bring changes that our modules lack, or, less likely, need something from the rest of
Wine that changed. With another series the app uses Valve's modules again. VRChat's microphone list still does not
change while it runs, because VRChat reads it once ([audio](audio.md)).

**[V]** Results are in [2026-12-29](measurements/2026-12-29-audio-modules.md). **[U]** Not tried yet: VRChat with these modules.

## ADR-0068 — No noise gate of our own (requested by the project owner, 2026-12-29)

**Context.** ADR-0050 added a noise gate, which silenced the microphone below a level. VRChat has an activation threshold in its microphone settings that does the same,
later in the same chain. With both, a player who is cut off cannot tell which one does it, and has to set two levels.

**Decision.** The gate, its settings and its number in the game window are gone. Echo suppression, voice isolation and the automatic gain stay.

**Consequences.**
- One of Apple's three units is no longer needed, and the microphone reaches the game 5 ms sooner.
- What isolation leaves of noise, and people farther away, reach VRChat. Its threshold has to silence them.
- The automatic gain comes before VRChat's threshold, as it did before the gate, so one setting there fits quiet and loud voices **[I]**.
- Saved levels (`noiseGate`, `noiseGateLevel`) stay in the preferences and are not read.
- The last commit with the gate is 6ef32ad.

## ADR-0069 — Settings in a window of its own, also during the game (requested by the project owner, 2026-12-29)

**Context.** The game window had a bar of Liquid Glass at its top right, with fields for the settings and the microphone and a list for the camera (ADR-0048, ADR-0053,
ADR-0054). After many designs of the microphone's field, the owner wanted none of that, but one ordinary window like the one before the first launch.

**Decision.** The Settings window has all settings and opens over the running game with Settings… (Command-comma). Nothing is drawn over the game any more. This replaces the parts of
ADR-0048, 0053, 0054, 0056 and 0058 about the game window's panel.

- **Microphone and Camera come first.** Echo suppression, voice isolation and the automatic gain are the Mac's switches, without icons. What each does is in its
  tooltip: a line under each title was too much for the owner. *On 2026-12-29 short lines were tried again, under these switches, the camera's quality and
  every other setting, and all removed again by the owner. Two names are Apple's way of saying it: "Voice Isolation", as in Control Center, and "Automatically adjust volume", like "Automatically adjust brightness" in Displays.*
- **The microphone and the camera are saved at once,** because the running game follows them and a player wants to hear the difference. Everything else needs Apply, as before,
  because it may need another launch. There is no Cancel or Close button: the window's own button and
  Command-W close it, and drop what was not applied (requested by the owner).
- **Uninstall…** is at the bottom of Settings, and no longer in the menus (requested by the owner).
- **Before the first launch** the window has only what it had (ADR-0058), so there is no Uninstall yet.
- **The buttons for the pictures and the website** are gone (ADR-0070).
- **The way to it is only the menu or Command-comma.** During mouse-look the menu bar cannot be reached with the pointer, but the shortcut works.

- **A new disk is made in a sheet** with a name, a size and Create, like Disk Utility's, because the owner found the row that turned into a
  name field unlike Apple's. It suggests a free name and the recommended size, from a menu of the sizes that fit. A row under the disks shows its
  progress and has Cancel.
- **After a failed launch,** Open Settings in the alert opens this window too.

**What went with the panel.** Its library, the settings' socket, the copies of the game's picture for its color, the ripple and the blur, and the levels and spectrum of the
microphone that only it read. The sandboxed process of the game window can no longer ask for changes of the settings at all. It still may not write the file with the
sound's settings (`VFM_AUDIO_SETTINGS`). The empty toolbar that gives the game window its corners is now in `window.m`. The last commit with the panel in use is
358ab28, and with its code dc47cd1.

**[V]** In a preview with sample data, each switch was saved at once, the first launch's window was as before, Return in the sheet started a new disk, and
Escape did not. The window over the running game is still to be tested.

## ADR-0070 — No widgets and no picture viewer (requested by the project owner, 2026-12-29)

**Context.** The app had two widgets (ADR-0060) and *VRChat Pictures* with photos by VRChat players (ADR-0062). The owner wants the app to be plain VRChat,
without extras.

**Decision.** All of it is gone: the widgets, the viewer, the photos with their license, and the download of new ones. The app no longer counts
the play time or copies screenshots. **Help → Screenshots Folder** opens the folder in Finder, beside the logs. The game window's process can only ask for that,
and the launcher knows which folder it is.

- **Version 0.1.5 was released with them.** An update removes the widgets with the old app. The folder `Application Support/VRChat for Mac/Widgets` stays, with the
  play time and copies of up to 30 screenshots, until that folder is deleted with the guest disks. `uninstall.sh` and the cask no longer mention the widgets
  (requested by the project owner, 2026-12-29), so what macOS keeps for them stays: `~/Library/Containers/org.vfm.launcher.widgets`, the folder of the same name in
  `Application Scripts`, and the viewer's preferences and window state.
- **The photos stay in the repository's history** and in the releases up to 0.1.5, under CC BY-SA 4.0 with their credits.

## ADR-0071 — One page for the guide (requested by the project owner, 2026-12-29)

**Context.** The guide had three pages (ADR-0065). The owner found "Getting started" confusing: people come to learn how to install the app.

**Decision.** `site/guide.html` is the whole guide and is called **Install VRChat for Mac**.

- **It follows the installation in five numbered steps,** from the installer to the first sign-in in VRChat.
- **Each setting is explained where it appears:** the four of the first launch under the picture of their window, and the others first in
  Help and more. A setting that is added, renamed or removed in the app has to change there too.
- **Everything else is in one section right after the steps, Help and more** (requested by the project owner, 2026-12-29): the other settings, the camera,
  removing the app and a few problems, in a few lines each. How the app works, the installer's options, building from source and the license are for
  developers, and are in the README and `docs/`. The home page answers the common questions.
- **Old links go on working,** as in ADR-0065. The anchors `open-anyway`, `accessibility` and `first-launch` are on the page. Do not remove them.
  The other two pages were online for less than a day, so nothing leads on from them.
- **There is still no build step.** `scripts/check-site.py` finds broken links and anchors, and links to documents on GitHub.

**Consequences.** A push to `main` publishes the page at once, but it describes the Settings window of ADR-0069, which releases up to v0.1.5 do not have.
Publish both together. The camera (ADR-0066) is not in those releases either.

## ADR-0072 — Settings are saved at once, without Apply and Reset (requested by the project owner, 2026-12-29)

*ADR-0075 changes the look and the words of Quit & Reopen.*

**Context.** The Settings window had Apply, a question after it, and Reset. The owner asked how Apple would do it. System Settings saves
each change as it is made. It has no button that resets everything, and macOS offers to quit and reopen an app that has to start again
to use a new permission.

**Decision.**
- **Each change is saved at once.** The launcher checks it as before. If it refuses, the form shows the saved settings again and why.
- **A typed number is saved with Return, when the user leaves the field and when the window closes,** not with each digit. One that is not
  possible becomes the nearest that is, with a message.
- **Quit & Reopen appears at the bottom** while the running session has other settings than the saved ones, and the text beside it names
  them. The microphone and the camera change at once, so they never bring it up. It replaces the note "Applies next
  launch" under each section and the question after Apply. It ends the session like Quit, and starts again as if the user had opened the
  app while it shuts down. It looks like the form's other buttons, not blue or large, because the changes are saved already. Nobody has to use it: the next launch has the settings too. While VRChat starts, there is only the text.
- **No Reset.** No setting names a recommended value (ADR-0077).
- **The first launch keeps Launch VRChat,** which saves what the window shows.

**Consequences.** Cancel is only where something is started that can be stopped: in the sheet for a new disk, and while a disk is created.
**[V]** In a preview with sample data (2026-12-29): a number being typed was not saved, and was with Return, on leaving the field and on closing
the window; 2 GB of memory became 8, and a capacity that does not fit became one that does. **[U]** Quit & Reopen with a real session.

## ADR-0073 — A new disk's progress is in the row of the disk (requested by the project owner, 2026-12-29)

*Replaced by ADR-0076: the progress is in the sheet.*

**Context.** While a disk was created, Settings had one row more, with a step, a spinner and Cancel (ADR-0069). The owner did not like
the extra row.

**Decision.** The row **Disk to use** shows it: the new disk is "Creating…" there, with a small spinner beside it, whose tooltip is the step.
In its menu, **Stop Creating** takes the place of **New Disk…**, because one disk is created at a time. If the disk cannot be created, an
alert says why and has **Show Log**. It waits until Settings opens if the window is closed.

## ADR-0074 — No uninstaller in the app (requested by the project owner, 2026-12-29)

**Context.** Uninstall was in the app's menus (ADR-0063), then in Settings. Apple's guidelines describe Settings as general options that
are rarely changed, and Uninstall is an action. Apple tells people to use an app's uninstaller if there is one, and to drag the app to the Trash
otherwise. Parallels Desktop has none, and leaves its virtual machines on the Mac.

**Decision.** The app has no Uninstall. People drag it to the Trash. `uninstall.sh` stays for Terminal, without `--from-app`, and the app no
longer carries it. Homebrew's commands stay as they are.

**Consequences.** Dragging the app to the Trash leaves the guest disks, which can take many gigabytes, and the app cannot say so at that moment. The guide
shows the folder to remove with it, and the command of `uninstall.sh` for people who installed with Terminal.

## ADR-0075 — The look of Quit & Reopen, and a stop button for a new disk (requested by the project owner, 2026-12-29)

*ADR-0076 replaces the ring and its row, and the button Download.*

**Context.** The owner doubted that Quit & Reopen at the bottom of Settings and the way a new disk is created are Apple's way, and asked to
verify both. Compared with Apple's Human Interface Guidelines and the interface texts in macOS 26.6:

- **[V]** Privacy & Security has the button "Quit & Reopen" with "Later" and "You can choose to quit “%@” now, or do it on your own later."
  (`SecurityPrivacyExtension.appex`, `HomePrivacySettingsExtension.appex`). Language & Region asks the same way ("Relaunch Now", "Don’t
  Relaunch"), as does the Settings window that macOS gives to iPad apps for the window size ("Relaunch App", "Not Now", `UIKitMacHelper`).
  **[I]** From these texts, it is a question when the setting changes. No example of a button that stays in the window was found for an app.
- **[V]** Feedback Assistant has only a text: "Changes take effect next time you open Feedback Assistant."
- **[V]** The guidelines: a spinner suits a background operation or a place next to a control; show how much is done when it is known; let
  people stop it with a button; use a sheet to ask for what an action needs. A pop-up button is for choices, and a pull-down button for
  actions. Apple's print dialog still has Add Printer in its pop-up menu of printers.

**Decision.**
- **Quit & Reopen stays at the bottom of Settings.** A question at each change, like macOS's, was built and tried. The owner preferred the button, but not
  its look.
- **It has the shape and size of an alert's button, in gray:** a capsule, at the end of the bar. macOS 26 makes large buttons round, and small and medium
  ones, like Choose… in a row, squarer. Blue was tried. The owner chose gray: the changes are saved already, and nobody has to click it. Beside it is
  "Quit VRChat for this change to take effect.", close to macOS's own words, and the settings' names in small gray text under it. While VRChat starts there is
  no button, and the text says that the change takes effect next time.
- **The form never moves when the bar appears** (requested by the owner). An empty space under Screenshots is always there, so at the
  form's end the button covers nothing, with the same gap above it as below it. With 16 points more, the space was too large for the owner. Elsewhere the bar lies over the rows, which are blurred behind it. Before, the form scrolled on when its
  last row was in view, and the owner did not want the whole form to move. The space is a part of the form and not an inset of the scroll view, because
  the rows in an inset get no clicks **[V]**.
- **One control shows how far a new disk is and stops it:** a ring with a stop square in it, like downloads had in the App Store. It fills while
  the size of the download is known, and turns otherwise. **[V]** The Mac's App Store still has the square's picture (`BuyButtonStop`). **[R]** Its downloads now
  have a pause button (App Store User Guide). Ours stays a stop square, because a stopped download starts again from the beginning. A ring, a separate x button and the menu side by side were tried first. No Apple example of such a row
  was found.
- **No row changes its height, and none is added.** While a disk is downloaded, the ring is the only addition, and its tooltip names the disk and says how much is
  downloaded. The menu's choice has the disk's name and capacity like the others, without "Creating…". A capacity that Linux
  could not apply and a screenshots folder that it could not open are short gray notes before the control, in the same line.
- **A new disk is "downloaded", not "created".** That is what takes the time and what people wait for, so the sheet has **Download**, and the tooltip and the
  alert say the same.
- **New Disk… and Delete… stay in the menu of disks,** although the guidelines prefer another control for actions. New Disk… is like Add Printer.

**Consequences.** No Apple window with such a button at the bottom was found, so the place is ours and only the look is Apple's.
**[V]** In a preview with sample data (2026-12-29): the button for one and for several settings, light and dark, without it while VRChat starts, and a click on
it; the ring, filling and turning, and a click on it; and the ring's numbers from curl's recorded output. The form had the same height in all of these states, and moved by 0 points when the bar appeared and went, at its start, its end and between. **[U]** A real session and a real
download.

## ADR-0076 — A new disk's download is in its sheet (requested by the project owner, 2026-12-29)

*ADR-0078 moves the download to a row of Settings, and so removes Hide and the menu's Downloading… The typed capacity, Create and the menu's plain names stay.*

**Context.** The owner knew the ring with the stop square from Apple's downloads, but doubted its place. In the App Store it takes the place of the button of the app that
is downloaded. Here it was beside a menu of disks, which already had the new disk as its choice, and it appeared far from the button that started the download.

**Decision.**
- **The sheet that asks for the disk then shows its download:** a bar, the percentage and **Cancel**, as Disk Utility shows its work in the sheet that asked for it. The
  bar moves back and forth while the size is unknown. The sheet closes when the disk is ready. If the download fails, it closes and an alert says why.
- **Hide** closes the sheet and the download goes on, because macOS closes no window that has a sheet open. "Continue Download in Background", as macOS says for languages to
  translate, was tried, and the owner did not like it. In the menu of disks, **Downloading “disk-2”…** then takes the place of **New Disk…** and opens the sheet again.
- **The rows of Settings show nothing of it.** The disk to use stays the old one until the new one is ready. The launcher then chooses the new one, unless the user has
  chosen another one since.
- **The capacity is typed,** as in Settings. The owner did not want to select it from a menu. It starts with the recommended one, and Create says if it does not fit.
- **The menu of disks has only names.** The owner did not want the capacity beside them, and the row below has it.
- **The button is Create** (the owner's choice, after Download was tried). The text above it says that Linux is downloaded.

**Consequences.** **[V]** In a preview with sample data (2026-12-29): a capacity that is too large, one that is no number, Return in both fields, the bar in both forms, light and dark,
going on in the background and opening the sheet again, the new disk as the disk to use, a failure, and Escape before and during the download. No row changed its height.
**[U]** A real download.

## ADR-0077 — CPU cores with arrows (requested by the project owner, 2026-12-29)

**Context.** The menu of CPU cores (ADR-0058) had "6 (recommended)" and "10 (all)". The owner doubted that it is Apple's way.

**Decision.** The row has the number and the Mac's stepper, which stops at the least that VRChat needs and at all of the Mac's cores. An Automatic choice, as Logic Pro has for its
threads, was proposed, and the owner did not want it. **Recommended values are gone** from Settings, its tooltips and the guide (the owner: not needed). A new Mac still starts with them.

**Consequences.** **[V]** In a preview (2026-12-29): each click was saved, the arrows stopped at 6 and 10 on the M1 Max, and the row kept its height.

## ADR-0078 — A new disk's download takes the place of the menu of disks (requested by the project owner, 2026-12-29)

**Context.** Settings cannot close while a sheet is open, so the sheet with the download (ADR-0076) needed Hide, and then a way to open it again, which was hard to find. A small
window like Finder's was built next. Before trying it, the owner proposed to turn the row **Maximum data capacity** into the progress bar. In the preview, the owner then found
that the download and the capacity do not belong together.

**Decision.** The sheet closes with Create. While the disk is made, the row **Disk to use** has the percentage, a bar and a button that stops it. That
is where New Disk… was chosen. Between the bar and the button, the percentage left a gap that the owner did not like. Before and after the download itself, the bar moves back and forth without a percentage.
The title is "Creating “disk-2”…" all the time, like the button Create. "Downloading “disk-2”" was wrong, as what is
downloaded is an image and not the disk. "Downloading disk image…" was tried too, and a title for each of the installer's steps, which changed too often (all by the owner). The gray text before the bar says the current task instead:
"Preparing", "Downloading 42%", then "Unpacking". It follows the first word of the installer's steps, so `install.sh` has a step for the unpacking. The row and its title stay where they are. The capacity below is then the new disk's, and is locked. The menu and
the capacity of the disk in use return when the download ends. Settings can close meanwhile. If the download fails, the launcher's alert says why and has **Show Log**,
also with Settings closed.

**Consequences.** Another disk cannot be chosen, deleted or added for that time, about a minute. Nor can the capacity of the disk in use be seen or changed (both requested by the owner). **[V]** In a preview with the real code that
follows the installer and an installer that only pretends (2026-12-29): the bar in both forms, light and dark, a long name, the button that stops it, the new disk as the disk to use, the capacity
before, meanwhile and after, and a failure. The real `install.sh --disk-only` with a small image from `--release-files` prints these steps. The form had the same height throughout. **[U]** A real download, and the alert of the launcher.

## ADR-0079 — Disk sizes in GB, as macOS shows storage (requested by the project owner, 2026-12-29)

**Context.** **Maximum data capacity** counted in GiB. macOS shows storage in GB of 1000³ bytes, so the numbers did not match:
on a Mac whose volume has 994.7 GB, **Max** was 926 GiB, and 186 GB of free space were 173 GiB. The app's other messages
about storage were in GB already.

**Decision.** Settings, its warnings, `install.sh --capacity` and new disks count in GB. A new label alone would have been
7% off. The numbers of ADR-0051 stay: at least 16, by default 64 in steps of 16, 4 more than the files take, and
warnings below 3 (guest) and 20 (Mac).

- **Memory stays in GiB with the label GB**, as macOS shows a Mac's memory.
- **Existing disks keep their size and limit to the byte** until the user chooses another. They show the nearest GB, so
  64 GiB is 69 GB. Typing 64 makes that 64 GB, which reserves the rest of the disk and deletes nothing.
- **`Instances/NAME/capacity` has the unit**, for example `64 GB`. A number alone is from version 0.1.5 or earlier and means GiB.
  Those versions find no number in the new text and use the disk's own size. A bare number of bytes would have made them
  extend the disk to 1 PiB.
- **`vfm-vmm --disk-capacity` and `scripts/guest-set-capacity.sh` take bytes.** 1 GB is not a multiple of the file system's
  blocks of 4 KiB, so the VMM and the installer round the image up to a whole MiB.
- **16 GB are 14.9 GiB.** Linux, Steam, Proton and VRChat take 10 GiB without VRChat's cache, and updates needed up to 3.4 GiB.
- With 60 GB free, the default is still 48. That is less than the 48 GiB of before, and holds the 44 GiB (47.2 GB) that
  ADR-0051 counted.
- The picture of the first launch on the website shows this window with version 0.1.6, the release after 0.1.5. If that release gets another number, take
  it again (`tools/guide-screenshots/capture.sh VERSION`).

**[V]** (2026-12-29) `install.sh --disk-only --capacity 20` made a disk of 20,000,538,624 bytes. In a VM on it, with 1.2 GB used,
limits of 20 GB, 16 GB, 5 GB and 16 GiB left 17.5, 14.8, 3.8 and 16.0 GB free. A limit of 100 GB extended the disk to
100,000,595,968 bytes and its file system with it, and 64 GiB after that left 67.5 GB free. In the settings model, a disk
with a saved `64` shows 69 GB, and saving another setting keeps 68,719,476,736 bytes. These checks were made with the
Settings of version 0.1.5. **[U]** The fields of the Settings window (ADR-0072) and of the sheet for a new disk have the same
conversions since the merge, and were not used with VRChat yet.

## ADR-0080 — VRChat chooses the camera's size, and the app has no camera quality (decided by the project owner, 2026-12-29)

**Context.** Settings had a camera quality, Low, Balanced or High, of at most 400 × 300 at 15 pictures per second. VRChat saw a camera with this one size, and the Mac sent smaller
pictures at Low and Balanced, which the guest enlarged again. VRChat has a quality of its own for Selfie Expression. According to its wiki it takes 177 × 144 to 800 × 600 at
5 to 30 pictures per second, and all camera data is processed on the computer **[R]**.

**Decision.**

- **Each camera offers 800 × 600, 640 × 480, 320 × 240 and 176 × 144,** at any rate up to 30, as a webcam does. The Mac takes and sends what the program chooses, and nothing is
  enlarged on the way.
- **After a program has chosen, the pin offers only that type,** as cameras do on Windows.
- **The setting is gone from the app,** with its file and the VMM's options for it. There is one place for the quality, VRChat's.
- **The Mac's 4:3 formats go first,** because all sizes have that shape or nearly, and VRChat's wiki asks for a webcam that supports 4:3 **[R]**.
- **The app and the guest's `vfm-webcam.dll` (ADR-0082) have to match.** An update of the app brings both.

**Rejected.** The full size and rate of each camera at High, which was built and measured on the branch `windows-camera-full-quality`: 1920 × 1080 at 30 took 187 MB per second into the VM and about 0.5
cores in it, and 1920 × 1440 at 60 about 1.4 cores. VRChat asks for no more than 800 × 600, and **[I]** its tracking shrinks what it looks at to about 256 × 256: it loads Google's
MediaPipe. A change of the size also needed Selfie Expression to be turned off and on, and a user reports that VRChat loses memory each time
([bug report](https://feedback.vrchat.com/bug-reports/p/turning-selfie-expression-on-and-off-repeatedly-causes-major-vram-and-ram-leak)) **[R]**.
One fixed size of 800 × 600: a program that needs 5 small pictures per second would get 30 large ones.

**Consequences.** **[V]** VRChat asks for one size at each level of its own quality, and opens the camera again by itself when the quality changes
([measurements](measurements/2026-12-29-windows-camera.md)). Someone far from the camera could have gained from a larger picture.

## ADR-0082 — A Windows camera of our own, with unchanged Wine (tried at the project owner's request, 2026-12-29)

**Context.** Wine's capture filter offers a camera as RGB24 only, and its Smart Tee cannot give VRChat an RGB32 preview. ADR-0066 replaced `qcap.dll` with
a repaired one, made for one Proton series. With the next series the camera would stop until we built it again. The guest also needed a video driver
(v4l2loopback, GPL) and a kernel that loads modules, only to hand pictures to Wine.

**Decision.**

- **`vfm-webcam.dll` is a DirectShow camera with a preview pin of its own,** so Wine does not use its Smart Tee. It uses only public Windows interfaces.
- **It is registered as a Windows camera is,** in the open: `regsvr32` at each start of the game, with the Mac's cameras of that time. It is in the
  `proton-dxmt` tool's folder under its own name. If Easy Anti-Cheat ever refuses it, the camera goes, and the DLL is not hidden or disguised.
- **`vfm-camera` only passes connections on,** from 127.0.0.1 to the VMM. It does not know the protocol, which only the VMM and the DLL share.
- **`qcap.dll` is Valve's again.** The patch, its build, the driver, its udev rule and the kernel's module support are removed. An update of the app removes
  the files from existing disks.

**Rejected.** Converting the pictures to another format before Wine: its capture filter takes several formats from a driver but offers only RGB24. Waiting for the fix in Wine: it was
proposed upstream (merge requests 10269 and 10377) and closed without a merge.

**Consequences.** The camera no longer depends on the Proton series. It depends on DirectShow, on `regsvr32` in the prefix and on the game's use of DirectShow for webcams.
Two programs cannot use one camera at the same time, which the driver allowed. **[V]** VRChat used the camera
for 17 minutes with Easy Anti-Cheat running ([measurements](measurements/2026-12-29-windows-camera.md)).

## ADR-0083 — Valve's audio modules, with a filter for the microphones (requested by the project owner, 2026-12-29)

**Context.** ADR-0067 replaced Wine's `mmdevapi.dll` and `winepulse.so` to keep "Monitor of …" out of the microphones and to show devices that
are connected later. The pair fits one Proton series. With the next one the monitors would come back until we built it again.

**Decision.**

- **`vfm-pulse-filter`** stands between the game and the guest's sound server and leaves the monitors out of the list of sources. Everything else passes
  unchanged, and so does a list that it cannot read. `audio-session` starts it, and Steam and the game use its socket.
- **The modules are Valve's again.** `install-proton-dxmt` puts them back on disks that have ours. The patches, their build, the pin of Valve's Wine
  source and `scripts/check-proton.py` are removed, and releases no longer contain the modules (2026-12-30).

**Rejected.** Wine's ALSA driver, which needs no program of ours: it lists only "In: default" unless a list of names is written at each start of the
game, and recorded sound comes later and in larger lumps.

**Consequences.** Nothing in Wine depends on the Proton series any more. Windows programs see no device that is connected later. That changes nothing for
VRChat's microphones, because VRChat reads its list once ([audio](audio.md)). A program that records what an output plays finds no monitor.

**[V]** VRChat listed five microphones and no monitor, and its sound was the same with the filter and without
([measurements](measurements/2026-12-29-audio-without-wine-modules.md)). **[U]** Not tried: a busy world, and how others hear the voice.
