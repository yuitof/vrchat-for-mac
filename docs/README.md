# Documentation

| Document | Contents |
|---|---|
| [architecture.md](architecture.md) | System architecture (host processes, guest, graphics, storage, trust boundaries) |
| [audio.md](audio.md) | Mac audio forwarding, device discovery and hot-plug verification |
| [camera.md](camera.md) | Webcam setup, frame transport and a test pattern |
| [discord.md](discord.md) | Discord Rich Presence: the game's status relayed to Discord on the Mac |
| [display-resolution.md](display-resolution.md) | Display sizing, resolution sync, fullscreen behavior, and acceptance checks |
| [decisions.md](decisions.md) | Architecture decision records (ADR-0001 …) |
| [roadmap.md](roadmap.md) | Milestones M1-M18 with success criteria and tests |
| [risks.md](risks.md) | Unresolved technical, anti-cheat, platform and licensing risks |
| [m10-dxmt-integration.md](m10-dxmt-integration.md) | M10 working plan: DXMT build, protocol v1 call forwarding schema |
| [gpu-remoting-poc.md](gpu-remoting-poc.md) | Specification of the vfm-gpu protocol: transports, wire format, errors, validation checklist |
| [licensing.md](licensing.md) | Dependency and license analysis, release obligations |
| [dependency-management.md](dependency-management.md) | SHA-256-compatible upstream pinning, fetching and patching |
| [apple-silicon-compatibility.md](apple-silicon-compatibility.md) | macOS and hardware requirements, detection plan, tested configurations |
| [repository-structure.md](repository-structure.md) | Current and planned layout |
| [research/dxmt-internals.md](research/dxmt-internals.md) | DXMT's PE/Unix boundary and in-process assumptions |
| [research/remoting-boundary.md](research/remoting-boundary.md) | Comparison of remoting boundaries (DXMT unixlib vs D3D11 API) |
| [research/libkrun-virtio-gpu.md](research/libkrun-virtio-gpu.md) | libkrun virtio-gpu extensibility and required extensions |
| [research/arm64ec-proton-and-eac.md](research/arm64ec-proton-and-eac.md) | ARM64EC vs x86-64 Proton, FEX, Easy Anti-Cheat |
| [research/steam-arm64.md](research/steam-arm64.md) | Native ARM64 Steam client in the guest: install, requirements, findings |
| [research/steamac-study.md](research/steamac-study.md) | What we learned from SteamAC / SteamAC Lite and where we differ |
| [measurements/2026-12-13-m11-m18.md](measurements/2026-12-13-m11-m18.md) | D3D11 and VRChat baselines, storage tests, launcher checks, hardware coverage and profiling |
| [measurements/2026-12-19-vm-resources.md](measurements/2026-12-19-vm-resources.md) | VM vCPU and memory sizes for VRChat: frame pacing, CPU and memory per setting (ADR-0038) |
| [measurements/2026-12-24-guest-memory.md](measurements/2026-12-24-guest-memory.md) | VRChat with 4 and 8 GiB of guest memory: the least that works (ADR-0038) |
| [measurements/2026-12-25-guest-memory-limit.md](measurements/2026-12-25-guest-memory-limit.md) | What 24, 60 and 64 GiB of guest memory cost the Mac: a limit, not a reservation (ADR-0038) |
| [measurements/2026-12-19-audio-dropouts.md](measurements/2026-12-19-audio-dropouts.md) | Audio dropouts: guest scheduling priorities, Mac CPU contention and the graph quantum |
| [measurements/2026-12-20-mac-paced-audio.md](measurements/2026-12-20-mac-paced-audio.md) | Audio paced by the Mac with an adaptive playback buffer; why the 256-frame quantum stays out (ADR-0039) |
| [measurements/2026-12-21-heavy-world-render-stalls.md](measurements/2026-12-21-heavy-world-render-stalls.md) | Heavy-world presentation gaps and Mac executor stalls during Metal pipeline compilation |
| [measurements/2026-12-24-voice-isolation.md](measurements/2026-12-24-voice-isolation.md) | Voice isolation, the former noise gate and gain on synthetic scenes, compared with RNNoise (ADR-0050) |
| [measurements/2026-12-27-microphone-quality.md](measurements/2026-12-27-microphone-quality.md) | Gaps in the microphone's sound, distortion by the automatic gain, and what echo suppression costs (ADR-0061) |
| [measurements/2026-12-27-ipa-granule.md](measurements/2026-12-27-ipa-granule.md) | 4 KiB IPA granule against the default 16 KiB: guest memory speed, FEX workloads, VRChat's frame rate (ADR-0064) |
| [measurements/2026-12-29-windows-camera.md](measurements/2026-12-29-windows-camera.md) | A DirectShow camera of our own with unchanged Wine, instead of the patched `qcap.dll` |
| [measurements/2026-12-29-audio-without-wine-modules.md](measurements/2026-12-29-audio-without-wine-modules.md) | Wine's ALSA driver and a filter for the list of microphones, instead of our Wine audio modules |
| [measurements/2026-12-29-audio-modules.md](measurements/2026-12-29-audio-modules.md) | Our Wine audio modules and Valve's with Proton experimental-11.0-20261221 |
| [measurements/2026-12-28-milestones.md](measurements/2026-12-28-milestones.md) | M12 to M15 against their success criteria, with the evidence for each |

Conventions: **[V]** verified against pinned source, SDK headers or our own measurement;
**[R]** reported by a third party, not reproduced; **[I]** inference. Source citations use
`external/<upstream>/<path>:<line>` at the commit pinned in `deps/sources.lock`.
