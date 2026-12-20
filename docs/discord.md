# Discord Rich Presence

Goal: VRChat's own Rich Presence in the Discord app on the Mac, as on Windows. The game talks
to Discord through the Discord Social SDK it ships
(`VRChat_Data/Plugins/x86_64/discord_partner_sdk.dll` **[V]**). VRChat for Mac relays the SDK's
local IPC connection from the VM to Discord, and modifies neither VRChat nor EAC.

**Status (2026-12-19) [V].** On the M1 Max, with Discord running on the Mac, Discord shows
VRChat's status with its details, as on Windows. VRChat (application 1366854478250381462)
started publishing its status after the user linked the VRChat account to a Discord account,
outside the VM. That the link is the condition is an inference **[I]**. Without the link, VRChat
connects, receives READY and subscribes to `ACTIVITY_JOIN`, `ACTIVITY_JOIN_REQUEST` and
`ACTIVITY_INVITE`, but sends no `SET_ACTIVITY`. With the link, it also sends
`SET_SUPPRESS_NOTIFICATIONS` and then `SET_ACTIVITY`.

Without the link, the host proxy shows VRChat as playing in VRChat's place
([Playing status](#playing-status-when-the-game-sets-none), ADR-0036). **[V]** 2026-12-20: with
the VRChat account unlinked from Discord, the project owner saw VRChat as their Discord status
while VRChat ran in the VM.

You need the Discord desktop app running on the Mac. For VRChat's details (world, instance),
the VRChat account must also be linked to Discord. Discord shows a status only while activity
sharing is on (**Settings → Activity Privacy**). When Discord starts after VRChat, the SDK
reconnects on its own schedule **[I]**.

## Path

```
VRChat.exe (Wine, Proton x86-64 under FEX)
  │ \\?\pipe\discord-ipc-0                 the SDK's Windows pipe name [V]
vfm-discord-bridge.exe (same Wine session)  guest/discord/vfm-discord-bridge.c
  │ TCP 127.0.0.1:4120 in the guest
vfm-discord (guest service)                guest/discord/vfm-discord.c
  │ vsock port 4120 → libkrun's Unix socket mapping
vfm-vmm (Mac)                              vmm/src/discord.rs: validates each frame
  │ $TMPDIR/discord-ipc-N (first of 0-9 that accepts)
Discord.app
```

- **The pipe bridge** serves `discord-ipc-0` in the game's Wine prefix and copies bytes in both
  directions. Wine's Winsock at the pinned Proton has no `AF_UNIX` (only its tests mention it;
  `server/sock.c` of Valve Wine 957ac7cf handles none) **[V]**, so the bridge reaches the guest
  over loopback TCP, and the guest service carries the connection over vsock.
- **Session lifetime.** Proton's `steam.exe` waits until every non-system process of the
  prefix has exited (`external/Proton/steam_helper/steam.c:1004`) **[V]**. The bridge makes
  itself a Wine system process with the same call (`NtSetInformationProcess` class 1000,
  `ProcessWineMakeProcessSystem`). Wine returns an event that it signals when shutdown starts,
  after the last user process exits (Valve Wine 957ac7cf `server/process.c:1832`) **[V]**. The
  bridge exits on it, so Steam sees VRChat stop as before. A second bridge in the same session
  exits at once (`FILE_FLAG_FIRST_PIPE_INSTANCE`).
- **Start.** `install-proton-dxmt` points the derived tool's `toolmanifest.vdf` at `vfm-proton`
  instead of `proton`, and writes a new file instead of changing Steam's hard-linked one.
  `vfm-proton` runs Proton with the same arguments. For the game's `waitforexitandrun`, it also
  waits for Proton's `steam.exe` (by process name), then runs the bridge with
  `proton runinprefix start.exe /unix` (`external/Proton/proton:2204`) in the same environment
  and container. Given the bridge's Unix path directly, Proton's `wine` (a 64-bit loader; Proton
  runs 32-bit code through WoW64) ran it from `start.exe /exec` (Valve Wine 957ac7cf
  `dlls/ntdll/unix/loader.c:1985`). That `start.exe` ran as a 32-bit WoW64 process (it mapped
  `wow64cpu.dll`) **[V]**. `/exec` makes it a user process that waits for the bridge
  (`programs/start/start.c:509,662`) **[V]**, so the session never ended and Steam refused to
  start VRChat again (`WaitingPrevProcess`, then `AppError_16`) **[V]**. Stopping that
  `start.exe` ended the session within 3 s **[V]**. Without `/exec` or `/wait`, `start.exe`
  exits once the bridge has started. For guests without this change,
  `scripts/guest-quit-vrchat.sh` (the app's **Clear Cache…**) ends that `start.exe` when the
  session outlives VRChat by 10 s.
  Steam reads the manifest when it starts. The placeholder tool names `vfm-proton` already, and
  `guest-launch-vrchat.sh` runs `install-proton-dxmt` before starting Steam.
- **Off switch.** `vfm-vmm --no-discord` leaves out the host socket, the vsock port and the
  `vfm.discord` kernel parameter. The guest service then does not run, the bridge's connections
  close, and the game behaves as if Discord were not running.

## What the host lets through

The guest is untrusted (`docs/architecture.md` §7). `vmm/src/discord.rs` reads each frame
(opcode and length, then at most 64 KiB of JSON) in full, then forwards a new frame built
from the validated fields:

| Guest frame | Sent to Discord |
|---|---|
| Handshake (first frame, within 10 s) | `v` = 1 and `client_id` (1-20 digits) only |
| `SET_ACTIVITY` | the guest's `activity` (an object or null) and **this VM's host `pid`** |
| `SUBSCRIBE`, `UNSUBSCRIBE` | only `ACTIVITY_JOIN`, `ACTIVITY_SPECTATE`, `ACTIVITY_JOIN_REQUEST`, `ACTIVITY_INVITE` |
| `SEND_ACTIVITY_JOIN_INVITE`, `CLOSE_ACTIVITY_REQUEST` | `user_id` (digits) only |
| `SET_SUPPRESS_NOTIFICATIONS` | `suppress_notifications` (a boolean) and `target_user_id` (digits) only |
| Ping, pong, close | the payload re-encoded as JSON |
| Any other command | not sent; the guest gets an `ERROR` reply (code 4002 or 4004), and the log names the command |

The guest's `pid` names a guest process. Discord would read it as a Mac process, so the host
replaces it with `vfm-vmm`'s own (CLAUDE.md: guest values are never host identifiers). Discord
then clears the status when the VM stops. Frames from Discord go to the guest after a header and
size check. They include the READY event, which carries the user's public Discord profile as
on Windows. At most four game connections are open at once.

VRChat sends `SET_SUPPRESS_NOTIFICATIONS` before its first status, with
`suppress_notifications` false and the user's own Discord ID **[V]**. Discord does not document
the command. It passes because the project owner chose to allow it (2026-12-19), with only those
two fields. The proxy refuses `AUTHORIZE` and `AUTHENTICATE`. These are the steps by which an app gains
OAuth access to the user's account through the Discord client.

## Playing status when the game sets none

When Discord's READY arrives on a game connection, the proxy first sends a `SET_ACTIVITY` of
its own on that connection, under the game's application ID from the handshake, and only then
passes READY to the game:

```json
{"cmd": "SET_ACTIVITY", "nonce": "vfm-presence-N",
 "args": {"pid": <vfm-vmm>, "activity": {"timestamps": {"start": <first connection, ms>}}}}
```

Discord fills in the application's name and icon. For VRChat's application it replied with
`name` "VRChat" and `type` 0 (Playing) **[V]** (2026-12-19, a direct test against Discord on the
Mac), so the status reads "Playing VRChat" with the elapsed time. The proxy keeps Discord's
replies to its own nonces; the game never sees them.

- Because the proxy's status goes out before the game sees READY, a `SET_ACTIVITY` from the game
  on the same connection always comes after it and replaces it.
- An application has at most one such status. VRChat connected twice in one session **[V]**
  (whether both stay open is not known); while one connection has the status, the other gets
  none. When the game sets (or clears) its own status on another connection, the proxy
  first clears its status (`SET_ACTIVITY` without `activity`) on the connection that has it.
  After the game has set its own status, the proxy adds none while that connection is open.
- The start time is when the application's first open connection came, which is close to when
  the game started **[I]**.
- Nothing comes from the guest but the application ID, which the handshake already validates.
  `--no-discord` turns this off with the rest.

## Logs

`app-vm.log` (or `build/logs/vm-desktop.log` in development) has one line per game connection,
`vfm-discord: relaying a game connection to Discord (application …)`, and a line for each refused
command or Discord error (`Discord refused the playing status …` for the proxy's own). With
`VFM_DISCORD_TRACE=1` in `vfm-vmm`'s environment, it also logs the command and event names of
every frame, never their contents:

```sh
VFM_DISCORD_TRACE=1 scripts/vm-restart.sh
```

## Install into an existing development guest

```sh
scripts/build-vmm.sh
scripts/guest-install-dev.sh      # builds guest/discord when needed, installs it
scripts/vm-restart.sh             # Steam reads the new tool manifest when it starts
```

`guest/discord/build.sh` builds `build/guest/vfm-discord` (aarch64) and
`build/guest/vfm-discord-bridge.exe` (x86-64 PE, UCRT) in a Fedora container. Images built by
`scripts/build-rootfs.sh` carry both, and `update-system` installs them on existing disks.
