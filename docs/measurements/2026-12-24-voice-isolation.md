<!-- SPDX-License-Identifier: MIT -->
# Voice isolation, noise gate and gain for the microphone

M1 Max, macOS 26.6, 2026-12-24 (ADR-0050). All voices are macOS's `say` and all noise is generated.
They went through files, a loopback device and, in the last two sections, a room with the built-in
microphone and the VM. **Not yet tested:** a person at the microphone, and VRChat.

## Scenes

The voice is `say -v Daniel` at −23 dBFS RMS. A second talker, `say -v Karen`, stands in for other
people: "across the room" adds 0.4 s of synthetic reverberation and a 5 kHz low-pass, "close by"
is the dry voice. The fan is 1/f noise; the keyboard is seven short noise bursts a second. Each
scene has 8 s of voice, 8 s of background and 8 s of both.

"Alone" is the change in level. "While talking" is an estimate of how much of the background is
left under the voice, from a least-squares fit of the output to the two sources in each
frequency band.

## Isolation alone

**[V]** `AUSoundIsolation`, standard voice model, next to RNNoise
([VRChat's current suppressor](https://ask.vrchat.com/t/developer-update-21-may-2026/48458) **[R]**;
its version and settings there are unknown):

| Background              | Alone: Apple | Alone: RNNoise 0.1.1 / 0.2 | While talking: Apple | While talking: RNNoise |
| ----------------------- | ------------ | -------------------------- | -------------------- | ---------------------- |
| fan, −40 dBFS           | −45 dB       | −54 / −61 dB               | −8 dB                | −5 / −7 dB             |
| keyboard, −40 dBFS      | −66 dB       | −7 / −23 dB                | −13 dB               | −4 / −7 dB             |
| across the room, −38    | −5 dB        | 0 / 0 dB                   | −9 dB                | −1 / 0 dB              |
| across the room, −31    | −5 dB        | 0 / 0 dB                   | −14 dB               | −1 / 0 dB              |
| close by, −38 dBFS      | −1 dB        | 0 / 0 dB                   | −6 dB                | 0 / 0 dB               |
| close by, −23 dBFS      | −1 dB        | 0 / 0 dB                   | −8 dB                | 0 / 0 dB               |

The voice alone lost 0.7 dB. The unit reports 56.4 ms of latency and took 1.1 % of a core and
17 MiB. The "high quality" model (macOS 15) has 92.5 ms and took 4 dB rather than 5 dB off the
person across the room.

The model keeps any voice, not one person's. It weakens reverberant ones.

## The gate

**[V]** `AUDynamicsProcessor`'s expander opens at once, with 5.3 ms of look-ahead, and closes over
about 100 ms. Its attack and release parameters changed neither. With its threshold at the gate's
level it cut speech: share of 10 ms speech frames (within 40 dB of the loudest) lowered by more
than 10 dB, after isolation:

| Gate level | Threshold at the level, no hold | With a 200 ms hold |
| ---------- | ------------------------------- | ------------------ |
| −50 dBFS   | 1 %                             | 0 %                |
| −40 dBFS   | 3 %                             | 0 %                |
| −34 dBFS   | 10 %                            | 0 %                |
| −28 dBFS   | 20 %                            | 1 %                |

The implementation decides from each period's RMS level, holds for 200 ms, and moves the
threshold between 0 and −120 dB. The first 20 ms of words lost nothing at any level up to −24 dBFS.

## The whole chain

**[V]** `voice::tests::process_a_recording` (release build) on the same scenes. Background alone:

| Background           | Isolation | and gate at −50 | at −34  | at −28  |
| -------------------- | --------- | --------------- | ------- | ------- |
| fan                  | −85 dBFS  | silent          | silent  | silent  |
| keyboard             | −106 dBFS | silent          | silent  | silent  |
| across the room, −38 | −43 dBFS  | −43 dBFS        | silent  | silent  |
| across the room, −31 | −36 dBFS  | −36 dBFS        | −37 dBFS | silent |
| close by, −38 dBFS   | −39 dBFS  | −39 dBFS        | silent  | silent  |
| close by, −23 dBFS   | −24 dBFS  | −24 dBFS        | −24 dBFS | −24 dBFS |

A gate removes other people only when it sits between their level and the player's. Someone as
loud as the player stays. While the player talks the gate is open, and only the isolation works.

30 s of audio took 0.41–0.44 s; the slowest 10 ms period took 1.9 ms. The delay is 56.4 ms for
isolation, 5.3 ms for the gate and 2 ms for the gain, only for the steps that are on.

**[V]** `AUPeakLimiter`'s pre-gain raised the voice by 6.0 dB for +6 dB, and by 10.8 and 12.8 dB
for +12 and +20 dB, where its peaks reached full scale. No sample exceeded it.

**[V]** After `AudioUnitReset`, `AUSoundIsolation` still returned about 25 ms of the audio from
before the reset, near its full level. A step that is turned on again is therefore kept silent for its own
delay instead (`a_step_turned_on_again_does_not_replay_old_audio`).

## Through Core Audio

**[V]** `bridge::tests::audio_settings_apply_while_playing_and_recording` played noise into a loopback
device (Microsoft Teams Audio) and recorded it over the bridge's socket, as the guest does, while
the settings file changed:

| Settings              | Recorded level |
| --------------------- | -------------- |
| all off               | −28.5 dBFS     |
| isolation             | −98.3 dBFS     |
| gate at −20 dBFS      | silent         |
| gain +6 dB            | −22.6 dBFS     |
| game volume −12 dB    | −40.5 dBFS     |
| malformed file        | unchanged      |

## Through a room and the built-in microphone

**[V]** Another process (`afplay`) played the voice, noise and the second talker, 15 dB quieter, on the
MacBook's speakers at 70 % volume, which the echo canceller does not know about.
`tests::record_the_microphone` recorded the built-in microphone through the input queue, taking
audio at the guest's pace. All sources are at the same place, so this does not show the effect of
distance. Levels in dBFS, without the first 0.8 s and last 0.3 s of each scene:

| Settings                  | Room | Voice | Fan        | Keyboard   | Other voice | Voice and fan |
| ------------------------- | ---- | ----- | ---------- | ---------- | ----------- | ------------- |
| all off                   | −60  | −18.3 | −30        | −29        | −32         | −18.0         |
| isolation                 | −98  | −20.1 | −63        | −81        | −33         | −19.5         |
| and gate at −50 (3 runs)  | silent, one run −61 | −20.0 | −61 to −66 | −43 to −53 | −33 to −34 | −19.8 |
| and gate at −40           | silent | −19.8 | silent   | silent     | −34         | −19.7         |
| and gate at −27           | silent | −19.8 | silent   | silent     | −41, mostly silent | −19.8  |
| gate at −50, gain +10 dB  | silent | −11.4 | −54      | silent     | −24         | −10.9         |

A few keystrokes passed isolation as short bursts of up to −22 dBFS, above any usable gate level.
Most did not. With everything off the queue padded ten 10 ms periods in 42 s, start-up included,
so gaps of that kind do not come from the processing.

## Recorded inside the VM

**[V]** A throwaway VM (4 GiB, no GPU, echo cancellation off) ran the merged `vfm-vmm`. The guest
played the same scenes with `paplay` into a silent loopback device on the Mac and recorded them from it
with `parec`, while the settings file changed between plays. Levels in dBFS in the guest's recording,
with the same cuts as above:

| Settings                       | Silence | Voice | Fan    | Keyboard | Other voice | Voice and fan |
| ------------------------------ | ------- | ----- | ------ | -------- | ----------- | ------------- |
| all off                        | silent  | −17   | −30    | −34      | −33         | −16           |
| isolation, gate at −40         | silent  | −17   | silent | silent   | −33         | −19           |
| isolation, gate at −50         | silent  | −17   | −67    | silent   | −33         | −19           |
| all off, game volume −12 dB    | silent  | −29   | −42    | −46      | −45         | −29           |
| isolation, gate at −50, gain +10 dB | silent | −11 | −58   | silent   | −23         | −12           |

The volume lowered every scene by 12 to 13 dB. The gain raised the quieter voice by the full 10 dB and
the louder one by 6 dB, where its limiter held the peaks. The loopback ran dry once in 25 s, which the VMM
logged as the guest being late.

While the Mac's screen was locked, new recordings did not start, in the guest or on the host: the
input queue hung in `AudioQueueStart`. They worked again after the Mac was unlocked. Playback was not affected.
That the lock is the cause is inferred from this **[I]**.
