<!-- SPDX-License-Identifier: MIT -->
# A Windows camera of our own instead of a patched capture filter, 2026-12-29

Wine's capture filter offers RGB24 only, and its Smart Tee cannot connect a preview as RGB32, which VRChat needs. Until now a patched
`qcap.dll` does that (ADR-0066). `vfm-webcam.dll` (`guest/camera/`) is a DirectShow camera with a preview pin of its own. Wine uses the
Smart Tee only for cameras without one (`dlls/qcap/capturegraph.c`, `match_smart_tee_pin`, Valve's `experimental_11.0`) **[V]**, so
nothing in Wine has to change.

How the parts work together is in [camera](../camera.md), and the decision is ADR-0082.

## In test programs

M1 Max, a copy of a disk without Steam running, Proton `experimental-11.0-20261221` with Valve's `qcap.dll`. `tools/camera-probe` opened the preview
as RGB32 through the capture graph, in the Steam Linux Runtime 4 container:

- **[V]** With made-up pictures at 15 fps: 75 in 5 s, 74 of them new, and the same after a stop and a new start. Stopping took 20-30 ms, and
  no reference was left.
- **[V]** With the VMM's test pattern through `vfm-camera`, in a copy of the game's prefix, registered with the command that `vfm-proton` uses: 86-90 pictures in 6 s in each
  of four runs with two cameras. The pattern changes 3 times per second, and all its changes arrived. The registration took 5 s.
- **[V]** After a start of the VM without cameras, the registration removed them from the registry.
- **[V]** The same with a kernel without module support, on which no service failed.

## In VRChat

The owner's disk, VRChat from Steam with Easy Anti-Cheat, home world, the FaceTime HD Camera at Low. The saved webcam and Selfie Expression were found by VRChat at its start.

- **[V]** Easy Anti-Cheat's session began, and VRChat loaded `vfm-webcam.dll`. In sessions of 3 and 17 minutes nothing in VRChat's log pointed to a refusal.
- **[V]** 1,296 kB per second arrived, which is 240 × 180 at 10 pictures per second. One of eight samples had half of that, while the Mac built a kernel and ran a second VM.
- **[V]** The pictures were stopped for 12 s. Nine or ten of the game's threads, together about one core, did nearly nothing in that time and went on when the pictures
  came back. VRChat had loaded `mediapipe_c.dll`. **[I]** They are its face tracking.
- **[V]** "vfm-camera: Invalid argument" in the VMM's log comes from a program that opens a camera and closes it at once, as VRChat does first. It has no effect.

## Not tried

**[U]** The avatar's face was not looked at. Hours of use, choosing another camera in VRChat's menu, the iPhone's cameras, unplugging a camera, a change of
quality during use, a new prefix, a whole system image from `scripts/build-rootfs.sh`, and VRChat on the kernel without modules.
