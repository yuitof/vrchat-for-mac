// SPDX-License-Identifier: MIT
// Opens the launcher's own windows with sample data and captures them for the website's guide
// (site/guide/). capture.sh compiles this with copies of app/*.swift. Nothing here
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
            await capture(window, in: output, "settings-first-run")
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
        centerOnScreen(signInWindow)
        window.showWindow(nil)
        try? await Task.sleep(for: .seconds(2))
        await capture(signInWindow, in: output, "sign-in")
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
