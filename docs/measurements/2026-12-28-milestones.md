<!-- SPDX-License-Identifier: MIT -->
# M12 to M15 checked against their criteria

2026-12-28, for the [roadmap](../roadmap.md). Most of the evidence was already in other documents. Only the
clean quit was looked at for this review. All of it is from one Mac: M1 Max, 64 GB, macOS 26.6.

| Criterion | Evidence |
|---|---|
| **M12** Steam signs in | **[V]** A new default disk opened Steam Sign-In and continued to the game ([real app on a fresh disk](2026-12-19-startup-window-placement.md#real-app-on-a-fresh-disk)). The window is the app's own and passes the sign-in to Steam's (ADR-0021), instead of Steam's window over VNC |
| Installs and updates a D3D11 title | **[V]** Proton, FEX, the runtime and VRChat on an empty disk ([first run](2026-12-15-first-run-tool.md)) |
| No new sign-in after a reboot | **[V]** [M11 and M12](2026-12-13-m11-m18.md#m11-and-m12) |
| No credentials outside Steam's files | **[V]** by design: the launcher sends them to Steam and does not save them (ADR-0021) |
| **M13** Windows depot through Steam | **[V]** Depot 438101 with an x86-64 `VRChat.exe` ([first run](2026-12-15-first-run-tool.md)) |
| EAC logs `successfully loaded in-game` | **[V]** `301` with the genuine, unmodified module ([EAC](../research/steam-arm64.md#vrchat-with-genuine-eac-second-run-with-the-fidelity-fex-2026-12-11)) |
| Log in and join a world, with audio | **[V]** Home world at 59.9 fps ([M10 to M13](2026-12-12-m10-m13.md)), with sound ([five minutes](2026-12-13-m11-m18.md#m13-and-m18)) |
| **M14** Semantics, throughput and latency on both file systems | **[V]** [Table](2026-12-13-m11-m18.md#m14). The default APFS volume fails case distinction, so Steam stays on ext4 and only the screenshots folder is shared |
| TRIM shrinks `system.img` | **[V]** From 62,950,928 to 42,882,116 KiB ([M14](2026-12-13-m11-m18.md#m14)) |
| **M15** One app for everything from hardware detection to settings | **[V]** Released since v0.1.0 ([release](2026-12-17-release-v0.1.0.md)). The microphone works through the app ([echo](2026-12-23-aec3.md), [quality](2026-12-27-microphone-quality.md)) |
| A clean quit leaves no processes or mapped resources | **[V]** Below |

## Clean quit

**[V]** At the end of the session of 2026-12-28, `app-vm.log` has the GPU contexts destroyed, then
`unmapped 4.2 MB of blob memory; 0.0 MB mapped`, and at 03:27:16 the guest's `The system will power off now!`.
Afterwards `ps` listed no `VRChat`, `VRChatForMac` or `vfm-vmm` process. An earlier quit shut the VM down in
10 s ([Clear Cache](2026-12-19-clear-cache-restart.md)).

## Still open

- **M11:** ARM64EC Proton and the Unity-built scene.
- **M16:** Steam and VRChat on the Buildroot image.
- **M17:** any Mac other than the M1 Max.
- **M18:** its criterion is before and after numbers for each change, which exist for the changes so far. The FEX
  host thunk, the shader cache warm-up and long sessions in heavy worlds are not measured.

**[V]** The camera is not part of M15 and not in the releases: `scripts/build-rootfs.sh` does not put `vfm-camera`,
the v4l2loopback module or the changed `qcap.dll` in the image. Only `scripts/guest-install-camera.sh` installs them.
