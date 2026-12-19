<!-- SPDX-License-Identifier: MIT -->
# Clear Cache restart in the app

**[V]** On the M1 Max running macOS 26.6, an app built from main (`scripts/build-app.sh
--no-artwork`, 10 vCPUs, 32 GiB) started the default instance and reached VRChat Home in 81 s.
The guest's real caches had been moved aside first and were restored afterwards.

**[V]** The display was asleep, so the menu item and its confirmation sheet were not clicked.
Instead `notifyutil -p <VFM_WINDOW_READY_EVENT>.clear-cache` posted the event that the sheet's
**Clear Cache and Restart** button posts. Two runs:

| Run | VRChat.exe gone after the event | Caches deleted | VRChat Home entered after the event | VM process |
|---|---:|---|---:|---|
| 1 | under 2 s | all three `*Cache-WindowsPlayer` folders | about 51 s | unchanged |
| 2 | not recorded | yes | within 80 s | unchanged |

**[V]** Steam logged `Game process removed` for each quit and no `LaunchApp failed`. Each restart
created one new game window. The executor's splash handoff was acknowledged (no `splash handoff
was not acknowledged`).

**[V]** After run 2 the launcher's only window, the splash, had `isVisible` NO and the
launcher's activation policy was accessory (lldb). `CGWindowListCopyWindowInfo` still reported the
splash on screen, but with the display asleep it also kept that flag after an `orderFront:` and an
`orderOut:` sent through lldb, so it did not reflect AppKit's ordering **[I]**. The splash's
appearance during the restart was not seen.

**[V]** Quitting the app shut the VM down in 10 s.

[README: Clear Cache…](../../README.md) · [guest-quit-vrchat.sh](../../scripts/guest-quit-vrchat.sh)
