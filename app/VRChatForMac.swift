// SPDX-License-Identifier: MIT
import AppKit
import Darwin
import Metal
import SwiftUI

@MainActor
final class Runtime: ObservableObject {
    enum Startup {
        case inProgress, ready, failed
    }

    static let shared = Runtime()
    static let defaultCPUs = min(6, ProcessInfo.processInfo.activeProcessorCount)
    static let defaultMemoryGiB = max(2, min(24, Int(ProcessInfo.processInfo.physicalMemory / (2 << 30))))

    @AppStorage("workspace") private var savedWorkspace = ""
    @Published private(set) var workspace: URL
    @Published private(set) var startup = Startup.inProgress
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var status = "Preparing the virtual machine…"
    @Published private(set) var password: String?

    private var vm: Process?
    private var readiness: Task<Void, Never>?
    private var gameLaunch: Process?
    private var gameExitWatch: Task<Void, Never>?
    private var closeToken: Int32?
    private var windowReadyToken: Int32?
    private var gameActivationEvent: String?
    weak var splashWindow: NSWindow?
    private var shareMountFailed = false
    private var stopping = false
    private var quitPending = false
    private var quitAfterShutdown = false

    let hardware = MTLCreateSystemDefaultDevice()?.name ?? "Metal unavailable"
    let memoryGiB = ProcessInfo.processInfo.physicalMemory / (1 << 30)
    let logicalCores = ProcessInfo.processInfo.activeProcessorCount

    var log: URL { workspace.appending(path: "build/logs/app-vm.log") }
    private var launchLog: URL { workspace.appending(path: "build/logs/app-launch.log") }
    private var disk: URL { workspace.appending(path: "build/guest/system.img") }

    private init() {
        let inferred = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let preferences = UserDefaults.standard
        preferences.register(defaults: ["cpus": Self.defaultCPUs, "memoryGiB": Self.defaultMemoryGiB])
        let saved = preferences.string(forKey: "workspace")
        workspace = saved.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? inferred
    }

    func pickWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = workspace
        if panel.runModal() == .OK, let url = panel.url {
            workspace = url
            savedWorkspace = url.path
        }
    }

    func play() {
        guard !busy, gameLaunch == nil else { return }
        startup = .inProgress
        if running {
            launchGame()
            return
        }
        let preferences = UserDefaults.standard
        let share = preferences.string(forKey: "share") ?? ""
        if let vm {
            waitForGuest(vm, share: share)
            return
        }
        start(cpus: preferences.integer(forKey: "cpus"),
              memoryGiB: preferences.integer(forKey: "memoryGiB"), share: share)
    }

    private func start(cpus: Int, memoryGiB: Int, share: String) {
        let files = FileManager.default
        let required = ["build/bin/vfm-vmm", "build/guest/Image", "build/guest/system.img",
                        "build/guest/dev_ssh_key", "scripts/guest-ssh.sh", "scripts/guest-poweroff.sh",
                        "scripts/guest-launch-vrchat.sh"]
        if let missing = required.first(where: { !files.fileExists(atPath: workspace.appending(path: $0).path) }) {
            failStartup("Could not find \(missing). Check the project folder in Settings.")
            return
        }
        guard (1...logicalCores).contains(cpus), memoryGiB >= 2, memoryGiB <= Int(self.memoryGiB) - 2 else {
            failStartup("Choose a CPU count and memory size supported by this Mac in Settings.")
            return
        }
        if !share.isEmpty {
            var directory: ObjCBool = false
            guard files.fileExists(atPath: share, isDirectory: &directory), directory.boolValue else {
                failStartup("Choose an existing shared folder in Settings.")
                return
            }
        }
        busy = true
        status = "Checking the guest image…"
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        check.arguments = ["-t", "--", disk.path]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        check.terminationHandler = { [weak self] command in
            let inUse = command.terminationStatus == 0
            Task { @MainActor in
                guard let self else { return }
                if inUse {
                    self.failStartup("The guest disk is already open. Shut down the existing VM and try again.")
                    return
                }
                self.boot(cpus: cpus, memoryMiB: memoryGiB * 1024, share: share)
            }
        }
        do { try check.run() } catch { failStartup("Could not check the guest image.") }
    }

    private func boot(cpus: Int, memoryMiB: Int, share: String) {
        var arguments = ["--kernel", workspace.appending(path: "build/guest/Image").path,
                         "--disk", disk.path, "--cpus", String(cpus), "--ram-mib", String(memoryMiB),
                         "--dev-ssh", "--vnc"]
        if !share.isEmpty { arguments += ["--share", share] }
        do {
            let process = try command("build/bin/vfm-vmm", arguments, log: log)
            // The executor inherits these per-VM event names. They stay on the host.
            let session = "org.vfm.launcher.\(UUID().uuidString)"
            let closeEvent = "\(session).close"
            let windowReadyEvent = "\(session).window-ready"
            var token: Int32 = 0
            let result = notify_register_dispatch(closeEvent, &token, .main) { [weak self] receivedToken in
                MainActor.assumeIsolated {
                    if let self, self.closeToken == receivedToken { self.closeSession() }
                }
            }
            guard result == NOTIFY_STATUS_OK else {
                failStartup("Could not listen for game window close requests.")
                return
            }
            closeToken = token
            let readyResult = notify_register_dispatch(windowReadyEvent, &token, .main) { [weak self] receivedToken in
                MainActor.assumeIsolated {
                    guard let self, self.windowReadyToken == receivedToken, !self.stopping else { return }
                    self.startup = .ready
                    self.splashWindow?.orderOut(nil)
                    notify_post("\(windowReadyEvent).show")
                }
            }
            guard readyResult == NOTIFY_STATUS_OK else {
                cancelWindowEvents()
                failStartup("Could not listen for the game window.")
                return
            }
            windowReadyToken = token
            gameActivationEvent = "\(windowReadyEvent).activate"
            var environment = ProcessInfo.processInfo.environment
            environment["VFM_WINDOW_CLOSE_EVENT"] = closeEvent
            environment["VFM_WINDOW_READY_EVENT"] = windowReadyEvent
            process.environment = environment
            process.terminationHandler = { [weak self] process in
                let result = process.terminationStatus
                Task { @MainActor in self?.didStop(result) }
            }
            try process.run()
            vm = process
            ProcessInfo.processInfo.disableAutomaticTermination("The virtual machine is running.")
            waitForGuest(process, share: share)
        } catch {
            cancelWindowEvents()
            failStartup("Could not start the virtual machine. \(error.localizedDescription)")
        }
    }

    private func waitForGuest(_ process: Process, share: String) {
        busy = true
        status = "Starting the virtual machine…"
        readiness = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<60 {
                guard !Task.isCancelled, self.vm === process else { return }
                if await self.guestCommand("scripts/guest-ssh.sh", ["true"]) == 0 {
                    guard !Task.isCancelled, self.vm === process else { return }
                    let mounted = if share.isEmpty {
                        true
                    } else {
                        await self.guestCommand("scripts/guest-mount-share.sh", []) == 0
                    }
                    guard !Task.isCancelled, self.vm === process else { return }
                    self.running = true
                    self.busy = false
                    self.shareMountFailed = !mounted
                    self.password = self.desktopPassword()
                    self.launchGame()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled, self.vm === process else { return }
            self.failStartup("The virtual machine did not become ready. Check the VM log in Settings.")
        }
    }

    private func failStartup(_ message: String) {
        status = message
        busy = false
        startup = .failed
    }

    private func stop() {
        guard let process = vm, !stopping else { return }
        readiness?.cancel()
        cancelGameLaunch()
        stopping = true
        busy = true
        status = "Shutting down VRChat, Steam, and the VM…"
        Task { [weak self] in
            guard let self else { return }
            // Quit can arrive while the VM is still booting. Wait for SSH before asking it to shut down.
            if !self.running {
                for _ in 0..<30 {
                    guard self.vm === process else { return }
                    if await self.guestCommand("scripts/guest-ssh.sh", ["true"]) == 0 { break }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            guard self.vm === process else { return }
            let result = await self.guestCommand("scripts/guest-poweroff.sh", [])
            for _ in 0..<30 {
                guard self.vm === process else { return }
                try? await Task.sleep(for: .seconds(1))
            }
            guard self.vm === process else { return }
            self.failStartup(result == 0 ? "Still waiting for the virtual machine to power off."
                                         : "The virtual machine could not shut down. Check the VM log in Settings.")
            self.stopping = false
            if self.quitPending { NSApp.reply(toApplicationShouldTerminate: false); self.quitPending = false }
        }
    }

    private func didStop(_ result: Int32) {
        readiness?.cancel()
        readiness = nil
        cancelGameLaunch()
        cancelWindowEvents()
        vm = nil
        ProcessInfo.processInfo.enableAutomaticTermination("The virtual machine is running.")
        running = false
        stopping = false
        password = nil
        failStartup(result == 0 ? "The virtual machine stopped."
                                : "The virtual machine exited with status \(result). Check the VM log in Settings.")
        if quitPending {
            quitPending = false
            NSApp.reply(toApplicationShouldTerminate: true)
        } else if quitAfterShutdown {
            NSApp.terminate(nil)
        }
    }

    func closeSession() {
        // AppKit can wait in a modal run loop when terminate() is deferred.
        // Finish the asynchronous shutdown before initiating a programmatic quit.
        if vm != nil {
            quitAfterShutdown = true
            stop()
        } else {
            NSApp.terminate(nil)
        }
    }

    func requestQuit() -> NSApplication.TerminateReply {
        if vm != nil {
            quitPending = true
            stop()
            return .terminateLater
        }
        return .terminateNow
    }

    private func cancelGameLaunch() {
        if let gameLaunch, gameLaunch.isRunning { gameLaunch.terminate() }
        gameLaunch = nil
        gameExitWatch?.cancel()
        gameExitWatch = nil
    }

    private func cancelWindowEvents() {
        if let closeToken { notify_cancel(closeToken) }
        if let windowReadyToken { notify_cancel(windowReadyToken) }
        closeToken = nil
        windowReadyToken = nil
        gameActivationEvent = nil
    }

    func focusGameWindow() -> Bool {
        guard startup == .ready, !stopping, let gameActivationEvent else { return false }
        return notify_post(gameActivationEvent) == NOTIFY_STATUS_OK
    }

    private func launchGame() {
        do {
            let process = try command("scripts/guest-launch-vrchat.sh", [], log: launchLog)
            process.terminationHandler = { [weak self] process in
                let success = process.terminationStatus == 0
                Task { @MainActor in
                    guard let self, self.gameLaunch === process else { return }
                    self.gameLaunch = nil
                    if success && self.startup == .ready {
                        self.status = self.shareMountFailed
                            ? "VRChat is running. The shared folder could not be mounted." : "VRChat is running."
                    } else if success {
                        self.failStartup("VRChat's window did not open. Check the VM log in Settings.")
                    } else if self.startup == .ready {
                        self.status = "VRChat did not reach a world. Check the launch log in Settings."
                    } else {
                        self.failStartup("VRChat did not finish starting. Check Steam or the launch log in Settings.")
                    }
                }
            }
            try process.run()
            gameLaunch = process
            status = "Starting VRChat through Steam…"
            if gameExitWatch == nil, let vm { watchGameExit(in: vm) }
        } catch { failStartup("Could not start VRChat. \(error.localizedDescription)") }
    }

    private func watchGameExit(in process: Process) {
        gameExitWatch = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.vm === process {
                let waitForStart = self.startup == .ready ? "" : """
                    until pgrep -x VRChat.exe >/dev/null; do sleep 1; done

                    """
                // Stay connected from process start to exit, including while the splash is open.
                let result = await self.guestCommand("scripts/guest-ssh.sh", [waitForStart + """
                    while :; do
                        while pgrep -x VRChat.exe >/dev/null; do sleep 1; done
                        sleep 2
                        pgrep -x VRChat.exe >/dev/null || exit 0
                    done
                    """])
                guard !Task.isCancelled, self.vm === process else { return }
                if result == 0 {
                    self.closeSession()
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func openDesktop() {
        if let url = URL(string: "vnc://127.0.0.1:5905") { NSWorkspace.shared.open(url) }
    }

    func openLog(launch: Bool) {
        NSWorkspace.shared.activateFileViewerSelecting([launch ? launchLog : log])
    }

    var canConfigure: Bool { vm == nil && !busy }

    private func command(_ path: String, _ args: [String], log: URL? = nil) throws -> Process {
        let process = Process()
        process.executableURL = workspace.appending(path: path)
        process.currentDirectoryURL = workspace
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        if let log {
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            let descriptor = open(log.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw POSIXError(.EACCES) }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            _ = fchmod(descriptor, 0o600)
            process.standardOutput = output
            process.standardError = output
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        return process
    }

    private func guestCommand(_ path: String, _ arguments: [String]) async -> Int32 {
        await withCheckedContinuation { continuation in
            do {
                let process = try command(path, arguments)
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                try process.run()
            } catch { continuation.resume(returning: -1) }
        }
    }

    private func desktopPassword() -> String? {
        guard let handle = try? FileHandle(forReadingFrom: log),
              let data = try? handle.read(upToCount: 32768),
              let line = String(decoding: data, as: UTF8.self).split(separator: "\n")
                .first(where: { $0.hasPrefix("vfm-vmm: desktop:") }),
              let marker = line.range(of: ", password ") else { return nil }
        return String(line[marker.upperBound...])
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Runtime.shared.play()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if !NSApp.windows.contains(where: \.isVisible) {
            _ = Runtime.shared.focusGameWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        hasVisibleWindows || !Runtime.shared.focusGameWindow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Runtime.shared.requestQuit()
    }
}

private struct SplashWindowBinding: NSViewRepresentable {
    final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { Runtime.shared.splashWindow = window }
        }
    }

    func makeNSView(context: Context) -> WindowView { WindowView() }
    func updateNSView(_ view: WindowView, context: Context) {}
}

struct StartupSplash: View {
    @ObservedObject var runtime: Runtime
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "gamecontroller.fill")
                .font(.system(size: 38, weight: .medium))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("VRChat for Mac")
                .font(.system(size: 28, weight: .semibold))
            Text(runtime.status)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.updatesFrequently)
            if runtime.startup == .failed {
                HStack {
                    SettingsLink {
                        Text("Settings…")
                    }
                    if runtime.running {
                        Button("Open Steam Desktop", action: runtime.openDesktop)
                    }
                    Button("Try Again", action: runtime.play)
                        .keyboardShortcut(.defaultAction)
                }
                .controlSize(.large)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Starting VRChat for Mac")
            }
        }
        .padding(28)
        .frame(width: 440, height: 238)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(SplashWindowBinding())
        .onChange(of: runtime.startup, initial: true) { _, startup in
            if startup == .ready { dismissWindow(id: "startup") }
        }
        .onDisappear {
            if runtime.startup != .ready { runtime.closeSession() }
        }
    }
}

struct RuntimeSettings: View {
    @ObservedObject var runtime: Runtime
    @AppStorage("cpus") private var cpus = Runtime.defaultCPUs
    @AppStorage("memoryGiB") private var memoryGiB = Runtime.defaultMemoryGiB
    @AppStorage("share") private var share = ""

    var body: some View {
        Form {
            Section("Virtual machine") {
                LabeledContent("Mac", value: "\(runtime.hardware) · \(runtime.memoryGiB) GB")
                LabeledContent("Project folder") {
                    Button(runtime.workspace.lastPathComponent, action: runtime.pickWorkspace)
                        .help(runtime.workspace.path)
                        .disabled(!runtime.canConfigure)
                }
                Stepper("CPU cores: \(cpus)", value: $cpus, in: 1...runtime.logicalCores)
                    .disabled(!runtime.canConfigure)
                Stepper("Guest memory: \(memoryGiB) GB", value: $memoryGiB, in: 2...max(2, Int(runtime.memoryGiB) - 2))
                    .disabled(!runtime.canConfigure)
                LabeledContent("Shared folder") {
                    HStack {
                        Text(share.isEmpty ? "None" : URL(fileURLWithPath: share).lastPathComponent)
                        Button("Choose…", action: chooseShare)
                        if !share.isEmpty { Button("Clear") { share = "" } }
                    }
                    .disabled(!runtime.canConfigure)
                }
            }
            Section("Steam") {
                Button("Open Steam Desktop", action: runtime.openDesktop)
                    .disabled(!runtime.running || runtime.busy)
                if let password = runtime.password {
                    Button("Copy Desktop Password") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(password, forType: .string)
                    }
                }
            }
            Section {
                Text(runtime.status)
                HStack {
                    Button("VM Log") { runtime.openLog(launch: false) }
                    Button("Launch Log") { runtime.openLog(launch: true) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 400)
    }

    private func chooseShare() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "Choose a folder the Linux guest can read and write."
        if panel.runModal() == .OK, let url = panel.url { share = url.path }
    }
}

@main
struct VRChatForMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("VRChat for Mac", id: "startup") {
            StartupSplash(runtime: .shared)
        }
        .windowResizability(.contentSize)
        .windowStyle(.plain)
        .restorationBehavior(.disabled)
        .defaultWindowPlacement { content, context in
            let display = context.defaultDisplay.bounds
            let size = content.sizeThatFits(.unspecified)
            return WindowPlacement(
                CGPoint(x: display.midX - size.width / 2, y: display.midY - size.height / 2),
                size: size
            )
        }

        Settings {
            RuntimeSettings(runtime: .shared)
        }
    }
}
