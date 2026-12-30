# Webcam forwarding

The launcher publishes the Mac camera devices available when the VM starts.
Choose among them in VRChat's webcam picker. The first time VRChat starts reading a camera,
the launcher asks macOS for camera permission. Physical capture starts after approval and
stops when VRChat closes the stream. The Mac needs no other software (ADR-0066).

## The parts in the guest

The system image carries the relay (`vfm-camera`) and a Windows camera (`vfm-webcam.dll`). Nothing in Wine or in the kernel
is changed for them (ADR-0082). Disks from v0.1.5 and earlier lack them and get them with an update of the app. In development,
`scripts/guest-install-camera.sh` installs them in a running guest over SSH.

## Use

In VRChat, go to **Settings → Tracking & IK → Change Webcam Device**, select a camera by its
**Mac:** name, and enable **Selfie Expression**. Grant the launcher camera access when macOS
prompts. To revisit a denial, use **System Settings → Privacy & Security → Camera**.

The app has no setting for the camera's quality, because VRChat has one (ADR-0080). As a webcam does, each camera offers these sizes, at up to 30 pictures per
second, and the Mac sends what the program chooses:

| Size | VRChat's quality for Selfie Expression |
|---|---|
| 800 × 600 | Best Quality, 30 pictures per second |
| 640 × 480 | High Quality, 20 |
| 320 × 240 | Balanced, 15 |
| 176 × 144 | Performance, 5 |

A change of VRChat's quality takes effect at once: VRChat opens the camera again with that size and rate **[V]**. When Selfie Expression is on at VRChat's start, it asks for 30 pictures
per second at every quality **[V]**. A program that chooses nothing gets 800 × 600 at 30.

See [Selfie Expression](https://wiki.vrchat.com/wiki/Selfie_Expression) and
[macOS Camera authorization](https://developer.apple.com/documentation/bundleresources/requesting-authorization-for-media-capture-on-macos).

## Host and guest

The VMM publishes a list of the cameras on vsock port 4109 when started by the launcher, and each camera on a port from
4110 on, up to ten. Windows programs cannot open a vsock connection. So `vfm-camera` listens on the same port numbers of 127.0.0.1
and passes each connection on to the VMM. It does not look at the data.

At each start of the game, `vfm-proton` runs `regsvr32` for `vfm-webcam.dll` in the game's Wine session. The DLL reads the list, and writes
each camera with its name and port into the registry's category of video inputs, as the driver of a USB camera does on Windows. Cameras
that are gone are removed. The list has the cameras that the Mac had when the VM started.

`vfm-webcam.dll` is a DirectShow filter with a capture and a preview pin, which offer the sizes above in RGB32 and RGB24.
Wine puts its Smart Tee filter in front of a preview only for a camera without a preview pin (`dlls/qcap/capturegraph.c`, `match_smart_tee_pin`, Valve's
`experimental_11.0`), and that filter cannot give VRChat the RGB32 it needs **[V]**. While a program streams, the filter is connected to
the camera's port. It sends the chosen width, height and rate, and gives each picture that it receives to the program. While no picture comes, the program gets
black, and when the connection ends, the filter tries again every second.
One program at a time gets a camera's pictures.

The launcher also passes a separate private host socket to the VMM. When the guest starts a
video stream, the VMM asks the launcher for the camera permission decision over that socket.
The guest receives black frames while the macOS prompt is pending and physical capture begins
after approval. A denial closes the stream.
The VMM captures with AVFoundation (`vmm/src/camera_capture.m`). It sets the camera to its smallest format
that covers the size and the rate, such as 640×480 for 320×240, unless another app is using the camera, because the format counts
for all of them. Formats with the shape 4:3 go before the others, which would leave wide black bars. The capture queue keeps only the newest picture. The bridge sends the pictures whose
time is due for the chosen rate, whatever rate the camera delivers. VideoToolbox scales them, with black bars when
the shape differs, and the bridge packs them as BGR. Until the first picture comes, the guest receives black frames.
The VMM accepts sizes from 16×16 to 800×600 and rates from 1 to 30, and sends only complete frames, three bytes per pixel. Between two reads of a large
picture the DLL waits 1 ms, because each read costs a request to Wine's server. The VMM stops the camera when the connection
ends. Camera frames stay on the connection between the Mac and the game and are never recorded by the forwarding service.

## Test without a physical camera

Start the VMM with `--camera-device test-pattern NAME`. The pattern has 30 pictures per second, and a number in the first pixel, which counts them.
`tools/camera-probe` opens each camera in Wine as VRChat does and counts the pictures.

## Development checks, 2026-12-14

With FFmpeg as the capture program and a video driver in the guest, before ADR-0066 and ADR-0082. Later checks:
[2026-12-28](measurements/2026-12-28-camera.md) and [2026-12-29](measurements/2026-12-29-windows-camera.md).

- The Linux guest received 45 frames from the Mac's physical camera at 320×240. The last 20 frames
  arrived at consecutive 1/15-second timestamps. The Mac capture process exited after the guest
  reader closed **[V]**.
- The stock Proton DirectShow probe could enumerate the webcam and read an RGB24 capture frame.
  Its RGB32 preview connection failed. With the Smart Tee fix the RGB32 preview graph delivered
  a 307,200-byte frame at 320×240 **[V]**.
- The desktop VRChat client launched from Steam, listed **VFM Webcam**, and opened the Mac camera
  with Selfie Expression enabled at both Balanced and Best Quality. Disabling Selfie Expression
  closed VRChat's V4L2 handle and stopped the Mac capture process. The transport used 320×240
  at 15 frames per second in both modes **[V]**.
- A host bridge probe verified that the launcher is contacted only on a capture connection.
  The bridge continued delivering black frames during an eight-second simulated approval
  delay, started FFmpeg on approval, and kept it stopped on denial or a pending-stream
  disconnect. A previously authorized process also exercised the Swift permission listener
  with the same bridge **[V]**.
- The desktop VRChat webcam picker listed all three cameras found by the Mac launcher,
  including FaceTime HD Camera, Continuity Camera and Desk View. Selecting FaceTime HD Camera
  opened its corresponding guest device and started the physical capture **[V]**.
- A test-pattern reader received 30, 20 and 30 frames in successive two-second windows for
  Balanced, Low and High. The reader kept the same 400×300 device handle open through all three
  presets, and the guest boot ID remained the same **[V]**.
