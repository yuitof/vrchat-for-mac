// SPDX-License-Identifier: MIT
// Opens the launcher's own windows with sample data and captures them for the website's install
// guide (site/guide.html). capture.sh compiles this with copies of app/*.swift. Nothing here
// starts a virtual machine, talks to Steam or writes the launcher's preferences: the harness
// runs under its own bundle identifier.
import AppKit
import CoreImage
import SwiftUI

@MainActor
final class Driver: NSObject, NSApplicationDelegate {
    private let output: URL
    private let replyFile: URL
    private var signIn: SteamSignInWindow?

    init(output: URL) {
        self.output = output
        replyFile = output.appending(path: "sign-in-reply.json")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The website is light, so the windows are too.
        NSApp.appearance = NSAppearance(named: .aqua)
        NSApp.setActivationPolicy(.accessory)
        Task {
            await run()
            try? FileManager.default.removeItem(at: replyFile)
            NSApp.terminate(nil)
        }
    }

    /// Captures one window without its shadow, at the display's pixel density. It stays behind the other windows and is drawn as
    /// the key window (Appearance), so its buttons show in colour.
    private func capture(_ window: NSWindow, _ name: String) async {
        // Also behind an app in full screen: a window on another desktop has no image.
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.orderBack(nil)
        window.becomeKey()
        window.becomeMain()
        let file = output.appending(path: "\(name).png").path
        // macOS sometimes has no image yet of a window behind the others.
        for _ in 0..<4 where !FileManager.default.fileExists(atPath: file) {
            try? await Task.sleep(for: .seconds(1.5))
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(window.windowNumber), file]
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                FileHandle.standardError.write(Data("Could not run screencapture: \(error)\n".utf8))
            }
        }
    }

    private func center(_ window: NSWindow) {
        guard let screen = NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let size = window.frame.size
        window.setFrameOrigin(CGPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
    }

    /// What the sign-in helper in the guest would answer, one JSON line per request.
    private func reply(_ json: String) {
        try? Data((json + "\n").utf8).write(to: replyFile, options: .atomic)
    }

    /// A QR code that is not a Steam sign-in: a screenshot must never show a live one.
    private static func sampleQRCode() -> String {
        let filter = CIFilter(name: "CIQRCodeGenerator")!
        let message = "VRChat for Mac install guide: a sample QR code, not a Steam sign-in."
        filter.setValue(Data(message.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        let image = filter.outputImage!
        let pixels = CIContext().createCGImage(image, from: image.extent)!
        let png = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:])!
        return "data:image/png;base64," + png.base64EncodedString()
    }

    private func run() async {
        let runtime = Runtime.shared
        try? await Task.sleep(for: .seconds(1))

        // First launch: Settings opens before the virtual machine starts.
        runtime.firstRunSetup = true
        runtime.showSettings()
        if let window = NSApp.windows.first(where: { $0.title == "VRChat Settings" }) {
            await capture(window, "settings-first-run")
            // Ordered out, not closed: closing first-run Settings quits the launcher.
            window.orderOut(nil)
        }
        runtime.firstRunSetup = false

        // Steam sign-in, fed by a shell loop instead of the guest. Without SteamLogo.svg in the
        // bundle, the window has the layout it has without the artwork.
        reply(#"{"state":"sign-in","qr":"\#(Self.sampleQRCode())","rememberMe":true}"#)
        let file = replyFile.path
        let window = SteamSignInWindow(makeProcess: {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", #"while IFS= read -r request; do cat "$0"; done"#, file]
            return process
        }, cancelled: {})
        signIn = window
        guard let signInWindow = window.window else { return }
        center(signInWindow)
        window.showWindow(nil)
        try? await Task.sleep(for: .seconds(2))
        await capture(signInWindow, "sign-in")
        signInWindow.orderOut(nil)
    }
}

/// Makes every window of this app look like the key window of the active app, without taking the focus from the person at the Mac.
/// macOS does not let an app started by another program come to the front by itself, and an inactive window has gray buttons.
private enum Appearance {
    static func pretendToBeActive() {
        replace(NSWindow.self, #selector(getter: NSWindow.isKeyWindow), #selector(NSWindow.guideAlways))
        replace(NSWindow.self, #selector(getter: NSWindow.isMainWindow), #selector(NSWindow.guideAlways))
        replace(NSApplication.self, #selector(getter: NSApplication.isActive), #selector(NSApplication.guideAlways))
        replace(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.guideOrderBack(_:)))
    }

    private static func replace(_ type: AnyClass, _ original: Selector, _ replacement: Selector) {
        guard let original = class_getInstanceMethod(type, original), let new = class_getInstanceMethod(type, replacement) else {
            fatalError("AppKit has no \(original)")
        }
        method_setImplementation(original, method_getImplementation(new))
    }
}

extension NSWindow {
    @objc fileprivate func guideAlways() -> Bool { true }
    @objc fileprivate func guideOrderBack(_ sender: Any?) { orderBack(sender) }
}

extension NSApplication {
    @objc fileprivate func guideAlways() -> Bool { true }
}

@main
struct GuideScreenshots {
    static func main() {
        Appearance.pretendToBeActive()
        let environment = ProcessInfo.processInfo.environment
        let output = URL(fileURLWithPath: environment["GUIDE_OUTPUT"] ?? FileManager.default.currentDirectoryPath)
        MainActor.assumeIsolated {
            let driver = Driver(output: output)
            NSApplication.shared.delegate = driver
            withExtendedLifetime(driver) { NSApplication.shared.run() }
        }
    }
}
