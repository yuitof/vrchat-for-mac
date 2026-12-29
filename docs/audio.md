# Audio forwarding

The Mac VM launcher lists available Core Audio inputs and outputs, using each device's UID to keep
its guest identifier stable across reconnection. A duplex device appears in both lists. Separate
Mac System Default endpoints follow macOS input and output selection.

The guest runs PipeWire, WirePlumber and a PulseAudio-compatible server. The VFM client publishes an
Audio/Sink or Audio/Source per Mac endpoint. A stream is opened when the PipeWire endpoint starts
processing audio. An inactive input does not open a Core Audio capture queue. macOS may request
microphone permission for the app that starts the VM.

The Valve Wine snapshot at `957ac7cf` enumerates the PulseAudio devices during startup and keeps the
results in memory **[V]**. The local [Wine patch](../patches/wine/0001-vfm-audio-hotplug.patch) refreshes
the inventory and reports endpoint state changes to Windows applications. It also leaves the monitors of
the outputs out of the microphones; Valve's modules list them as "Monitor of …". The two built modules
are installed into the derived Proton tool for every build of the series `experimental-11.0` (ADR-0067). The
original Steam tool stays on Valve's modules.

VRChat itself reads its microphone list once, so a microphone connected later is not in it until
VRChat starts again. That is [VRChat's own bug](https://feedback.vrchat.com/bug-reports/p/9a833b), still "tracked"
on 2026-12-29 **[R]**. Mac System Default follows macOS without it.

## VM boundary

libkrun maps host Unix socket connections through a guest-to-host vsock port 4108. The mapping is
created without TSI hijacking. Its host path is chosen by the launcher in a mode-0700 directory.
See `external/libkrun/src/libkrun/src/api/device_builders.rs:1544` and
`external/libkrun/src/devices/src/virtio/vsock/muxer.rs:1049` at the pinned commit **[V]**.

Each connection begins with ASCII `VFA`, a version byte (1), an operation byte and an eight-byte
little-endian endpoint ID. The operations are playback (0), capture (1), and inventory (2).
Inventory requires ID 0 and receives ordered snapshots. Each snapshot has a one-byte count followed
by up to 128 records with an eight-byte ID, one-byte direction and 128-byte NUL-padded UTF-8 name.
ID 0 is reserved for the current Mac default in the requested direction. The launcher matches the
ID and direction against its current Core Audio inventory before opening any queue.

Playback sends 480 frames of 48 kHz stereo signed 16-bit little-endian PCM, then waits for a
one-byte acknowledgment. Capture sends a one-byte credit and receives 480 frames of mono PCM in
the same format. The host bounds connections, sockets time out, and both ends keep short sample
rings. On removal or a default-route change the service closes the old stream. The guest removes
the corresponding PipeWire endpoint or reconnects the default endpoint as appropriate.
The host sets accepted sockets to blocking mode and then applies I/O timeouts. On macOS an
accepted socket can inherit the listener's nonblocking mode, which let the host close an otherwise
valid connection if the first guest request or PCM period had yet to arrive **[V]**.

## Scheduling and underruns

The emulated game keeps the guest's vCPUs busy, so the audio path needs priority. The audio
service sets `LimitRTPRIO=60` and `LimitNICE=-11`. PipeWire's module-rt then puts the data
loops at SCHED_FIFO and the main threads at nice -11. vfm-audio runs its main loop, where its
streams are processed, at SCHED_FIFO 55. `/etc/security/limits.d/90-vfm-nice.conf` lets
wineserver turn the game's Windows thread priorities into nice values in [-11, 11]. Its
TIME_CRITICAL audio thread otherwise waits for a CPU longer than it runs. vCPU threads and the
host's audio connection threads run at user-interactive QoS.

## Pace and buffering (ADR-0039)

Each Mac output in the guest drives its own graph. Its timer starts one cycle per quantum and,
while the Mac is connected, runs up to 5 % slower or faster to keep about one period queued in
vfm-audio. The Mac acknowledges a period only when its playback ring has room, so the graph follows
the pace at which the Mac plays, including a device clock that drifts from the guest's. After the
VM was held up, the timer skips the missed cycles rather than running them back to back.
Without a connection it runs at the guest clock.

The graph runs at 1024 frames (`/etc/pipewire/pipewire.conf.d/90-vfm-quantum.conf`). Each cycle
wakes several processes, and in the VM those wake-ups are late by more than VRChat's 256-frame
quantum several times every 10 s, which loses that cycle's audio **[V]**.

Host playback keeps an adaptive target of 10–100 ms, starting at 40 ms. Each underrun adds 10 ms.
After a minute, or three minutes after an underrun, in which the ring always held a period more
than Core Audio took, it removes 10 ms. After an underrun, playback stays silent until the ring
reaches the target again, so a late period costs one gap rather than a run of fragments. The
launcher log reports underruns that occur while the guest is still sending (`… ran dry N times in
S s; the guest was late and sent P% of real time; buffer now T ms`) and each reduction (`… kept
up; buffer now T ms`). vfm-audio reports cycles still running when the next was due. See the
[2026-12-19](measurements/2026-12-19-audio-dropouts.md) and
[2026-12-20](measurements/2026-12-20-mac-paced-audio.md) measurements.

The microphone has a reserve too (`audio/src/reserve.rs`, ADR-0061). It fills with 40 ms before the guest
gets the first period, and a request waits up to 60 ms for a late one. Its least in about a second is kept near
one period, or up to four after it ran dry, by repeating or leaving out 5 to 15 ms with a crossfade where the
sound resembles itself. The log reports sound that was late all the same (`… was N ms late, and the guest left out M ms of it`).

## Echo cancellation (ADR-0046)

WebRTC's AEC3 removes the game's sound from the microphone on the host. The first Mac
output queue that opens is the reference: each period it plays, after volume and muting, is passed to
the canceller as Core Audio takes it. The first Mac input queue that opens is cancelled
before its audio reaches the capture ring. Further queues pass through. The canceller
measures the delay between the two itself, so any input and output pair works. Only echo
cancellation and its high-pass filter run, and other apps' audio is untouched. The launcher log names the queues it uses
(`… is the echo reference`, `… is echo-cancelled`). Set `VFM_ECHO_CANCELLATION=0` to turn
it off.

`audio/build.rs` runs `scripts/build-webrtc-apm.sh`, which builds the pinned library and
Abseil with Meson for macOS 15.0 into `build/webrtc-apm/libvfm_aec3.a`. The test
`echo::tests::the_canceller_removes_a_delayed_echo_of_the_reference` checks a synthetic
60 ms echo at half level: after 8 s it is 22.4 dB quieter **[V]**. The ignored test
`tests::the_microphone_queue_hears_less_of_the_speaker` plays noise through the Mac's default
output and compares a cancelled and a raw queue on the default input. Results, including a
run through the VM and VRChat, are in the [2026-12-23 measurement](measurements/2026-12-23-aec3.md).

## Game volume (ADR-0050)

The launcher keeps a volume for the game, from −20 to +20 dB. Nothing in the app changes it any more (ADR-0054, ADR-0059). `audio/src/volume.rs` applies it to every
Mac output queue with a stereo `AUPeakLimiter`, so a boost does not clip and keeps the balance
between the channels. The Mac's output volume and other apps stay as they are. At 0 dB nothing is
processed. The limiter is created at the first other volume, adds 2 ms, and then stays until the
queue closes. The echo canceller's reference is taken after it.

## Voice isolation, gain and noise gate (ADR-0050)

After the echo canceller, each Mac input queue runs up to three of Apple's effect units on the
host (`audio/src/voice.rs`):

| Setting         | Unit                  | Default   | Added delay |
| --------------- | --------------------- | --------- | ----------- |
| Voice isolation | `AUSoundIsolation`    | on        | 56 ms       |
| Gain            | `AUPeakLimiter`       | automatic | 2 ms        |
| Noise gate      | `AUDynamicsProcessor` | −50 dBFS  | 5 ms        |

Isolation removes sound that is not a voice. It keeps any voice and only weakens distant ones,
so the gate is what silences other people: it opens when a 10 ms period, after isolation and gain, is
louder than its level, and closes 200 ms after the last one. Raise the level until people nearby
no longer open it and the player still does. The gate comes after the gain, so its level
is on the same scale as what the automatic gain brings a voice to, and a fixed gain shifts what opens it. The gain's limiter
keeps a loud voice from clipping. It does not change the Mac's input volume.

The launcher writes these settings and the game's volume to a private file, given to the VMM as
`--audio-settings`, and the audio service reads it every 100 ms. Changes apply to devices in use.
The file has five lines: `volume DB`, `echo on|off`, `isolation on|off`, `gate DB|off` and `gain DB|auto`.
The launcher log reports each change.

### Automatic gain (ADR-0055)

By default the gain follows the voice (`audio/src/loudness.rs`). It brings the louder parts of the voice to
−18 dBFS, by −20 to +20 dB:

- Only periods over −70 dBFS before the gain count, or −50 without voice isolation. Between words, and while
  nobody speaks, the gain stays where it is. The gate's level does not matter, so a voice that it silences can still come up and open it.
- The voice's level is an average of about three seconds of speech. Sound more than 10 dB below it, such
  as other people in the room, does not count, but lowers the level by 0.1 dB a second, so that a player who
  moved away from the microphone is heard again after a while.
- The gain rises by up to 3 dB and falls by up to 12 dB in a second of speech.

It cannot tell the player from someone equally loud, and raises all that isolation leaves alike. Without isolation, steady
noise over −50 dBFS turns it up while nobody speaks, and can then open the gate.

## Echo suppression's switch and live levels (ADR-0053)

`echo off` leaves the microphone as it is and gives the canceller no reference. It keeps what it learned,
and works again as soon as it is turned on. `VFM_ECHO_CANCELLATION=0` still removes it for a whole run.

`audio/src/levels.rs` writes levels to a 192-byte file that the launcher creates and names in
`VFM_AUDIO_LEVELS`. All its readers and its writer map it. It holds two meters, first the microphone's and
then the game's, and after them the microphone's spectrum (ADR-0056), but no samples:

| Offset | Type  | Microphone                                                     | Game (from offset 16)  |
| ------ | ----- | -------------------------------------------------------------- | ---------------------- |
| 0      | `f32` | dBFS after isolation and gain, which the gate compares with its level | dBFS from the guest    |
| 4      | `f32` | dBFS after the gate, which the guest gets                      | dBFS after the volume  |
| 8      | `u64` | when they were written, in ns of `CLOCK_UPTIME_RAW`            | the same               |

From offset 32 there are 40 `f32`, the dBFS of bands with the same musical width from 80 Hz to 10 kHz in the
microphone's sound after the gain and before the gate. They are as old as its meter.

A level rises at once and falls by 30 dB a second. Readers ignore a meter that is older than 0.3 s, as it
is while the guest does not record or play.

VRChat has a noise suppressor and an activation threshold of its own. Both still work, after
this processing. Results are in the
[2026-12-24 measurement](measurements/2026-12-24-voice-isolation.md). To try settings on a
recording (mono, signed 16-bit, 48 kHz, no header):

    VFM_VOICE_SETTINGS=file VFM_VOICE_IN=in.pcm VFM_VOICE_OUT=out.pcm \
      cargo test --release -p vfm-audio -- --ignored process_a_recording

`record_the_microphone` records the Mac's default input with such settings instead, for
`VFM_VOICE_SECONDS`.

## Development and verification

Use `scripts/build-vmm.sh`, `scripts/guest-install-dev.sh`, and `scripts/vm-restart.sh` to update
the existing guest. The installer builds the native PipeWire client and the patch for the pinned
Wine audio modules as needed. It installs the PipeWire packages into an existing guest if required.

Run PulseAudio tools in the guest with `PULSE_SERVER=unix:/run/vfm-audio/pulse/native`. Compare
`pactl list short sinks` and `pactl list short sources` before connecting a device, after connecting
it, and after removing it. Then repeat those changes with VRChat running and verify its output and
microphone menus, playback, and capture. The output monitor sources shown by PulseAudio are not
published as microphones by the patched Wine backend.

## Observed on the development VM, 2026-12-14

- **[V]** Built-in, USB and virtual endpoints reached PipeWire and Proton under the same names
  reported by macOS. A Core Audio aggregate device added and removed during a single Windows
  MMDevice probe appeared and disappeared in both Windows endpoint lists. The probe received
  active and unavailable state notifications for both endpoints.
- **[V]** Playback to the explicitly named built-in speaker endpoint activated that Core Audio
  device while the guest stream ran. Core Audio released it after playback ended. Selecting the
  built-in microphone in VRChat opened a recording stream on that exact PipeWire input.
- **[V]** VRChat listed the available microphones at startup in **Audio & Voice → Change Device**.
  A distinct aggregate microphone created after the game entered its home world appeared in
  PipeWire, but the in-game picker kept its startup list even when reopened. This matches a
  [tracked VRChat report for the Unity 6 client on Windows](https://feedback.vrchat.com/bug-reports/p/9a833b)
  **[R]**.
- **[V]** The tested desktop client showed microphone selection and volume controls. No
  playback-device picker was visible in either audio menu or in the settings search. VRChat
  played through the Mac System Default output. Playback devices were available separately to
  Windows MMDevice clients.
- **[V]** After the blocking-socket fix, a connection that waited 350 ms before its header carried
  40 consecutive periods in each direction while the Mac camera was active. The guest's PulseAudio
  microphone delivered nonzero PCM, and the default sink accepted a test tone and exposed its
  signal on the monitor.
