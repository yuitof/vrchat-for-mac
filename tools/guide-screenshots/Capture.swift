// SPDX-License-Identifier: MIT
// What the drivers for the guide's pictures share.
import AppKit

/// Captures one window without its shadow, at the display's pixel density. Titled windows
/// are captured as the key window, so their buttons show in colour.
@MainActor
func capture(_ window: NSWindow, in output: URL, _ name: String) async {
    // Also over an app in full screen: a window on another desktop has no image.
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    window.orderFrontRegardless()
    if window.styleMask.contains(.titled) {
        for _ in 0..<20 where !(NSApp.isActive && window.isKeyWindow) {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(250))
        }
        if !window.isKeyWindow {
            FileHandle.standardError.write(Data("\(name): the window is not key. Leave the Mac alone while capturing.\n".utf8))
        }
    }
    try? await Task.sleep(for: .seconds(1.5))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l", String(window.windowNumber),
                         output.appending(path: "\(name).png").path]
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        FileHandle.standardError.write(Data("Could not run screencapture: \(error)\n".utf8))
    }
}

@MainActor
func centerOnScreen(_ window: NSWindow) {
    guard let screen = NSScreen.screens.first else { return }
    let visible = screen.visibleFrame
    let size = window.frame.size
    window.setFrameOrigin(CGPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
}
