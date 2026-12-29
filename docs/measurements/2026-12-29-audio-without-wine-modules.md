<!-- SPDX-License-Identifier: MIT -->
# Audio without our Wine modules, 2026-12-29

Can VRChat have microphones without "Monitor of …" while Wine's files stay Valve's? Two ways were tried against Valve's modules
and ours (ADR-0067). M1 Max, a copy of a disk in a VM of 3 vCPUs and 6 GB without Steam running, Proton `experimental-11.0-20261221`. The
program was started as Steam starts a game: FEX, the Steam Linux Runtime 4 container, `proton runinprefix`. Another VM
with the app was in use on the same Mac, and was restarted once meanwhile, so the load was not the same in all rounds.

- **ALSA**: Wine's own ALSA driver, chosen with `HKCU\Software\Wine\Drivers`, `Audio`=`alsa`. Proton has it, and the runtime has ALSA's
  PulseAudio plugin.
- **Filter**: Valve's modules, connected through `vfm-pulse-filter`, a program in the guest that leaves monitors out of the
  sound server's list of sources (branch `experiment/pulse-filter`).

## Devices

| | Valve | Ours | ALSA | Filter |
|---|---|---|---|---|
| Microphones on this Mac | 8, of which 3 monitors | 5 | 1, "In: default" | 5 |
| Names of the Mac's devices | yes | yes | only with a list, see below | yes |
| A device connected later | no | yes | no | no |

**[V]** ALSA also lists microphones by name. `~/.asoundrc` needs a PCM of type `pulse` for each, and
`HKCU\Software\Wine\Drivers\winealsa.drv`, `ALSAInputDevices` (REG_MULTI_SZ) their names. They appear as "In: MacBook Pro Microphone". A
name whose device is not connected is listed too, so the list has to be written at each start of the game.

The last row does not matter to VRChat's microphones, because VRChat reads its list once ([audio](../audio.md)).

## Sound

`tools/audio-probe` played a 440 Hz tone for 30 s into an output that is looped back to an input in the guest, and recorded it. Three
rounds for each, in turns. Silence is what the recording lacked in the 29 s of a round.

| | Valve | Ours | ALSA | Filter |
|---|---|---|---|---|
| **Two busy programs** (3 vCPUs): silence, ms | 89, 73, 0 | 115, 0, 0 | 0, 0, 64 | 0, 0, 32 |
| **Four busy programs**: silence, ms | 74, 178, 160 | 95, 205, 33 | 235, 149, 192 | 423, 200, 197 |
| Delay from writing to reading, both loads, ms | 58-80 | 69-107 | 81-101 | 60-81 |
| Recording woke up over 30 ms late, times a round | 0-3 | 0-4 | 59-119 | 0-14 |

- **[V]** With two busy programs all four are alike. The rounds of one way differ as much as the ways do.
- **[I]** With four, the filter and ALSA may lose a little more. Three rounds are too few to be sure.
- **[V]** With ALSA, recorded sound comes in larger lumps: about 1,770 wake-ups in 30 s instead of 2,950. None of it was lost by that.

## In VRChat, with the filter

The filter was installed on the owner's disk (this branch), with Valve's modules, and VRChat stood in its home world for about 15 minutes a session.
In the control, the game was connected to the sound server directly.

| | Filter, disturbed | Control, disturbed at its start | Filter, quiet Mac |
|---|---|---|---|
| Microphones in VRChat's log | 5 | 8, of which 3 monitors | not read |
| The Mac's playback ran dry | 7 times | 2 times | 0 |
| Late cycles of VRChat's playback / recording (`pw-top`) | 4 / 8 | 0 / 0 | 0 / 0 |

- **[V]** Builds and a GPU test ran on the Mac at 14:35-14:50 UTC, which was the second part of the first session and the first five minutes of
  the control. In the first session the microphone's node, which is before the filter, had late cycles as well. **[I]** So the builds caused
  most of them.
- **[V]** `tools/audio-probe/same-sound.py` recorded the game's sound directly and through the filter at once. In 630 s of each filter session
  every sample was the same.
- **[V]** The same with the Mac's microphone while the Mac spoke: seven recordings of 25 s were the same. The first one, of 40 s,
  differed once, by about 20 ms of silence. The recorder may have caused it.
- **[V]** The filter took 0.8 % of a CPU.

## Not tried

**[U]** VRChat with ALSA, a busy world, how others hear the voice, unplugging a device in use, and hours of use. The filter also hides monitors from a program that records what
an output plays (WASAPI loopback).
