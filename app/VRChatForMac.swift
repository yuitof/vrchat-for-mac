// SPDX-License-Identifier: MIT
import AppKit
import AVFoundation
import Darwin
import Metal
import SwiftUI

@MainActor
final class Runtime: ObservableObject {
    enum Startup {
        case inProgress, ready, failed
    }

    enum Milestone: Int, Comparable {
        case checkingLauncherFiles, checkingGuestImage, preparingVM, bootingVM, mountingShare
        case checkingInternet, installingSteam, waitingForSteam, waitingForSteamSignIn
        case restartingSteam, restoringSteamSignIn
        case checkingGame, installingGame, updatingGame, preparingRuntime, signingInAfterRestart
        case requestingGame, waitingForLaunchOptions
        case choosingDesktopMode, waitingForGameProcess, waitingForAgreement, initializingGame, waitingForWindow, ready

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        init?(launchProgress byte: UInt8) {
            switch byte {
            case UInt8(ascii: "N"): self = .checkingInternet
            case UInt8(ascii: "I"): self = .installingSteam
            case UInt8(ascii: "U"): self = .waitingForSteam
            case UInt8(ascii: "S"): self = .waitingForSteamSignIn
            case UInt8(ascii: "Q"): self = .restartingSteam
            case UInt8(ascii: "A"): self = .restoringSteamSignIn
            case UInt8(ascii: "C"): self = .checkingGame
            case UInt8(ascii: "H"): self = .installingGame
            case UInt8(ascii: "J"): self = .updatingGame
            case UInt8(ascii: "T"): self = .preparingRuntime
            case UInt8(ascii: "X"): self = .signingInAfterRestart
            case UInt8(ascii: "R"): self = .requestingGame
            case UInt8(ascii: "L"): self = .waitingForLaunchOptions
            case UInt8(ascii: "D"): self = .choosingDesktopMode
            case UInt8(ascii: "P"): self = .waitingForGameProcess
            case UInt8(ascii: "E"): self = .waitingForAgreement
            case UInt8(ascii: "W"): self = .initializingGame
            case UInt8(ascii: "F"): self = .waitingForWindow
            default: return nil
            }
        }

        var progress: Double {
            switch self {
            case .checkingLauncherFiles: 0.05
            case .checkingGuestImage: 0.10
            case .preparingVM: 0.16
            case .bootingVM: 0.25
            case .mountingShare: 0.35
            case .checkingInternet: 0.38
            case .installingSteam: 0.41
            case .waitingForSteam: 0.43
            case .waitingForSteamSignIn: 0.48
            case .restartingSteam: 0.49
            case .restoringSteamSignIn: 0.50
            case .checkingGame: 0.51
            case .installingGame, .updatingGame: 0.54
            case .preparingRuntime: 0.57
            case .signingInAfterRestart: 0.59
            case .requestingGame: 0.62
            case .waitingForLaunchOptions: 0.65
            case .choosingDesktopMode: 0.71
            case .waitingForGameProcess: 0.77
            case .waitingForAgreement: 0.80
            case .initializingGame: 0.84
            case .waitingForWindow: 0.93
            case .ready: 1
            }
        }

        var message: String {
            switch self {
            case .checkingLauncherFiles: "Checking launcher files and settings…"
            case .checkingGuestImage: "Checking that the guest disk is available…"
            case .preparingVM: "Starting the virtual machine…"
            case .bootingVM: "Waiting for the Linux guest…"
            case .mountingShare: "Mounting the shared folder…"
            case .checkingInternet: "Checking the VM’s connection to Steam…"
            case .installingSteam: "Installing Steam…"
            case .waitingForSteam: "Starting Steam and checking for client updates…"
            case .waitingForSteamSignIn, .restoringSteamSignIn, .signingInAfterRestart:
                "Sign in to Steam to continue."
            case .restartingSteam: "Restoring your Steam session…"
            case .checkingGame: "Checking the Windows build of VRChat…"
            case .installingGame: "Installing VRChat through Steam…"
            case .updatingGame: "Updating VRChat through Steam…"
            case .preparingRuntime: "Preparing Proton and FEX…"
            case .requestingGame: "Requesting VRChat through Steam…"
            case .waitingForLaunchOptions: "Waiting for Steam launch options…"
            case .choosingDesktopMode: "Selecting desktop mode…"
            case .waitingForGameProcess: "Waiting for VRChat to start…"
            case .waitingForAgreement: "Review VRChat’s agreement in Steam to continue."
            case .initializingGame: "Initializing VRChat…"
            case .waitingForWindow: "Waiting for the VRChat window…"
            case .ready: "VRChat window ready"
            }
        }

        var needsSignIn: Bool {
            self == .waitingForSteamSignIn || self == .restoringSteamSignIn || self == .signingInAfterRestart
        }
    }

    static let shared = Runtime()
    static let defaultCPUs = min(6, ProcessInfo.processInfo.activeProcessorCount)
    static let defaultMemoryGiB = max(2, min(24, Int(ProcessInfo.processInfo.physicalMemory / (2 << 30))))

    @AppStorage("workspace") private var savedWorkspace = ""
    @Published private(set) var workspace: URL
    @Published private(set) var startup = Startup.inProgress
    @Published private(set) var milestone = Milestone.checkingLauncherFiles
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var status = Milestone.checkingLauncherFiles.message

    private var vm: Process?
    private var cameraPermission: CameraPermission?
    private var readiness: Task<Void, Never>?
    private var gameLaunch: Process?
    private var launchProgress: FileHandle?
    private var gameExitWatch: Task<Void, Never>?
    private var closeToken: Int32?
    private var windowReadyToken: Int32?
    private var settingsToken: Int32?
    private var gameActivationEvent: String?
    weak var splashWindow: NSWindow?
    var splashScreenFrame: CGRect?
    private var settingsWindow: NSWindow?
    private var desktopWindow: SteamDesktopWindow?
    private var nativeSignInWindow: SteamSignInWindow?
    private var desktopPassword: String?
    private var signInPresentation: Task<Void, Never>?
    private var showingSignIn = false
    private var showingAgreement = false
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
    private var vmExecutable: URL { Bundle.main.bundleURL.appending(path: "Contents/MacOS/vfm-vmm") }
    private var gpuProvider: URL {
        Bundle.main.bundleURL.appending(path: "Contents/Frameworks/libvfm_gpu_provider.dylib")
    }

    private init() {
        let bundle = Bundle.main
        let inferred = bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let builtWorkspace = bundle.object(forInfoDictionaryKey: "VFMDefaultWorkspace") as? String
        let preferences = UserDefaults.standard
        preferences.register(defaults: ["cpus": Self.defaultCPUs, "memoryGiB": Self.defaultMemoryGiB])
        let workspacePath = preferences.string(forKey: "workspace") ?? builtWorkspace
        workspace = workspacePath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? inferred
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

    func showSettings() {
        let window: NSWindow
        if let settingsWindow {
            window = settingsWindow
        } else {
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 530, height: 500),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "VRChat Settings"
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 480, height: 400)
            window.contentView = NSHostingView(rootView: RuntimeSettings(runtime: self))
            window.center()
            settingsWindow = window
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func play() {
        guard !busy, gameLaunch == nil else { return }
        startup = .inProgress
        setMilestone(.checkingLauncherFiles)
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
        guard files.isExecutableFile(atPath: vmExecutable.path), files.fileExists(atPath: gpuProvider.path) else {
            failStartup("The app is missing its VM runtime. Rebuild VRChat.app.")
            return
        }
        let required = ["build/guest/Image", "build/guest/system.img",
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
        setMilestone(.checkingGuestImage)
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
        setMilestone(.preparingVM)
        var arguments = ["--kernel", workspace.appending(path: "build/guest/Image").path,
                         "--disk", disk.path, "--cpus", String(cpus), "--ram-mib", String(memoryMiB),
                         "--dev-ssh", "--vnc", "--gpu-provider", gpuProvider.path,
                         "--cmdline", "vfm.launcher"]
        if !share.isEmpty { arguments += ["--share", share] }
        do {
            let cameras = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
                mediaType: .video, position: .unspecified
            ).devices.filter(\.isConnected)
            let cameraPermission = cameras.isEmpty ? nil : try CameraPermission()
            if let cameraPermission {
                let quality = UserDefaults.standard.string(forKey: "cameraQuality") ?? "balanced"
                try cameraPermission.setQuality(quality)
                arguments += ["--camera-permission", cameraPermission.socketPath,
                              "--camera-settings", cameraPermission.qualityPath]
                for camera in cameras.prefix(10) {
                    arguments += ["--camera-device", "uid:\(camera.uniqueID)", camera.localizedName]
                }
            }
            let process = try command(vmExecutable, arguments, log: log)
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
                    self.setMilestone(.ready)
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
            let settingsResult = notify_register_dispatch("\(windowReadyEvent).settings", &token, .main) { [weak self] token in
                MainActor.assumeIsolated {
                    guard let self, self.settingsToken == token, !self.stopping else { return }
                    self.showSettings()
                }
            }
            guard settingsResult == NOTIFY_STATUS_OK else {
                cancelWindowEvents()
                failStartup("Could not listen for game settings requests.")
                return
            }
            settingsToken = token
            var environment = ProcessInfo.processInfo.environment
            let password = String((0..<8).map { _ in
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".randomElement()!
            })
            environment["VFM_VNC_PASSWORD"] = password
            environment["VFM_WINDOW_CLOSE_EVENT"] = closeEvent
            environment["VFM_WINDOW_READY_EVENT"] = windowReadyEvent
            process.environment = environment
            process.terminationHandler = { [weak self] process in
                let result = process.terminationStatus
                Task { @MainActor in self?.didStop(result) }
            }
            try process.run()
            desktopPassword = password
            self.cameraPermission = cameraPermission
            vm = process
            ProcessInfo.processInfo.disableAutomaticTermination("The virtual machine is running.")
            waitForGuest(process, share: share)
        } catch {
            cancelWindowEvents()
            failStartup("Could not start the virtual machine. \(error.localizedDescription)")
        }
    }

    func updateCameraQuality(_ quality: String) {
        do {
            try cameraPermission?.setQuality(quality)
        } catch {
            status = "Could not change camera quality. \(error.localizedDescription)"
        }
    }

    private func waitForGuest(_ process: Process, share: String) {
        busy = true
        setMilestone(.bootingVM)
        readiness = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<60 {
                guard !Task.isCancelled, self.vm === process else { return }
                if await self.guestCommand("scripts/guest-ssh.sh", ["true"]) == 0 {
                    guard !Task.isCancelled, self.vm === process else { return }
                    let mounted = if share.isEmpty {
                        true
                    } else {
                        await self.mountShare()
                    }
                    guard !Task.isCancelled, self.vm === process else { return }
                    self.running = true
                    self.busy = false
                    self.shareMountFailed = !mounted
                    self.launchGame()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled, self.vm === process else { return }
            self.failStartup("The virtual machine did not become ready. Check the VM log in Settings.")
        }
    }

    private func mountShare() async -> Bool {
        setMilestone(.mountingShare)
        return await guestCommand("scripts/guest-mount-share.sh", []) == 0
    }

    private func setMilestone(_ next: Milestone) {
        milestone = next
        status = next.message
        if next.needsSignIn {
            signInPresentation = Task { [weak self] in
                // Steam can show its sign-in window during session restoration.
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, self.startup == .inProgress,
                      self.milestone == next else { return }
                self.openSteam()
            }
        } else if next >= .restartingSteam {
            signInPresentation?.cancel()
            signInPresentation = nil
            closeNativeSignIn()
            if showingSignIn { closeDesktop() }
            if next == .waitingForAgreement {
                openDesktop()
            } else if next >= .initializingGame, showingAgreement {
                closeDesktop()
            }
        }
    }

    private func failStartup(_ message: String) {
        signInPresentation?.cancel()
        signInPresentation = nil
        status = message
        busy = false
        startup = .failed
    }

    private func stop() {
        guard let process = vm, !stopping else { return }
        readiness?.cancel()
        cancelGameLaunch()
        closeNativeSignIn()
        closeDesktop()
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
        cameraPermission = nil
        ProcessInfo.processInfo.enableAutomaticTermination("The virtual machine is running.")
        running = false
        stopping = false
        closeNativeSignIn()
        closeDesktop()
        desktopPassword = nil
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
        signInPresentation?.cancel()
        signInPresentation = nil
        launchProgress?.readabilityHandler = nil
        launchProgress = nil
        if let gameLaunch, gameLaunch.isRunning { gameLaunch.terminate() }
        gameLaunch = nil
        gameExitWatch?.cancel()
        gameExitWatch = nil
    }

    private func cancelWindowEvents() {
        if let closeToken { notify_cancel(closeToken) }
        if let windowReadyToken { notify_cancel(windowReadyToken) }
        if let settingsToken { notify_cancel(settingsToken) }
        closeToken = nil
        windowReadyToken = nil
        settingsToken = nil
        gameActivationEvent = nil
    }

    func focusGameWindow() -> Bool {
        guard startup == .ready, !stopping, let gameActivationEvent else { return false }
        return notify_post(gameActivationEvent) == NOTIFY_STATUS_OK
    }

    private func launchGame() {
        do {
            let process = try command("scripts/guest-launch-vrchat.sh", ["--progress"], log: launchLog)
            let progress = Pipe()
            process.standardOutput = progress
            let reader = progress.fileHandleForReading
            // The host script emits single-byte milestones on stdout and sends logs to stderr.
            reader.readabilityHandler = { [weak self] handle in
                let bytes = handle.availableData
                if bytes.isEmpty { handle.readabilityHandler = nil; return }
                guard let next = bytes.compactMap(Milestone.init(launchProgress:)).max() else { return }
                Task { @MainActor in
                    guard let self, self.launchProgress === handle, self.startup == .inProgress,
                          !self.stopping, self.milestone < next else { return }
                    self.setMilestone(next)
                    if next >= .requestingGame, self.gameExitWatch == nil, let vm = self.vm {
                        self.watchGameExit(in: vm)
                    }
                }
            }
            process.terminationHandler = { [weak self] process in
                let result = process.terminationStatus
                Task { @MainActor in
                    guard let self, self.gameLaunch === process else { return }
                    self.launchProgress?.readabilityHandler = nil
                    self.launchProgress = nil
                    self.gameLaunch = nil
                    if result == 0 && self.startup == .ready {
                        self.status = self.shareMountFailed
                            ? "VRChat is running. The shared folder could not be mounted." : "VRChat is running."
                    } else if result == 0 {
                        self.failStartup("VRChat's window did not open. Check the VM log in Settings.")
                    } else if result == 10 {
                        self.failStartup("Steam did not come online. Open Steam to finish signing in, then try again.")
                    } else if result == 11 {
                        self.failStartup("The virtual machine could not reach Steam. Check the connection and try again.")
                    } else if result == 12 {
                        self.failStartup("Steam could not start or finish installing. Check the launch log in Settings.")
                    } else if result == 13 {
                        self.failStartup("Steam could not prepare the Windows build of VRChat. Check Steam Downloads or the launch log.")
                    } else if result == 14 {
                        self.failStartup("Steam could not prepare Proton or FEX. Check Steam Downloads or the launch log.")
                    } else if result == 15 {
                        self.failStartup("The virtual machine could not resolve Steam’s update server. Check DNS and try again.")
                    } else if result == 16 {
                        self.failStartup("The virtual machine’s connection to Steam timed out. Try again.")
                    } else if result == 17 {
                        self.failStartup("The virtual machine could not verify Steam’s secure connection. Check the launch log.")
                    } else if result == 18 {
                        self.failStartup("The guest needs a launcher update. Check the launch log in Settings.")
                    } else if self.startup == .ready {
                        self.status = "VRChat did not reach a world. Check the launch log in Settings."
                    } else {
                        self.failStartup("VRChat did not finish starting. Check Steam or the launch log in Settings.")
                    }
                }
            }
            do { try process.run() } catch {
                reader.readabilityHandler = nil
                throw error
            }
            gameLaunch = process
            launchProgress = reader
            setMilestone(.checkingInternet)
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

    func openSteam() {
        guard running, !stopping else { return }
        guard startup == .inProgress, milestone == .waitingForSteamSignIn else {
            openDesktop()
            return
        }
        signInPresentation?.cancel()
        signInPresentation = nil
        if let nativeSignInWindow, nativeSignInWindow.window?.isVisible == true {
            nativeSignInWindow.showWindow(nil)
            return
        }
        if showingSignIn, desktopWindow?.window?.isVisible == true {
            openDesktop()
            return
        }
        do {
            let process = try command("scripts/guest-ssh.sh", ["/usr/libexec/vfm/steam-sign-in"])
            let window = try SteamSignInWindow(process: process) { [weak self] in
                self?.openDesktop()
            }
            nativeSignInWindow = window
            window.showWindow(nil)
        } catch {
            openDesktop()
        }
    }

    private func closeNativeSignIn() {
        nativeSignInWindow?.close()
        nativeSignInWindow = nil
    }

    func openDesktop() {
        guard running, !stopping, let desktopPassword else { return }
        closeNativeSignIn()
        signInPresentation?.cancel()
        signInPresentation = nil
        if desktopWindow == nil { desktopWindow = SteamDesktopWindow(password: desktopPassword) }
        showingSignIn = startup == .inProgress && milestone.needsSignIn
        showingAgreement = startup == .inProgress && milestone == .waitingForAgreement
        guard let desktopWindow else { return }
        desktopWindow.show(signIn: showingSignIn)
        if showingSignIn {
            focusSteamSignIn(in: desktopWindow)
        }
    }

    private func focusSteamSignIn(in desktop: SteamDesktopWindow) {
        guard let process = try? command("scripts/guest-launch-vrchat.sh", ["--sign-in-bounds"]) else { return }
        let output = Pipe()
        process.standardOutput = output
        process.terminationHandler = { [weak self, weak desktop] _ in
            // The script caps its output before it reaches this pipe.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            Task { @MainActor in
                guard let self, let desktop, self.desktopWindow === desktop, self.showingSignIn else { return }
                desktop.focusSignIn(geometry: String(decoding: data, as: UTF8.self))
            }
        }
        try? process.run()
    }

    private func closeDesktop() {
        desktopWindow?.close()
        desktopWindow = nil
        showingSignIn = false
        showingAgreement = false
    }

    func openLog(launch: Bool) {
        NSWorkspace.shared.activateFileViewerSelecting([launch ? launchLog : log])
    }

    var canConfigure: Bool { vm == nil && !busy }

    private func command(_ path: String, _ args: [String], log: URL? = nil) throws -> Process {
        try command(workspace.appending(path: path), args, log: log)
    }

    private func command(_ executable: URL, _ args: [String], log: URL? = nil) throws -> Process {
        let process = Process()
        process.executableURL = executable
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
            guard let window else { return }
            let runtime = Runtime.shared
            runtime.splashWindow = window

            // SwiftUI applies the initial placement after attaching the content view.
            DispatchQueue.main.async { [weak window] in
                guard let window, runtime.splashWindow === window else { return }
                window.setFrameAutosaveName("")
                guard window.isVisible,
                      let screenFrame = runtime.splashScreenFrame else { return }
                let frame = window.frame
                let origin = CGPoint(x: screenFrame.midX - frame.width / 2,
                                     y: screenFrame.midY - frame.height / 2)
                if frame.origin != origin { window.setFrameOrigin(origin) }
            }
        }
    }

    func makeNSView(context: Context) -> WindowView { WindowView() }
    func updateNSView(_ view: WindowView, context: Context) {}
}

struct StartupSplash: View {
    @ObservedObject var runtime: Runtime
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artworkIndex = 0

    private static let artwork = ["cover-art", "campfire", "treehouse"].compactMap { name in
        Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "SplashArtwork")
            .flatMap { NSImage(contentsOf: $0) }
    }

    var body: some View {
        Group {
            if runtime.startup == .failed {
                failureView
            } else {
                loadingView
            }
        }
        .frame(width: 440, height: 238)
        .background(SplashWindowBinding())
        .onChange(of: runtime.startup, initial: true) { _, startup in
            if startup == .ready { dismissWindow(id: "startup") }
        }
        .onDisappear {
            if runtime.startup != .ready { runtime.closeSession() }
        }
    }

    private var loadingView: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .bottom) {
                Color(red: 0.04, green: 0.10, blue: 0.17)
                if Self.artwork.isEmpty {
                    Text("VRChat")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ForEach(Self.artwork.indices, id: \.self) { index in
                    Image(nsImage: Self.artwork[index])
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                        .opacity(index == artworkIndex ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.6), value: artworkIndex)
                        .accessibilityHidden(true)
                }
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.55),
                    .init(color: .black.opacity(0.23), location: 0.68),
                    .init(color: .black.opacity(0.77), location: 0.86),
                    .init(color: .black.opacity(0.95), location: 1),
                ], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)

                VStack(spacing: 6) {
                    loadingBar(width: size.width * 0.15)
                    Text(runtime.status)
                        .font(.system(size: 7.5))
                        .foregroundStyle(Color(red: 0.66, green: 0.73, blue: 0.80))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.updatesFrequently)
                    HStack {
                        if runtime.running && runtime.milestone >= .waitingForSteam {
                            Button(runtime.milestone.needsSignIn ? "Open Steam Sign-In" : "Open Steam Desktop",
                                   action: runtime.openSteam)
                        }
                        Button("Settings…", action: runtime.showSettings)
                            .keyboardShortcut(",", modifiers: .command)
                        Button("Cancel", action: runtime.closeSession)
                            .keyboardShortcut("q", modifiers: .command)
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, size.height * 0.068)
            }
        }
        .task {
            artworkIndex = 0
            guard Self.artwork.count > 1 else { return }
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(8))
                    try Task.checkCancellation()
                    artworkIndex = (artworkIndex + 1) % Self.artwork.count
                }
            } catch {
                // The loading view disappeared or was replaced by the failure view.
            }
        }
    }

    private func loadingBar(width: CGFloat) -> some View {
        let fill = Color(red: 0.73, green: 0.95, blue: 0.99)
        return ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.38))
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.6) / 2.6
                let fillWidth = width * runtime.milestone.progress
                Capsule()
                    .fill(fill)
                    .overlay(alignment: .leading) {
                        if !reduceMotion {
                            LinearGradient(colors: [.clear, .white.opacity(0.8), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: 16)
                                .offset(x: (fillWidth + 16) * phase - 16)
                        }
                    }
                    .frame(width: fillWidth, height: 2)
                    .clipShape(Capsule())
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.65), value: runtime.milestone)
            }
        }
        .frame(width: width, height: 2)
        .accessibilityHidden(true)
    }

    private var failureView: some View {
        VStack(spacing: 16) {
            Image(systemName: "gamecontroller.fill")
                .font(.system(size: 38, weight: .medium))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("VRChat")
                .font(.system(size: 28, weight: .semibold))
            Text(runtime.status)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.updatesFrequently)
            HStack {
                Button("Settings…", action: runtime.showSettings)
                    .keyboardShortcut(",", modifiers: .command)
                if runtime.running {
                    Button("Open Steam Desktop", action: runtime.openDesktop)
                }
                Button("Try Again", action: runtime.play)
                    .keyboardShortcut(.defaultAction)
                Button("Quit", action: runtime.closeSession)
                    .keyboardShortcut("q", modifiers: .command)
            }
            .controlSize(.large)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct RuntimeSettings: View {
    @ObservedObject var runtime: Runtime
    @AppStorage("cpus") private var cpus = Runtime.defaultCPUs
    @AppStorage("memoryGiB") private var memoryGiB = Runtime.defaultMemoryGiB
    @AppStorage("share") private var share = ""
    @AppStorage("cameraQuality") private var cameraQuality = "balanced"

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
            Section("Webcam") {
                Picker("Camera quality", selection: $cameraQuality) {
                    Text("Low (240 × 180, 10 fps)").tag("low")
                    Text("Balanced (320 × 240, 15 fps)").tag("balanced")
                    Text("High (400 × 300, 15 fps)").tag("high")
                }
                .onChange(of: cameraQuality) { _, quality in
                    runtime.updateCameraQuality(quality)
                }
                Text("Quality changes apply while VRChat is running. Choose your camera in VRChat.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Steam") {
                Button("Open Steam Desktop", action: runtime.openDesktop)
                    .disabled(!runtime.running || runtime.busy)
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
        Window("VRChat", id: "startup") {
            StartupSplash(runtime: .shared)
        }
        .windowResizability(.contentSize)
        .windowStyle(.plain)
        .restorationBehavior(.disabled)
        .defaultWindowPlacement { content, context in
            let display = context.defaultDisplay
            let size = content.sizeThatFits(.unspecified)
            let frame = splashScreen(for: display)?.frame
            Runtime.shared.splashScreenFrame = frame
            guard let frame else { return WindowPlacement(size: size) }

            // SwiftUI flips the requested y using the selected display's local bounds.
            let position = CGPoint(x: frame.midX - size.width / 2,
                                   y: display.bounds.maxY - frame.midY - size.height / 2)
            return WindowPlacement(position, size: size)
        }
    }

    private func splashScreen(for display: DisplayProxy) -> NSScreen? {
        let screens = NSScreen.screens
        let focused = NSScreen.main ?? screens.first
        let matchingSize = screens.filter { $0.frame.size == display.bounds.size }
        let matchingVisibleRect = matchingSize.filter { screen in
            let frame = screen.frame
            let visible = screen.visibleFrame
            let localVisible = CGRect(
                x: visible.minX - frame.minX,
                y: frame.maxY - visible.maxY,
                width: visible.width,
                height: visible.height
            )
            return localVisible == display.visibleRect
        }
        let candidates = matchingVisibleRect.isEmpty ? matchingSize : matchingVisibleRect
        return candidates.first { $0.frame == focused?.frame } ?? candidates.first ?? focused
    }
}
