# Builds without compiling LLVM (ADR-0030), 2026-12-17

M1 Max, macOS 26.6, Docker Desktop (containerd), Xcode 26.2. Linux containers run natively as
linux/arm64. The network inspects TLS (Cloudflare Gateway), so the container runs used local
test images that add that CA to `fedora:45` and `ubuntu:24.04`; nothing else differs.

| Step | Time | Result |
|---|---|---|
| `scripts/build-metal-shaders.sh` | seconds | `dxmt_command.h` byte-identical to meson's; the three AIR headers differ from meson's only in the recorded source path |
| `scripts/build-dxmt-host.sh` (no LLVM) | 5 s (fresh build directory) | `winemetal_noairconv.dylib` 166,600 bytes, same size, exports and `otool -L` as the LLVM build |
| `scripts/build-wine-pieces.sh` + `scripts/build-dxmt-pe.sh` | 4 min 44 s (Wine pieces included) | — |
| `scripts/build-dxmt-pe.sh` again (UCRT toolchain, fresh meson directory) | 1 min 57 s | 4 DLLs, see below |
| `guest/airconv-helper/build.sh` (Ubuntu `llvm-15-dev`) | 2 min 31 s | static aarch64 `vfm-airconv` |
| `guest/airconv-helper/build.sh --macos` (adds `build-dxmt-host.sh --full`) | 2 min 40 s | official LLVM extracted to 251 MB; native DXMT and the macOS helper link |

DXMT DLLs, Homebrew mingw-w64 on macOS (before) vs Fedora 45 `ucrt64-gcc` (after), stripped:

| DLL | Before | After | Imports | Exports |
|---|---|---|---|---|
| d3d11.dll | 3,796,992 | 3,801,088 | same | same (5) |
| dxgi.dll | 1,417,216 | 1,425,408 | same | same (6) |
| d3d10core.dll | 1,114,112 | 1,118,208 | same | same (3) |
| winemetal.dll | 57,344 | 57,344 | `api-ms-win-crt-private-l1-1-0.dll` no longer imported | same (146) |

Fedora's default `mingw64-gcc` imported `msvcrt.dll` instead of the UCRT modules, so the build
uses the UCRT toolchain.

`vfm-airconv`: the Fedora build (LLVM compiled from source) and the Ubuntu build compiled the five
DXBC samples in `build/d3d11-samples/` (`cs_main`, `ps_color`, `ps_tex`, `vs_rect`, `vs_tri`)
through the helper protocol (`gpu/client/vfmg_airconv.h`) to byte-identical AIR.

## VRChat with the new guest files

The default instance's disk had exactly the previous builds (same SHA-256 for the four DLLs,
`vfm-airconv` and `winemetal.so`). Only the four DLLs and `vfm-airconv` were replaced (backup in
the guest at `/usr/share/vfm/dxmt.before-adr0030`), then `install-proton-dxmt` refreshed the
compatibility tool. The installed launcher started VRChat into the home world. VRChat's log showed
the same kinds of errors as before (API 401/404, an Udon exception in the world, missing UI atlas)
and none about graphics. With `VFMG_STATS=1`, the executor reported 58.2-59.8 fps over 30 s in the
home world (about 593 calls and 14 synchronous calls per frame, 1.21 GB GPU memory).
