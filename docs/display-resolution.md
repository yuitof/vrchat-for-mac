# Display resolution specification

This specification covers the main VRChat desktop window on macOS. The baseline uses a single
virtual monitor in the guest. The [multi-display experiment](#multi-display-experiment) gives
each Mac screen a corresponding guest output.

## Multi-display experiment

On a normal desktop boot, the VMM sends the connected AppKit screens and their safe fullscreen
sizes in backing pixels. The guest sets up the outputs before Steam starts so Wine starts with
the complete monitor layout. The executor sends subsequent screen configuration changes. The
guest packs the outputs horizontally with the primary screen first.
This preserves their individual resolutions across mixed Mac backing scales. The experiment supports
up to eight outputs in a framebuffer up to 16384 pixels on either edge.

The guest input agent uses Xvnc's authenticated loopback RFB `SetDesktopSize` extension to create
real RandR outputs. It confirms the resulting framebuffer and output rectangles through RandR.
Changing the macOS display configuration sends a new layout. Moving a window between existing
screens selects another rectangle in the confirmed layout and leaves the guest framebuffer intact.
[TigerVNC virtual desktop configuration](https://tigervnc.org/doc/Xvnc.html)

DXMT positions the existing Windows client inside that rectangle after Wine reports the destination
monitor. The windowed frame fits the target work area, and the fullscreen frame fits the destination
monitor. The input agent continues to map the pointer through the actual X11 client rectangle.
Older input agents use the single-monitor resize path. Build the input agent, DXMT PE DLLs and host
executor together before testing this branch.

```sh
guest/input-agent/build.sh
scripts/build-dxmt-pe.sh
scripts/build-vmm.sh
scripts/guest-install-dev.sh
```

The development installer runs against the booted guest. Restart the VM using the normal development
workflow to pick up the executor. Use the existing guest image.

**[V]** A D3D11 probe running through x86-64 Proton saw three monitors. The same X11 window moved
from Retina to both 1080p outputs and back. Its client changed between 2560×1440 and 1280×720.
`GetContainingOutput` reported a maximum mode of 3024×1900 on Retina and 1920×1080 on either
external display. The Xvnc framebuffer remained 6864×1900 for every move. Separate layout requests
removed and restored outputs in the same session.

**[V]** The same VRChat X11 window moved onto both external outputs and back to Retina. The X11
client and Metal drawable agreed at 1280×720 and 2560×1440. After the return, four pointer samples
near the corners of the Mac window reached the corresponding X11 positions within 0.2 percentage
points on each axis. Entering and leaving Retina fullscreen preserved all three guest outputs.

## Single-monitor baseline

## Sizes and their owners

| Size | Source of truth | Units |
|---|---|---|
| Mac window frame and content area | AppKit, using the screen assigned to the window | Points |
| Requested Windows client size | Mac content area converted to backing pixels on its assigned screen | Pixels |
| Guest monitor mode | Assigned Mac screen's bounds after subtracting screen safe-area insets, converted to backing pixels | Pixels |
| Presented image | VRChat's DXGI swapchain, displayed by the executor's Metal drawable | Pixels |

In windowed mode the game fills the Mac window frame, with the standard window buttons over the
image. The cap is the screen's visible frame, which accounts for desktop UI such as the Dock and
menu bar. The guest monitor mode uses the screen's safe fullscreen area, so it can be larger
than the windowed content limit.
Backing pixels follow the active macOS display configuration, including scaling.

## Expected behavior

1. **Resize from macOS.** Dragging a window edge changes its content size. After the drag settles,
   the new content size in backing pixels reaches the Windows client window. VRChat receives the
   usual Windows size notification and can resize its swapchain. The guest monitor mode stays tied
   to the assigned screen. Pointer motion and guest window geometry carry no authority to change
   that mode.
2. **Resize from VRChat.** In windowed mode, choosing a resolution in **Settings → Graphics →
   Screen Resolution** requests a Mac content size. Convert the requested pixels to points on the
   current screen. If the window would exceed the usable area, fit it proportionally
   and return the resulting backing-pixel size. If an existing window moves to a smaller screen,
   shrink it as needed to fit. Moving to a larger screen raises the cap and preserves a window
   size that already fits in points. A backing-scale change can still change its pixel size.
3. **Move between screens or change the display setup.** Recompute the window cap, pixel size,
   and guest monitor mode from AppKit's current screen. This applies in both directions and while
   another app has keyboard focus. Connecting or disconnecting a display, changing macOS scaling,
   and opening the built-in screen after clamshell use follow the same rule once AppKit assigns
   the game window a screen. After the guest confirms the monitor mode, the Windows display modes
   and the game's resolution choices should reflect that display's limit. Reopening Graphics
   settings should show choices bounded by the new mode. This limit does not require selecting
   the largest mode automatically. If the launcher restores a saved window frame, apply the
   cap and monitor mode from the screen that actually contains the restored window.
4. **Fullscreen.** Enter and leave native macOS fullscreen from either the green window button
   or VRChat's fullscreen control. A Mac-initiated transition should update VRChat's toggle when
   the game is focused in the guest. The fullscreen Mac window occupies the display area AppKit
   assigns it. The rendered image is centered and scaled uniformly. Equal aspect ratios fill
   the area, including at a lower render resolution. An image wider than the fullscreen area's
   aspect ratio leaves bars above and below. A narrower image leaves bars on the sides. The
   pointer maps to the displayed image rectangle. A display with a top safe-area inset uses the
   native fullscreen toolbar. On a display without an inset, moving the pointer into the top 16
   points of the fullscreen window reveals in-window **Exit Full Screen** and **Close Window**
   controls. Relative mouse capture leaves that upward path open while still recentering
   horizontally. The title area releases the pointer for the window controls.
   Leaving fullscreen restores the windowed frame subject to the current display cap.
5. **Settle and recover.** A host-driven resize should settle without repeatedly echoing the
   resulting Windows size back as a new game request. If AppKit has no assigned screen, wait
   for one before publishing geometry. If the guest cannot apply a display mode, retain the last
   confirmed mode and retry. Once the window and display configuration stabilize, the latest
   screen must determine the eventual mode, even after rapid moves or fullscreen transitions.

## Implementation to inspect

- **[V]** The executor's [`VfmView`](../gpu/executor/src/window.m) applies `visibleFrame` to
  windowed sizing and uses backing conversions for requests and measurements. Screen and display
  notifications update the window limit. A 250 ms main-thread timer samples geometry outside
  live resize, minimization, and fullscreen transitions. `layoutDrawable` fills the windowed
  bounds and aspect-fits the Metal layer over a black background in fullscreen. `position:` uses
  the same layer rectangle for input.
- **[V]** `EV_DESKTOP` carries the screen dimensions over the input channel. The
  [guest input agent](../guest/input-agent/vfm-input-agent.c) applies the mode with RandR on the
  single Xvnc output and acknowledges the applied dimensions. The executor waits for the matching
  acknowledgement before publishing the new window pixels. A failed acknowledgement schedules
  a retry. On success the agent removes its previous temporary mode.
- **[V]** [`WMTQueryDisplaySettingForLayer`](../gpu/executor/src/v1.rs) conveys the confirmed
  guest mode, Mac backing dimensions, and fullscreen state to DXMT. The same call carries
  game-originated size and fullscreen requests to AppKit. The executor checks each nonzero
  requested width and height against `1…16384` pixels before applying it. In the
  [local DXMT patch](../patches/dxmt/0006-d3d11-sync-remoted-window-controls.patch), Win32 display
  synchronization precedes the client resize. That patch also observes Win32 client changes and
  suppresses resize echoes after changes driven by the Mac.

## Acceptance checks

| Scenario | Evidence to collect |
|---|---|
| Open the game window and leave fullscreen | The image reaches the top and side edges in windowed mode. The close, minimize, and fullscreen buttons remain visible over the image. |
| Move the pointer from a game menu to the fullscreen button in either mode | The Mac pointer becomes visible at the title area and can click the control. Moving back into the game menu restores its cursor behavior. |
| Move the pointer up during captured fullscreen play | The pointer can reach the top edge. On an external display without a top inset, the controls appear just inside the window, stay visible over the bar, and hide below it. |
| Drag a window edge, then select a resolution in VRChat | The Mac content size and Metal drawable settle in both directions. The guest monitor mode stays constant, including after moving the pointer to each corner. |
| Move from 1080p to 4K or Retina and back, including with another Mac app focused | Record Mac screen and backing size, Xvnc mode, Win32 mode enumeration, and VRChat's maximum offered resolution at each stop. Reopen Graphics after each move. Also observe whether the list updates while it is already open. |
| Move an oversized window to a smaller display, change macOS scaling, or open the Mac from clamshell | The window fits the assigned screen. Its cap, backing size, and guest monitor mode converge without restarting the VM. |
| Enter and exit fullscreen from both controls | The Mac state and in-game toggle agree after settling. On a 16:9 output, a 1280×720 image fills the area and a 960×720 image shows black sides. Exiting restores the windowed geometry within the current limit. |
| Move rapidly between displays or change fullscreen during a mode update | The final assigned screen wins. A delayed acknowledgement or a Windows resize echo cannot leave the desktop at the previous screen's mode. |

**[V]** Previous runs verified 1280×720 → 2560×1440 drawable pixels for the same
1280×720-point window moving from an external display to Retina. A Windows probe enumerated
no modes above 1920×1080 on the 1080p display. Pixel samples verified fullscreen fill and black
sides. Wine sometimes reported an X11 client rectangle that differed from the Metal drawable.
Treat Win32 mode enumeration, the game's menu, and the final drawable as separate observations.
[Recorded display tests](measurements/2026-12-13-f2-airconv.md)

**[V]** On 2026-12-14, the running game moved between a 1920×1080 external display and Retina.
Xvnc switched back to 3024×1900, and a separate x86-64 Proton probe saw both its Win32 and DXGI
mode lists grow to 3024×1900. VRChat offered 1920×1080 on the external screen after reopening
the list, and 3024×1900 after the return to Retina. In one run the open dropdown still showed
Retina choices three seconds after the move to the external screen. Reopening it showed the
1080p limit.

**[V]** Entering fullscreen on Retina after the return produced a 1920×1080 drawable while
the guest desktop remained 3024×1900 and the Mac fullscreen content was 3024×1898. Graphics
showed 1920×1080 selected, and the resolution dropdown offered 3024×1900. The game's persisted
fullscreen resolution was 1920×1080, with native resolution disabled. This reproduces a 1080p
image on Retina while the available resolution limit follows the guest monitor mode.

**[V]** A native AppKit probe verified that the fullscreen toolbar attaches on entry and detaches
on exit. With horizontal pointer warps intercepted by the probe, an upward movement stayed free
of vertical recentering and reaching the title area released capture. The P2 Proton sample
also presented successfully through fullscreen entry and exit with the updated executor.

**[V]** A subsequent AppKit probe on the BenQ external display verified the in-window reveal
at and just below the top edge. The controls retained hover inside the bar, hid below it, and
the **Exit Full Screen** action restored the windowed title bar.
