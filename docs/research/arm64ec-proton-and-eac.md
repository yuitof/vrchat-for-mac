# ARM64EC Proton, FEX and Easy Anti-Cheat

Status: research findings. This document drives ADR-0005 (CPU execution path for VRChat) in
[decisions](../decisions.md). Studied revisions: Proton `e78e1232` (tag `proton-11.0-3`), FEX
`b328dc17` (`FEX-2612-45`). Labels: **[V]** verified in source or primary docs, **[R]** reported by a
third party and not verified by us, **[I]** inference.

## 1. Two ways Proton runs x86-64 Windows code on ARM64 Linux

### Path X: x86-64 Proton under Linux-level FEX

```
ARM64 Linux kernel
 └─ FEXInterpreter (binfmt or Steam's FEX compatibility tool) ─ x86-64 Linux userland (Steam Linux Runtime)
     └─ Proton x86-64: wine (x86-64 ELF unix side) + x86-64 PE DLLs + game
```

Everything above the kernel is translated: Wine's Unix side, every Windows DLL including the graphics
front end, and the game. FEX enables hardware TSO through `prctl(PR_SET_MEM_MODEL, TSO)` when the
kernel supports it (`external/FEX/Source/Tools/FEXInterpreter/FEXInterpreter.cpp:276-291`). **[V]**
FEX can forward selected Linux libraries to native ARM64 versions through host thunks:
`libGL`, `libvulkan`, `libdrm`, `libasound`, `libX11`, `libwayland-client`, `libEGL`, `libSDL2` and
others (`external/FEX/ThunkLibs/`). **[V]**

### Path E: ARM64EC Proton (Proton built with `TARGET_ARCH=arm64`)

```
ARM64 Linux kernel
 └─ Proton ARM64: wine (aarch64 ELF unix side, native) + ARM64/ARM64EC PE DLLs (native)
     └─ x86-64 PE code (the game) emulated in-process by FEX as an ARM64EC emulator DLL
```

Verified in `external/Proton/Makefile.in`:

- `TARGET_ARCH=arm64` gives `ARCHS += aarch64-unix aarch64-windows arm64ec-windows` (`:72-83`).
- Wine is configured with `--enable-archs=arm64ec,aarch64,…` (`:654`).
- FEX is built as Windows DLLs for `aarch64` (WoW64, i386 guests) and `arm64ec` (x86-64 guests), plus
  a FEX unixlib for `aarch64-unix` (`:885-926`). Proton's FEX submodule is pinned at `14c92681`.
- DXVK, dxvk-nvapi and vkd3d-proton are built for `arm64ec` (`:747, 769, 871`), so the graphics front
  ends run natively.

DXMT can be built the same way: `external/dxmt/build-arm64ec.txt` uses `arm64ec-w64-mingw32-gcc`
with `-marm64x`. **[V]**

### Cost difference

SteamAC measured both paths with DXMT on an M5 Max (Death's Door, Unity, D3D11, 120 FPS cap). VM CPU
was a median 342% on ARM64EC Proton 11.0 versus 406% on x86-64 Proton 10.0, about 16% less, and
games started ~1.5 s sooner (`external/steamac/manual/vulkan-drivers.md:215-230`). **[R]** Some
titles crash only under x86-64 Proton + FEX (same file, `:192-195`). **[R]**

## 2. Easy Anti-Cheat decides the path for VRChat

How EAC works under Proton: Proton loads EAC's **Linux** module from the "Proton EasyAntiCheat
Runtime" (Steam app 1826330) into the Wine process. That module is an x86-64 Linux shared library.
**[R]** (Proton documentation and community reports; Proton's runtime integration was not traced in
source in this phase.)

**Consequence: under ARM64EC Proton the Wine process is aarch64, so the x86-64 EAC module cannot be
mapped.** The reported failure is the EAC bootstrapper's `206, 'Failed to load the anti-cheat
module'` right after `Starting Wine module mapping`. The reported fix is to select x86-64 Proton
Experimental instead of `Proton 11.0 (ARM64)`
(<https://github.com/StonkGuy/steamac/issues/7>). **[R]** This is consistent with the architecture
above. **[I]**

Running EAC under Path X currently needs FEX fidelity fixes:

- <https://github.com/StonkGuy/eac-arm64-emulation-poc> (MIT) describes patches to FEX that make it
  "faithful enough to run an x86-64 EAC game under Proton". **[R]**
- Required for VRChat according to that work and to SteamAC Lite's documentation
  (`external/steamac-lite/docs/eac-how-it-works.md`) **[R]**:
  - 0001 `ptrace` emulation. EAC's launcher injects its client with ptrace.
  - 0002 stop write-protecting pages that keep faulting on self-modifying code.
  - 0007/0008 signal-mask and syscall-register fidelity.
- Both state that the EAC client is the stock, unmodified one and that nothing fakes or short-circuits
  EAC's result. **[R]**
- Reported results: VRChat with genuine EAC (bootstrapper result
  `301, 'Easy Anti-Cheat successfully loaded in-game'`) on Apple M2 under Asahi Linux + muvm, and on
  macOS in libkrun guests (SteamAC Lite, M1 8 GB). **[R]**
- 48-bit VA guest kernels work. 39-bit VA kernels fail, because EAC's launcher maps a fixed page at
  `0x7001_0000_0000`. **[R]**
- Some of these fixes are in upstream FEX 2611. The rest are carried as a branch
  (`StonkGuy/FEX`, tags `eac-2610.5`, `eac-2611.1`). **[R]**

Epic has not announced aarch64 Linux EAC modules or FEX support. A public request on Epic's forum
had no staff reply (<https://forums.unrealengine.com/t/easy-anti-cheat-linux-proton-arm64-fex-emu-support/2695780>,
read 2026-12-11). **[R]**

### VRChat's position on virtual machines

<https://docs.vrchat.com/docs/using-vrchat-in-a-virtual-machine> (updated 2025-11-13, read
2026-12-11) says running VRChat in a VM "is not directly supported". It also says EAC "generally
fails" in VMs and that, where virtualization works alongside EAC, "we don't mind if you do this".
**[V]** (page text) The page's workarounds (hypervisor vendor-ID and SMBIOS changes) target Windows
guests. **This project does not adopt them.** Our policy is no spoofing, masking or circumvention
of any kind (see [CLAUDE.md](../../CLAUDE.md)). Whether EAC accepts our unmodified libkrun guest is
therefore an empirical question for M13. SteamAC Lite reports that its libkrun guest works with its
optional "realism" script left off. **[R]**

### ARM64 Steam installs the Android build of VRChat

On ARM64 Steam, VRChat installs the Android build by default (`VRChat.apk`, run by Valve's "Lepton"
layer). Forcing the compatibility tool to Proton selects the Windows depot that contains the EAC Linux
client (`external/steamac-lite/docs/eac-how-it-works.md`). **[R]** Our Steam integration has to set
the compatibility tool for app 438100 (VRChat) explicitly.

## 3. Decision and plan

| Use | Path | Why |
|---|---|---|
| **VRChat (EAC)** | **X: x86-64 Proton under FEX** | The only path on which genuine EAC is reported to load |
| D3D11 test programs, development, profiling baselines | E: ARM64EC Proton (and X for parity) | Native Wine and DXMT, faster iteration, isolates FEX costs |
| Future VRChat path | E | When Epic ships aarch64 Linux EAC modules, or EAC otherwise supports ARM64EC Proton |

Consequences for our components:

1. The guest remoting client (`winemetal.so`) is built for **x86_64-linux-gnu** (Path X) and
   **aarch64-linux-gnu** (Path E) from the same source.
2. DXMT PE DLLs are built for **x86-64** (Path X) and **ARM64X** (Path E).
3. Under Path X the client is translated by FEX. Evaluate a FEX host thunk for the client so its
   serialisation runs natively (roadmap M18).
4. FEX: use Steam's FEX compatibility tool where it is sufficient. If EAC still needs fidelity patches
   absent from upstream FEX, carry them as an explicit, reviewed patch set (MIT) pinned to a FEX
   release. Only fixes that make FEX behave like Linux are acceptable. Nothing that alters, hides
   from or short-circuits EAC is.
5. Guest kernel: 4 KiB pages, 48-bit VA, TSO support (see [libkrun assessment §5](libkrun-virtio-gpu.md)).

## 4. Open questions

- Does Steam's own FEX compatibility tool (app 3127680) at its current version still lack the
  fidelity fixes, or has upstream FEX caught up? Re-check against FEX release notes and test in M13.
- Do native ARM64 Linux libraries that Proton loads on the Unix side (audio, networking) matter for
  CPU use under Path X? FEX thunks exist for `libasound` and `libX11`.
- How does EAC's integrity checking interact with FEX's code cache and self-modifying-code handling
  over long sessions? SteamAC reports a DEP check stopping a non-VRChat title once after 20 minutes
  (`external/steamac/manual/status.md:54`). **[R]**
