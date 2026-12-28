// SPDX-License-Identifier: MIT
// Captures VRChat Pictures and the two widgets for the website's guide. capture.sh compiles this with
// copies of app/viewer/Viewer.swift and app/widgets/Widgets.swift. The viewer shows its artworks, whose
// license allows this with credit (docs/licensing.md), and none of the user's own screenshots.
import AppKit
import SwiftUI
import WidgetKit

@MainActor
private final class PicturesDriver: NSObject, NSApplicationDelegate {
    private let output: URL
    private let viewer = ViewerDelegate()

    init(output: URL) { self.output = output }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            await run()
            NSApp.terminate(nil)
        }
    }

    private func run() async {
        viewer.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        viewer.model.reload()
        viewer.model.tab = .artwork
        try? await Task.sleep(for: .seconds(4))
        if let window = NSApp.windows.first(where: { $0.title == "VRChat Pictures" }) {
            window.setContentSize(NSSize(width: 900, height: 640))
            centerOnScreen(window)
            try? await Task.sleep(for: .seconds(2))
            await capture(window, in: output, "pictures")
            window.orderOut(nil)
        }

        let widgets = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 364, height: 170), styleMask: .borderless,
                               backing: .buffered, defer: false)
        widgets.isReleasedWhenClosed = false
        widgets.isOpaque = false
        widgets.backgroundColor = .clear
        widgets.hasShadow = false
        widgets.appearance = NSAppearance(named: .aqua)
        for (name, view) in [("widget-pictures", AnyView(pictures)), ("widget-calendar", AnyView(calendar))] {
            widgets.contentView = NSHostingView(rootView: view)
            widgets.setContentSize(NSSize(width: 364, height: 170))
            centerOnScreen(widgets)
            await capture(widgets, in: output, name)
        }
    }

    private var pictures: some View {
        let (folder, list) = WidgetData.artworks()
        let artwork = list.first { $0.id == "7KA6K" } ?? list.first
        let image = artwork.flatMap { NSImage(contentsOf: folder.appending(path: $0.file)) }
            .flatMap { $0.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        return PictureView(entry: PictureEntry(date: .now, artwork: artwork, image: image))
            .frame(width: 364, height: 170)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var calendar: some View {
        PlayTimeView(entry: PlayTimeEntry(date: .now, playTime: PlayTimeProvider.sample))
            .padding(16)
            .frame(width: 364, height: 170)
            .background(Color(hex: 0xeaeef2))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

@main
private struct PicturesScreenshots {
    static func main() {
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["GUIDE_OUTPUT"] ?? ".")
        MainActor.assumeIsolated {
            let driver = PicturesDriver(output: output)
            NSApplication.shared.delegate = driver
            NSApp.setActivationPolicy(.regular)
            withExtendedLifetime(driver) { NSApplication.shared.run() }
        }
    }
}
