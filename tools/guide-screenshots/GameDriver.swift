// SPDX-License-Identifier: MIT
// Captures the controls in the game window for the website's guide: Settings, the sound field and the
// camera's choices. capture.sh appends this to a copy of app/GameSidebar.swift, whose private state it
// sets. The window has a plain gradient where the game would be, and the settings are samples. No
// virtual machine runs, and the microphone is not used.

@available(macOS 26.0, *)
extension GameSidebar {
    func openSettings() { open = .settings }
    func openSound() { open = .sound }

    /// As if the pointer held the camera's button.
    func holdCamera() {
        guard let game = gameView?.bounds else { return }
        model.followBar(MousePress.Drag(start: SidebarLayout.iconCenter(SidebarLayout.cameraIcon, in: game)), in: game)
    }
}

private final class PlainGame: NSView {
    override var isFlipped: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        NSGradient(colors: [NSColor(srgbRed: 0.13, green: 0.20, blue: 0.38, alpha: 1),
                            NSColor(srgbRed: 0.33, green: 0.42, blue: 0.66, alpha: 1),
                            NSColor(srgbRed: 0.62, green: 0.60, blue: 0.80, alpha: 1)])?
            .draw(in: bounds, angle: 60)
    }
}

@available(macOS 26.0, *)
@MainActor
private final class GameDriver: NSObject, NSApplicationDelegate {
    private let output: URL
    private var server: SettingsServer?
    private var sidebars: [GameSidebar] = []
    private var voice: Timer?

    /// Small, because the controls are in a corner. Settings needs a larger window.
    private static let size = NSSize(width: 640, height: 240)
    private static let settingsSize = NSSize(width: 720, height: 590)

    init(output: URL) { self.output = output }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do { try await run() } catch { FileHandle.standardError.write(Data("\(error)\n".utf8)) }
            NSApp.terminate(nil)
        }
    }

    /// A Mac with common hardware, not the one that captures.
    private static var snapshot: SettingsSnapshot {
        let host = HostResources(logicalCores: 12, performanceCores: 8, memoryGiB: 32)
        func disk(_ name: String, _ capacity: Int) -> SettingsSnapshot.GuestDisk {
            .init(name: name, savedCapacityGiB: capacity, sizeGiB: capacity, neededCapacityGiB: 16,
                  availableCapacityGiB: 400, maximumCapacityGiB: 994)
        }
        let folder = "/Users/you/Pictures/VRChat"
        let saved = VMConfiguration(instance: "default", cpus: host.defaultCPUs, vcpuQoSEnabled: true,
                                    memoryGiB: host.defaultMemoryGiB, screenshotsFolder: folder, diskCapacityGiB: 64)
        return SettingsSnapshot(
            buildVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "", hardware: "Apple M2 Pro",
            host: host, disks: [disk("default", 64)], newDisk: disk("", 0), diskAddition: nil, saved: saved,
            cameraQuality: "balanced", audio: AudioSettings(), defaults: saved, defaultCameraQuality: "balanced", active: saved,
            diskExpansionFailed: false, screenshotsFolders: [folder], screenshotsUnavailable: false)
    }

    /// Writes the levels of a voice, as the VMM does (audio/src/levels.rs), until the program ends.
    private func speak(into path: String) {
        guard let page = fopen(path, "r+") else { return }
        voice = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            var now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            var level: Float = -20
            for offset in [0, 16] {
                fseek(page, offset, SEEK_SET)
                fwrite(&level, 4, 1, page)
                fwrite(&level, 4, 1, page)
                fwrite(&now, 8, 1, page)
            }
            for band in 0..<AudioLevels.bandCount {
                let place = Double(band) / Double(AudioLevels.bandCount - 1)
                // A few formants over a floor that falls toward the high end.
                var loudness = -62 - 14 * place
                for (center, width, height) in [(0.16, 0.07, 36.0), (0.38, 0.08, 33.0), (0.60, 0.09, 30.0), (0.82, 0.07, 20.0)] {
                    loudness = max(loudness, -62 + height * exp(-pow((place - center) / width, 2)))
                }
                var value = Float(loudness)
                fwrite(&value, 4, 1, page)
            }
            fflush(page)
        }
    }

    /// As the executor makes the game's window (gpu/executor/src/window.m).
    private func makeWindow(_ size: NSSize) -> (window: NSWindow, sidebar: GameSidebar) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        let game = PlainGame(frame: NSRect(origin: .zero, size: size))
        window.contentView = game
        let sidebar = GameSidebar(window: window, gameView: game, settingsSocket: server?.socketPath ?? "",
                                  openChanged: {}, activateLauncher: {})
        sidebars.append(sidebar)
        centerOnScreen(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        sidebar.updateBackdrop(withRed: 0.36, green: 0.42, blue: 0.64)
        return (window, sidebar)
    }

    private func run() async throws {
        let environment = ProcessInfo.processInfo.environment
        if let levels = environment["VFM_AUDIO_LEVELS"] { speak(into: levels) }
        let server = try SettingsServer { _ in SettingsReply(snapshot: Self.snapshot) }
        self.server = server
        try await Task.sleep(for: .seconds(0.5))

        let (window, sidebar) = makeWindow(Self.size)
        sidebar.showsButton = true
        sidebar.expandsButton = true
        try await Task.sleep(for: .seconds(2))
        await capture(window, in: output, "game-bar")
        sidebar.openSound()
        try await Task.sleep(for: .seconds(1.5))
        await capture(window, in: output, "game-sound")
        sidebar.isOpen = false
        try await Task.sleep(for: .seconds(1))
        sidebar.expandsButton = true
        try await Task.sleep(for: .seconds(1))
        sidebar.holdCamera()
        try await Task.sleep(for: .seconds(1))
        await capture(window, in: output, "game-camera")
        window.orderOut(nil)

        let other = makeWindow(Self.settingsSize)
        other.sidebar.openSettings()
        try await Task.sleep(for: .seconds(1.5))
        await capture(other.window, in: output, "game-settings")
    }
}

@available(macOS 26.0, *)
@main
private struct GameScreenshots {
    static func main() {
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["GUIDE_OUTPUT"] ?? ".")
        MainActor.assumeIsolated {
            let driver = GameDriver(output: output)
            NSApplication.shared.delegate = driver
            NSApp.setActivationPolicy(.regular)
            withExtendedLifetime(driver) { NSApplication.shared.run() }
        }
    }
}
