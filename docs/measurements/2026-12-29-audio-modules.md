# Audio modules with the current Proton, 2026-12-29

M1 Max, a copy of the owner's disk without Steam running, Proton `1797844437 experimental-11.0-20261221-x86_64`. A Windows program run with
`proton runinprefix` listed the MMDevice endpoints, played silence and recorded for 4 s each through WASAPI, and then waited for
notifications. Meanwhile the Mac created and removed an aggregate device with the built-in microphone, "Hotplug Test".

| | Valve's modules | Ours |
|---|---|---|
| Outputs | 4 | the same 4 |
| Microphones | 8, of which 3 are "Monitor of …" | 5, no monitors |
| Device created, removed | nothing reported | active, then gone |
| The same device again | not tried | active, then gone |
| Playback in 4 s, with the buffer | 4.18-4.21 s | 4.16-4.21 s |
| Capture in 4 s | 4.01 s, 384 packets with sound | 4.01 s, 382 packets with sound |

- **[V]** The capture row is with isolation, gate, echo suppression and gain off. No packet had a wrong timestamp.
- **[V]** With the version file changed to `experimental-11.0-20270115`, our modules stay. With `experimental-12.0-20270301`,
  all three files are Valve's again.
- **[V]** `dlls/mmdevapi/unixlib.h`, which the two modules share, is the same in 957ac7cf and 99e19772. The patched source equals
  99e19772 with our patch, except for Valve's tests.
- **[U]** VRChat with these modules.
