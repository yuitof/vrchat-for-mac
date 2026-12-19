<!-- SPDX-License-Identifier: MIT -->
# Steam session end with the Discord bridge

**[V]** On the M1 Max running macOS 26.6, the development VM ran the Steam Windows build of
VRChat with Proton `experimental-11.0-20261209`. `vfm-proton` started the Discord bridge with
`proton runinprefix <Unix path of vfm-discord-bridge.exe>`. After VRChat.exe exited, Steam's
`reaper SteamLaunch AppId=438100` stayed for more than 10 minutes in two runs. A relaunch could
not start the game while it stayed.

**[V]** The leftover Windows processes were Wine's system processes and the bridge. The bridge's
parent was a `start.exe` that mapped `wow64cpu.dll`, so it ran as a 32-bit WoW64 process.
Proton's `files/bin/wine` is an x86-64 executable. Stopping that `start.exe` ended the
session within 3 s, in both runs.

**[V]** With `vfm-proton` running `proton runinprefix start.exe /unix <bridge>`, the game's
session had one bridge process and no `start.exe`. VRChat connected to `discord-ipc-0`, and
`vfm-discord` logged relayed game connections. Two quits were run with `xdotool windowquit` on
VRChat's window:

| Run | VRChat.exe exit after quit | Session end after VRChat.exe exit | Leftover processes |
|---|---:|---:|---:|
| 1 | not recorded | not recorded (under 3 min) | 0 |
| 2 | 9.3 s | 1.3 s | 0 |

**[V]** A launch right after run 1 reached a world in 51 s.

[Session lifetime](../discord.md) · [vfm-proton](../../guest/rootfs/overlay/usr/libexec/vfm/vfm-proton)
