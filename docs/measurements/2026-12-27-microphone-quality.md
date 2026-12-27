<!-- SPDX-License-Identifier: MIT -->
# Microphone quality: gaps, automatic gain and echo suppression

M1 Max, macOS 26.6, 2026-12-27 (ADR-0061). Report: the voice sounds way worse than a QuickTime Player
recording. The settings in use were echo suppression on, isolation off, gate at −70 dBFS and automatic
gain to 0 dBFS. All voices here are macOS's `say`. **Not yet tested:** a person in VRChat.

## Gaps

**[V]** `tests::the_microphone_has_no_gaps` takes the built-in microphone's sound for 60 s as the guest
does, with VRChat running in the VM. Samples at 48 kHz, start-up included:

| | Silence put in | Sound left out |
| --- | --- | --- |
| Before: request waits 12 ms, ring of 3 periods | 4,800 | 2,880 |
| After: `reserve.rs` | 0 | 0 |

A request that came just before a late period got 10 ms of silence. That made the total buffered longer,
until the ring overflowed and 10 ms of the voice was left out. After the first second this was six holes and
six cuts a minute. Nothing reported it. With the reserve, the guest's ring is up to 960 samples short once, before
the first sound. In simulated time, clocks that differ by 300 ppm and periods up to 10 ms late leave no gap
or step in a tone in five minutes.

## Automatic gain

Measured while the target still had a slider. It is now fixed at −18 dBFS (ADR-0055), and the limit for peaks was not kept.

**[V]** `voice::tests::process_a_recording`, gate at −70 dBFS, automatic gain to 0 dBFS. The ratio is the
part of the output that is a fixed filter of the input, to the rest, for 80 Hz to 24 kHz, in the second half:

| Voice (RMS) | Before | Peaks to −1 | Peaks to +2 | Peaks to +5 |
| ----------- | ------ | ----------- | -------------------- | ----------- |
| −33 dBFS    | 21 dB  | 21 dB       | 21 dB                | 21 dB       |
| −23 dBFS    | 8 dB   | 21 dB       | 20 dB                | 15 dB       |
| −15 dBFS    | —      | 27 dB       | 20 dB                | 14 dB       |

With a target of −18 dBFS, it was 28 dB without a limit, for voices at −33 and −23 dBFS. Room noise still comes up with the gain, by up to 20 dB.

## Voice isolation

**[V]** With isolation on and the default target, the same ratio is 17 dB for 1–4 kHz, and about 1 dB for 4–8 kHz and
0 dB above: the model makes the high pitches anew. Unchanged.

## Echo suppression

**[V]** `echo::tests::cancel_a_recording`, voice at −25 dBFS, game music and speech through a synthetic room:

| Echo at the microphone | Level of the voice, 4–8 kHz | 8–16 kHz |
| ---------------------- | --------------------------- | -------- |
| none                   | −0.1 dB                     | 0.0 dB   |
| −48 dBFS               | −0.5 dB                     | −2.7 dB  |
| −36 dBFS               | −1.4 dB                     | −7.2 dB  |

Four other settings of AEC3's suppressor (higher thresholds for high pitches, earlier detection of the voice) brought
back 1 to 2 dB at most, and took 1.2 to 1.6 dB more from 4–8 kHz with the louder echo. AEC3 keeps its defaults. Headphones avoid the loss.

## Not reproduced

`bridge::tests::audio_settings_apply_while_playing_and_recording` records only silence from the Microsoft Teams
loopback device today, with and without these changes. The cause is not known.
