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
the inventory and reports endpoint state changes to Windows applications. The two built modules
are installed into the derived Proton tool when its Valve version matches the build stamp. The
original Steam tool stays on Valve's modules.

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
TIME_CRITICAL audio thread otherwise waits for a CPU longer than it runs.

The guest graph runs at a fixed 1024-frame quantum
(`/etc/pipewire/pipewire.conf.d/90-vfm-quantum.conf`). Its driver is a timer that catches up
after the VM was descheduled on the Mac. PipeWire abandons a cycle that has not finished when the
next one starts (`src/pipewire/impl-node.c:2098-2117` at PipeWire 1.6.12, read from its source) **[V]**, and that audio is
lost. At VRChat's own 256-frame quantum a busy Mac cost several percent of the audio. The guest
client keeps 8 periods so catch-up quanta fit, and host playback keeps 4 periods (40 ms) so a
quantum that arrives late does not run it dry. This adds roughly 35 ms of output latency
**[I]**. vCPU threads and the host's audio connection threads run at user-interactive QoS.

After an underrun, host playback stays silent until its ring is full again. A late period then
costs one gap rather than a run of fragments. The launcher log reports underruns that occur
while the guest is still sending (`… ran dry N times in S s; the guest was late and sent P% of
real time`). See [the 2026-12-19 measurements](measurements/2026-12-19-audio-dropouts.md).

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
