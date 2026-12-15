# First run with proton-dxmt registered before Steam starts

Disposable guest `Instances/firstrun` (fresh `build-rootfs.sh` image, no Steam), booted with
`scripts/vm-restart.sh --cmdline vfm.launcher` and driven by `scripts/guest-launch-vrchat.sh
--progress`. The account owner signed in once through the guest desktop with **Remember me**
off and accepted a pending VRChat Terms of Service document. The live instance was not used.

## Results (2026-12-15) [V]

- Before Steam's first process, `install-proton-dxmt` registered the placeholder and the launch
  script mapped app 438100 to it. Steam's `compat_log.txt` at its first start reported
  `Registering tool proton-dxmt`, `Mapping AppID 438100 to tool "proton-dxmt"` and
  `Loaded manifest for tool proton-dxmt`.
- **First order tried (game install, then tools): Steam crashed.** When the launcher requested
  VRChat's install, Steam logged `438100 missing required app 4183110` and the same for app
  3127680, then aborted with `free(): chunks in smallbin corrupted`. The sign-in was lost.
  An earlier test with VRChat mapped to the uninstalled `proton_experimental` installed
  without a crash ([m11-m18](2026-12-13-m11-m18.md#installing-vrchat-through-steam-2026-12-15)).
- **Current order (tools, then game): no crash.** Steam installed Proton Experimental
  (`1796831738 experimental-11.0-20261209-x86_64`), FEX (3127680) and Steam Linux Runtime 4
  (4183110). The script filled `proton-dxmt` from Proton Experimental, including the Wine
  audio modules whose stamp matched, and installed `eac-2611.1` FEX. Steam then installed
  VRChat build 27327856 with Windows depot 438101 and an x86-64 `VRChat.exe`.
- The game started from the same Steam process: Steam ran it through FEX, SLR4 and
  `proton-dxmt` (`Command prefix for tool 0`). VRChat reported `Graphics Device Name: Apple M1 Max`
  and entered `VRChat Home` 6 minutes after the sign-in. The connection log shows one logon for
  that process, and no restart happened between sign-in and the world.
- Steam keeps the display name it read at startup until it restarts. During this test the
  placeholder was named `…(vfm-gpu, pending)`; it is now `Proton Experimental + DXMT (vfm-gpu)`.

## Test harness note

The first game start failed with `vfmg: the GPU executor on the host is gone`. The executor
crashed in `MTLCreateSystemDefaultDevice`. The VMM had been started through a symlinked `build/`
directory in a git worktree. The executor's sandbox allows only its canonical directory, so the
executor could not read its own path. With a real `build/bin` directory, the same Steam
session started the game again and reached the world. The project's checkout layout does not
use such a symlink.
