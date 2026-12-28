# Webcam forwarding

The launcher publishes the Mac camera devices available when the VM starts.
Choose among them in VRChat's webcam picker. The first time VRChat starts reading a camera,
the launcher asks macOS for camera permission. Physical capture starts after approval and
stops when VRChat closes the stream. The Mac needs no other software (ADR-0066).

## The parts in the guest

The system image carries the receiver (`vfm-camera`), the v4l2loopback driver for the app's kernel and
Wine's patched capture filter (`qcap.dll`). `scripts/build-rootfs.sh` stops without the driver. Disks
from v0.1.5 and earlier lack them and get them with an update of the app. In development,
`scripts/guest-install-camera.sh` installs them in a running guest over SSH.

## Use

In VRChat, go to **Settings → Tracking & IK → Change Webcam Device**, select a camera by its
**Mac:** name, and enable **Selfie Expression**. Grant the launcher camera access when macOS
prompts. To revisit a denial, use **System Settings → Privacy & Security → Camera**.

Choose the capture quality in **VRChat → Settings → Webcam** on the Mac and click **Apply**.
If you also edited the guest disk, virtual machine or screenshot folder, click **Permit** to save the
changes together. The new quality takes effect during the current session. The game keeps
the selected webcam open, and the Mac's camera keeps running.

| Quality | Resolution | Frames per second |
|---|---|---:|
| Low | 240 × 180 | 10 |
| Balanced | 320 × 240 | 15 |
| High | 400 × 300 | 15 |

The standalone development command `scripts/vm-restart.sh --camera default` still publishes a single
**VFM Webcam**.

See [Selfie Expression](https://wiki.vrchat.com/wiki/Selfie_Expression) and
[macOS Camera authorization](https://developer.apple.com/documentation/bundleresources/requesting-authorization-for-media-capture-on-macos).

## Host and guest

The VMM publishes a camera inventory on vsock port 4109 when started by the launcher.
The guest creates one v4l2loopback device per inventory entry and receive ports start at 4110.
The guest validates the inventory before configuring devices. The pinned Wine enumerator
scans `/dev/video0` through `/dev/video9`, so the launcher publishes up to ten cameras
(`dlls/devenum/createdevenum.c:728` in the Valve Wine archive at `957ac7cf`) **[V]**.
With the standalone `--camera` option, port 4109 carries the single camera stream directly.
The launcher also passes a separate private host socket to the VMM. When the guest starts a
video stream, the VMM asks the launcher for the camera permission decision over that socket.
The guest receives black frames while the macOS prompt is pending and physical capture begins
after approval. A denial closes the stream.
The VMM captures with AVFoundation (`vmm/src/camera_capture.m`). It sets the camera to its smallest format
that covers 400×300, such as 640×480, unless another app is using the camera, because the format counts
for all of them. The capture queue keeps only the newest picture. The bridge sends the pictures whose
time is due for the chosen rate, whatever rate the camera delivers. VideoToolbox scales them, with black bars when
the shape differs, and the bridge packs them as BGR. Until the first picture comes, the guest receives black frames.
The launcher publishes quality changes through a private host file. For live changes the VMM
sends only complete frames and prefixes each with its width and height. The guest validates
those dimensions, reads three bytes per pixel, and scales to a fixed 400×300 V4L2 surface.
The Windows capture handle stays open throughout, and earlier catalogs and the standalone
camera path still use fixed-size raw frames.
The receiver uses a pinned v4l2loopback module and subscribes to its capture-usage event. It
connects only while a client is streaming and discards a partial frame on disconnect. On an idle
transition, the receiver closes the connection and clears the last image from the virtual
camera. The host stops the camera when the guest disconnects. Camera frames stay on
the host-to-guest connection and are never recorded by the forwarding service.

The pinned driver publishes the event when the capture stream starts or stops
(`external/v4l2loopback/v4l2loopback.c:2079`, `:2124`, `:2147`) **[V]**.
Wine in the pinned Proton build implements DirectShow capture through V4L2
(`dlls/qcap/v4l.c:463`, Valve Wine archive at `957ac7cf`). The Media Foundation enumeration
function returns zero camera sources (`dlls/mf/main.c:946` at the same pin) **[V]**.
The camera installer builds zhineng cao's
[DirectShow Smart Tee preview fix](https://github.com/SpookySkeletons/wine/commit/5f187cd7e5e5b9de82376e501a31661c567a409b)
as a replacement for `qcap.dll`. The derived `proton-dxmt` tool uses it on camera-enabled boots
with every build of the Proton series that it was made for (`experimental-11.0`), because Steam updates
Proton often and the filter depends only on its own Unix side, `qcap.so`. Compare `dlls/qcap` and
`include/wine/unixlib.h` when the series changes. The patch negotiates RGB32 for the preview pin
and gives it a separate allocator **[V]**.

## Test without a physical camera

Boot with `scripts/vm-restart.sh --camera test-pattern` and run the following in the guest
with `ffmpeg-free` installed. The frame hashes should vary.

```sh
ffmpeg -f v4l2 -video_size 320x240 -framerate 15 -i /dev/video0 -frames:v 45 -f framehash -
```

## Development checks, 2026-12-14

With FFmpeg as the capture program, before ADR-0066. Later checks: [2026-12-28](measurements/2026-12-28-camera.md).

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
