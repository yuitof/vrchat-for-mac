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
        NSApp.setActivationPolicy(.regular)
        Task {
            await run()
            try? FileManager.default.removeItem(at: replyFile)
            NSApp.terminate(nil)
        }
    }

    /// Captures one window without its shadow, at the display's pixel density. Titled windows
    /// are captured as the key window, so their buttons show in colour.
    private func capture(_ window: NSWindow, _ name: String) async {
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
        NSApp.activate()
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

        // The splash as the app shows it without the Press Kit artwork.
        let splash = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 357),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        splash.contentView = NSHostingView(rootView: StartupSplash(runtime: runtime))
        center(splash)
        splash.orderFront(nil)
        let milestones: [(Runtime.Milestone, String)] = [
            (.bootingVM, "splash-vm"), (.installingSteam, "splash-steam"),
            (.installingGame, "splash-installing"), (.waitingForWindow, "splash-window"),
        ]
        for (milestone, name) in milestones {
            runtime.milestone = milestone
            runtime.status = milestone.message
            try? await Task.sleep(for: .seconds(1))
            await capture(splash, name)
        }
        // The splash's view ends the session when it disappears, so it moves away instead.
        splash.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))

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
        reply(#"{"state":"code"}"#)
        try? await Task.sleep(for: .seconds(2))
        await capture(signInWindow, "sign-in-code")
        reply(#"{"state":"approve"}"#)
        try? await Task.sleep(for: .seconds(2))
        await capture(signInWindow, "sign-in-approve")
        signInWindow.orderOut(nil)
    }
}

@main
struct GuideScreenshots {
    static func main() {
        let environment = ProcessInfo.processInfo.environment
        let output = URL(fileURLWithPath: environment["GUIDE_OUTPUT"] ?? FileManager.default.currentDirectoryPath)
        MainActor.assumeIsolated {
            let driver = Driver(output: output)
            NSApplication.shared.delegate = driver
            withExtendedLifetime(driver) { NSApplication.shared.run() }
        }
    }
}
