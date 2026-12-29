<!-- SPDX-License-Identifier: MIT -->
# A Windows camera of our own instead of a patched capture filter, 2026-12-29

Wine's capture filter offers RGB24 only, and its Smart Tee cannot connect a preview as RGB32, which VRChat needs. Until now a patched
`qcap.dll` does that (ADR-0066). `guest/windows-camera/vfm-webcam.dll` is a DirectShow camera with a preview pin of its own. Wine uses the
Smart Tee only for cameras without one (`dlls/qcap/capturegraph.c`, `match_smart_tee_pin`, Valve's `experimental_11.0`) **[V]**, so
nothing in Wine has to change.

- It is registered in the prefix like any Windows camera: `regsvr32`, and an instance for each camera in the category of video inputs, with
  the name and the value `VfmPort`.
- While a program streams, it is connected to that port on 127.0.0.1 and reads the pictures of the VMM's camera channel ([camera](../camera.md)).
  The guest needs no v4l2loopback driver for it.

## Results

M1 Max, a copy of a disk without Steam running, Proton `experimental-11.0-20261221` with Valve's `qcap.dll`. `tools/camera-probe` opened the preview
as RGB32 through the capture graph, in the Steam Linux Runtime 4 container:

- **[V]** With made-up pictures at 15 fps: 75 in 5 s, 74 of them new, and the same after a stop and a new start. Stopping took 20-30 ms, and
  no reference was left.
- **[V]** With the VMM's test pattern through `tools/camera-probe/relay.py`: 93 and 95 pictures in 6 s, and the VMM's camera was open only
  while the program streamed. The VMM was a build from before ADR-0066's capture. The channel is the same.

## Not tried

- **[U]** VRChat, and whether Easy Anti-Cheat accepts the DLL in the game's process. Our `qcap.dll` and DXMT's DLLs are not Valve's either and load
  there, but in the places of Wine's own.
- **[U]** The Mac's real cameras, a change of quality during use, and two programs with one camera.
- Missing for real use: the relay as a program of the guest, and the registration when the game starts.
