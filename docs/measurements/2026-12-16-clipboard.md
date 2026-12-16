# Game clipboard verification, 2026-12-16

- **[V]** A macOS AppKit harness exercised the game's editing shortcut handler with a private
  pasteboard and the guest TCP input connection. An isolated ARM64 Linux VM ran the input agent
  and a focused X11 test editor under TigerVNC Xvnc 1.16.2. Japanese, emoji, and multiline text
  passed in both directions. The guest reported Ctrl+Shift+Z for Redo. Copy completed after the
  host sent the focus-loss request.
- **[V]** The Mac pasteboard and Wine 11.21 Notepad completed a Unicode round trip under Xvnc.
  Two consecutive pastes with different text, followed by Select All and Copy, returned the
  second paste's text.
- **[V]** With Xvfb in the same VM, protocol checks exercised a 64 KiB paste, a rejected oversized
  frame, an invalid UTF-8 paste, an incremental X11 Cut transfer, and a Copy with no selection.
  A guest application could read the last pasted text after the host disconnected.
- **[V]** A simulated guest exercised clipboard opt-in, focus gating, fragmented replies, the
  one-second deadline, and disabling sharing during an outstanding copy. A newer Mac copy
  survived an older guest reply. A separate process read live changes to the launcher's setting
  through the same Darwin notification API.
- **[V]** The packaged macOS build passed deep signature verification. The executor's 11 tests
  passed. The GPU executor fuzzer completed 20 sessions of 100 calls using seed 42.
- **[V]** After clipboard sharing became the default, the AppKit harness passed without a
  launcher setting or notification. The focused window handled Paste, Copy and Redo, while
  the unfocused window left those shortcuts to macOS.
