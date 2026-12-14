# Webcam forwarding

The development launcher can forward a Mac webcam for Windows camera consumers. The launcher
defaults to camera forwarding off. When it is enabled, the guest publishes **VFM Webcam**
and opens the Mac camera when a guest application starts reading video.

## Install into an existing development guest

Install FFmpeg on the Mac, build the VMM and kernel, and boot the existing guest with dev SSH.
Install the receiver and the matching kernel module before enabling the camera. The installer
updates files over SSH in the existing guest.

```sh
brew install ffmpeg
scripts/build-kernel.sh
scripts/build-vmm.sh
scripts/vm-restart.sh
scripts/guest-install-camera.sh
```

In the rebuilt launcher's settings, enable **Webcam → Forward Mac camera** and choose a camera.
The launcher applies the change on the next VM start, when macOS may ask for camera permission.
Selecting a specific device by its stable ID in the launcher requires FFmpeg 9.1. For command-line
development, use `scripts/vm-restart.sh --camera default` or pass an FFmpeg video device index.

```sh
ffmpeg -hide_banner -f avfoundation -list_devices true -i ""
```

In VRChat, go to **Settings → Tracking & IK**, choose **VFM Webcam**, and enable **Selfie Expression**.
The camera's format matches the **Balanced** quality setting. See
[Selfie Expression](https://wiki.vrchat.com/wiki/Selfie_Expression).

## Host and guest

The VMM maps guest vsock port 4109 to a private host Unix socket when `--camera` is present.
The FFmpeg process captures through AVFoundation and streams 320×240 BGR frames at up to 15
frames per second. The guest receiver reads exactly 230,400 bytes before publishing each frame.
The receiver uses a pinned v4l2loopback module and subscribes to its capture-usage event. It
connects only while a client is streaming and discards a partial frame on disconnect. On an idle
transition, the receiver closes the connection and clears the last image from the virtual
camera. The host stops the FFmpeg process when the guest disconnects. Camera frames stay on
the host-to-guest connection and are never recorded by the forwarding service.

The pinned driver publishes the event when the capture stream starts or stops
(`external/v4l2loopback/v4l2loopback.c:2079`, `:2124`, `:2147`) **[V]**.
Wine in the pinned Proton build implements DirectShow capture through V4L2
(`dlls/qcap/v4l.c:463`, Valve Wine archive at `957ac7cf`). The Media Foundation enumeration
function returns zero camera sources (`dlls/mf/main.c:946` at the same pin) **[V]**.
The camera installer builds zhineng cao's
[DirectShow Smart Tee preview fix](https://github.com/SpookySkeletons/wine/commit/5f187cd7e5e5b9de82376e501a31661c567a409b)
as a replacement for `qcap.dll`. The derived `proton-dxmt` tool uses it on camera-enabled boots
with the matching Valve Proton version. The patch negotiates RGB32 for the preview pin
and gives it a separate allocator **[V]**.

## Test without a physical camera

Boot with `scripts/vm-restart.sh --camera test-pattern` and run the following in the guest
with `ffmpeg-free` installed. The frame hashes should vary. After the reader exits, the
test-pattern FFmpeg process on the Mac should exit.

```sh
ffmpeg -f v4l2 -video_size 320x240 -framerate 15 -i /dev/video0 -frames:v 45 -f framehash -
```

## Development checks, 2026-12-14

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
