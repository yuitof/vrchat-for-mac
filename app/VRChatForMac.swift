// SPDX-License-Identifier: MIT
import AppKit
import AVFoundation
import Darwin
import Metal
import SwiftUI

@MainActor
final class Runtime: NSObject, ObservableObject, NSWindowDelegate, SettingsActions {
    enum Startup {
        case inProgress, ready, failed
    }

    enum Milestone: Int, Comparable {
        case finishingPreviousSession
        case checkingForUpdates, updatingApp
        case checkingLauncherFiles, checkingGuestImage, preparingVM, bootingVM, expandingDisk, mountingScreenshots
        case clearingCache
        case checkingInternet, installingSteam, waitingForSteam, waitingForSteamSignIn
        case restartingSteam, restoringSteamSignIn
        case checkingAgreement, waitingForAgreement, preparingRuntime
        case checkingGame, installingGame, updatingGame, signingInAfterRestart
        case requestingGame, waitingForLaunchOptions
        case choosingDesktopMode, waitingForGameProcess, initializingGame, waitingForWindow, ready
        case signingOutOfSteam

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        init?(launchProgress byte: UInt8) {
            switch byte {
            case UInt8(ascii: "N"): self = .checkingInternet
            case UInt8(ascii: "I"): self = .installingSteam
            case UInt8(ascii: "U"): self = .waitingForSteam
            case UInt8(ascii: "S"): self = .waitingForSteamSignIn
            case UInt8(ascii: "Q"): self = .restartingSteam
            case UInt8(ascii: "A"): self = .restoringSteamSignIn
            case UInt8(ascii: "G"): self = .checkingAgreement
            case UInt8(ascii: "C"): self = .checkingGame
            case UInt8(ascii: "H"): self = .installingGame
            case UInt8(ascii: "J"): self = .updatingGame
            case UInt8(ascii: "T"): self = .preparingRuntime
            case UInt8(ascii: "X"): self = .signingInAfterRestart
            case UInt8(ascii: "R"): self = .requestingGame
            case UInt8(ascii: "L"): self = .waitingForLaunchOptions
            case UInt8(ascii: "D"): self = .choosingDesktopMode
            case UInt8(ascii: "P"): self = .waitingForGameProcess
            case UInt8(ascii: "W"): self = .initializingGame
            case UInt8(ascii: "F"): self = .waitingForWindow
            default: return nil
            }
        }

        var progress: Double {
            switch self {
            case .finishingPreviousSession, .checkingForUpdates: 0.02
            case .updatingApp: 0.04
            case .checkingLauncherFiles: 0.05
            case .checkingGuestImage: 0.10
            case .preparingVM: 0.16
            case .bootingVM: 0.25
            case .expandingDisk: 0.30
            case .mountingScreenshots: 0.35
            case .clearingCache: 0.36
            case .checkingInternet: 0.38
            case .installingSteam: 0.41
            case .waitingForSteam: 0.43
            case .waitingForSteamSignIn: 0.48
            case .restartingSteam: 0.49
            case .restoringSteamSignIn: 0.50
            case .checkingAgreement: 0.51
            case .waitingForAgreement: 0.54
            case .preparingRuntime: 0.57
            case .checkingGame: 0.60
            case .installingGame, .updatingGame: 0.64
            case .signingInAfterRestart: 0.66
            case .requestingGame: 0.69
            case .waitingForLaunchOptions: 0.72
            case .choosingDesktopMode: 0.75
            case .waitingForGameProcess: 0.80
            case .initializingGame: 0.84
            case .waitingForWindow: 0.93
            case .ready: 1
            case .signingOutOfSteam: 0.95
            }
        }

        var message: String {
            switch self {
            case .finishingPreviousSession: "Finishing the previous session. VRChat will open automatically."
            case .checkingForUpdates: "Checking for updates…"
            case .updatingApp: "Updating VRChat for Mac…"
            case .checkingLauncherFiles: "Checking launcher files and settings…"
            case .checkingGuestImage: "Checking that the guest disk is available…"
            case .preparingVM: "Starting the virtual machine…"
            case .bootingVM: "Waiting for the Linux guest…"
            case .expandingDisk: "Applying the virtual disk capacity…"
            case .mountingScreenshots: "Preparing the screenshots folder…"
            case .clearingCache: "Clearing VRChat’s cache…"
            case .checkingInternet: "Checking the VM’s connection to Steam…"
            case .installingSteam: "Installing Steam…"
            case .waitingForSteam: "Starting Steam and checking for client updates…"
            case .waitingForSteamSignIn, .restoringSteamSignIn, .signingInAfterRestart:
                "Sign in to Steam to continue."
            case .restartingSteam: "Restoring your Steam session…"
            case .checkingAgreement: "Checking VRChat’s terms and policies with Steam…"
            case .waitingForAgreement: "Review VRChat’s agreement to continue."
            case .checkingGame: "Checking the Windows build of VRChat…"
            case .installingGame: "Installing VRChat through Steam…"
            case .updatingGame: "Updating VRChat through Steam…"
            case .preparingRuntime: "Preparing Proton and FEX…"
            case .requestingGame: "Requesting VRChat through Steam…"
            case .waitingForLaunchOptions: "Waiting for Steam launch options…"
            case .choosingDesktopMode: "Selecting desktop mode…"
            case .waitingForGameProcess: "Waiting for VRChat to start…"
            case .initializingGame: "Initializing VRChat…"
            case .waitingForWindow: "Waiting for the VRChat window…"
            case .ready: "VRChat window ready"
            case .signingOutOfSteam: "Signing out of Steam…"
            }
        }

        var needsSignIn: Bool {
            self == .waitingForSteamSignIn || self == .restoringSteamSignIn || self == .signingInAfterRestart
        }
    }

    static let shared = Runtime()
    static let defaultScreenshotsFolder = Screenshot.defaultFolder

    /// Set when the user starts VRChat from the first-run Settings window.
    private static let completedFirstRunSetupKey = "completedFirstRunSetup"
    /// Release builds look for a newer release at each launch unless this is false (ADR-0033).
    private static let checkForUpdatesKey = "checkForUpdatesAtLaunch"
    /// Each launch checks once, before the VM starts.
    private var updateCheckDone = false
    /// Each launch compares the guest disk's system with this app once (ADR-0049).
    private var diskSystemCheckDone = false
    private var updater: Process?
    private let guestDisks = GuestDisks(log: Runtime.logs.appending(path: "app-add-disk.log"))
    /// Asks whether to delete a disk.
    private var deletionAlert: NSAlert?

    @Published private(set) var savedConfiguration: VMConfiguration
    static let defaultCameraQuality = "balanced"
    private static let cameraQualities: Set = ["low", "balanced", "high"]
    @Published private(set) var savedCameraQuality: String
    @Published private(set) var savedAudio: AudioSettings
    // Each launch uses the saved configuration at the time it starts.
    private var launchConfiguration: VMConfiguration
    /// Settings is open before the first launch and the VM has not started.
    @Published private(set) var firstRunSetup = false {
        didSet { updateSplashVisibility() }
    }
    @Published private(set) var startup = Startup.inProgress {
        didSet {
            updateSplashVisibility()
            updatePlaying()
        }
    }
    @Published private(set) var milestone = Milestone.checkingLauncherFiles
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var diskExpansionFailed = false
    @Published private(set) var screenshotsUnavailable = false
    @Published private(set) var status = Milestone.checkingLauncherFiles.message

    private var vm: Process?
    private var cameraPermission: CameraPermission?
    private var audioFile: AudioSettingsFile?
    /// Answers the game window's sidebar while the virtual machine runs.
    private var settingsServer: SettingsServer?
    private static let maximumScreenshotsFolders = 8
    /// The default folder, the saved one and those the user chose in this launcher's panel, if they
    /// still exist. The sidebar lists them and can save no others.
    private var screenshotsFolders: [String] {
        Screenshot.folders(.standard)
    }
    private weak var folderPanel: NSOpenPanel?
    private let widgets = WidgetExport()
    /// The game is open from its first window until it closes or restarts, or the VM shuts down.
    private func updatePlaying() { widgets.setPlaying(startup == .ready && !stopping) }
    private var missionControl: MissionControlObserver?
    private var readiness: Task<Void, Never>?
    private var gameLaunch: Process?
    private var launchProgress: FileHandle?
    private var launchInput: FileHandle?
    private var launchOutput = Data()
    private var gameExitWatch: Task<Void, Never>?
    private var closeToken: Int32?
    private var windowReadyToken: Int32?
    private var gameDockHandoffDeadline = DispatchTime(uptimeNanoseconds: 0)
    private var settingsToken: Int32?
    private var clearCacheToken: Int32?
    private var steamSignOutToken: Int32?
    private var uninstallToken: Int32?
    private var logTokens: [Int32] = []
    private var gameActivationEvent: String?
    weak var splashWindow: NSWindow? {
        didSet {
            guard oldValue !== splashWindow else { return }
            let notifications = NotificationCenter.default
            if let oldValue {
                notifications.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: oldValue)
                notifications.removeObserver(self, name: NSWindow.willCloseNotification, object: oldValue)
            }
            splashDisplayID = nil
            if let splashWindow {
                notifications.addObserver(self, selector: #selector(splashDidChangeScreen(_:)),
                                          name: NSWindow.didChangeScreenNotification, object: splashWindow)
                notifications.addObserver(self, selector: #selector(splashWillClose(_:)),
                                          name: NSWindow.willCloseNotification, object: splashWindow)
            }
            updateSplashVisibility()
        }
    }
    private var splashDisplayID: CGDirectDisplayID?
    private var splashCenteringPending = false
    /// The splash is ordered out, not dismissed, while a sign-in or agreement window covers startup.
    private(set) var splashHiddenForReview = false
    private var settingsWindow: NSWindow?
    private var startupFailure: (title: String, message: String)?
    private var startupAlertPending = false
    private var nativeSignInWindow: SteamSignInWindow? {
        didSet { updateSplashVisibility() }
    }
    private var agreementWindow: SteamAgreementWindow? {
        didSet { updateSplashVisibility() }
    }
    private var signInPresentation: Task<Void, Never>?
    private var stopping = false {
        didSet {
            updateSplashVisibility()
            updatePlaying()
        }
    }
    private var quitPending = false
    private var quitAfterShutdown = false
    private var reopenAfterShutdown = false
    private var forceStartupShutdown = false
    private var signingOutOfSteam = false
    private var uninstalling = false
    private var uninstallAlert: NSAlert?

    /// Set by scripts/build-app.sh: a release's version, or the last release and the commit.
    private static let buildVersion = Bundle.main.object(forInfoDictionaryKey: "VFMBuildVersion") as? String
        ?? ReleaseCheck.appVersion
    let hardware = MTLCreateSystemDefaultDevice()?.name ?? "Metal unavailable"
    let host = HostResources.current
    private static let defaultVcpuQoSEnabled = true
    private static let bytesPerGiB: Int64 = 1 << 30
    private static let lowStorageGiB: Int64 = 20
    /// Steam needed up to 3.4 GiB to update VRChat, Proton and its runtime together.
    private static let lowGuestStorageMiB = 3 << 10
    /// The low-storage warning is shown once per launcher session.
    private var warnedAboutStorage = false

    private let workspace = Installer.workspace
    private static let logs = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Logs/VRChat for Mac", directoryHint: .isDirectory)
    var log: URL { Self.logs.appending(path: "app-vm.log") }
    var launchLog: URL { Self.logs.appending(path: "app-launch.log") }
    private var updateLog: URL { Self.logs.appending(path: "app-update.log") }
    private let applicationSupport = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/VRChat for Mac")
    private var instances: URL { applicationSupport.appending(path: "Instances", directoryHint: .isDirectory) }
    static let defaultInstance = "default"
    private var instance: URL { instances.appending(path: launchConfiguration.instance, directoryHint: .isDirectory) }
    private var disk: URL { instance.appending(path: "system.img") }
    private var sshKey: URL { instance.appending(path: "ssh/id_ed25519") }
    private var vmExecutable: URL { Bundle.main.bundleURL.appending(path: "Contents/MacOS/vfm-vmm") }
    private var gpuProvider: URL {
        Bundle.main.bundleURL.appending(path: "Contents/Frameworks/libvfm_gpu_provider.dylib")
    }

    private override init() {
        let preferences = UserDefaults.standard
        let host = HostResources.current
        preferences.register(defaults: [
            "cpus": host.defaultCPUs,
            "memoryGiB": host.defaultMemoryGiB,
            "vcpuQoSEnabled": Self.defaultVcpuQoSEnabled,
        ])
        // A value saved on another Mac may exceed this one: use the nearest value this Mac allows.
        let configuration = VMConfiguration(
            instance: preferences.string(forKey: "instance") ?? Self.defaultInstance,
            cpus: host.cpuRange.clamp(preferences.integer(forKey: "cpus")),
            vcpuQoSEnabled: preferences.bool(forKey: "vcpuQoSEnabled"),
            memoryGiB: host.memoryRange.clamp(preferences.integer(forKey: "memoryGiB")),
            screenshotsFolder: preferences.string(forKey: "screenshotsFolder") ?? Self.defaultScreenshotsFolder,
            diskCapacityGiB: 0
        )
        launchConfiguration = configuration
        savedConfiguration = configuration
        savedCameraQuality = preferences.string(forKey: "cameraQuality") ?? Self.defaultCameraQuality
        savedAudio = .load(from: preferences)
        super.init()
        adoptSharedCapacity()
        savedConfiguration.diskCapacityGiB = savedCapacityGiB(configuration.instance)
        // The installer finished it after the launcher had quit.
        if let coming = preferences.string(forKey: Self.comingDiskKey), Self.validInstanceName(coming),
           isDisk(diskURL(coming)) { useDisk(coming) }
        launchConfiguration = savedConfiguration
        guestDisks.useDisk = { [weak self] in self?.useDisk($0) }
    }

    /// The disk that is being created, if it is to be used when it is ready.
    private static let comingDiskKey = "comingDisk"

    private func useDisk(_ name: String) {
        UserDefaults.standard.removeObject(forKey: Self.comingDiskKey)
        UserDefaults.standard.set(name, forKey: "instance")
        savedConfiguration.instance = name
        savedConfiguration.diskCapacityGiB = savedCapacityGiB(name)
    }

    /// Earlier versions saved one capacity for all disks. The chosen disk keeps it.
    private func adoptSharedCapacity() {
        let key = "diskCapacityGiB", preferences = UserDefaults.standard
        let capacity = preferences.integer(forKey: key), instance = savedConfiguration.instance
        guard capacity > 0, Self.validInstanceName(instance), isDisk(diskURL(instance)) else { return }
        do {
            try saveCapacity(capacity, of: instance)
            preferences.removeObject(forKey: key)
        } catch {
            NSLog("Could not move the maximum data capacity to its guest disk. %@", error.localizedDescription)
        }
    }

    private func capacityURL(_ name: String) -> URL { diskURL(name).deletingLastPathComponent().appending(path: "capacity") }

    /// The capacity that was chosen for a disk, or 0. It is next to the disk, so it goes where the disk goes.
    private func savedCapacityGiB(_ name: String) -> Int {
        guard let text = try? String(contentsOf: capacityURL(name), encoding: .utf8),
              let capacity = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), capacity > 0 else { return 0 }
        return (SettingsSnapshot.GuestDisk.minimumCapacityGiB...1 << 20).clamp(capacity)
    }

    private func saveCapacity(_ capacity: Int, of name: String) throws {
        try "\(capacity)\n".write(to: capacityURL(name), atomically: true, encoding: .utf8)
    }

    var activeConfiguration: VMConfiguration? { vm != nil || busy ? launchConfiguration : nil }

    /// Instance folders that hold a guest disk, with the default first.
    var availableInstances: [String] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: instances, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return folders.map(\.lastPathComponent)
            .filter { Self.validInstanceName($0) && isDisk(diskURL($0)) }
            .sorted { $0 != $1 && ($0 == Self.defaultInstance || ($1 != Self.defaultInstance && $0 < $1)) }
    }

    static func validInstanceName(_ name: String) -> Bool { SettingsSnapshot.GuestDisk.isValidName(name) }

    private func diskURL(_ name: String) -> URL {
        instances.appending(path: name, directoryHint: .isDirectory).appending(path: "system.img")
    }

    private func isDisk(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    private func diskSizeGiB(_ name: String) -> Int {
        let bytes = Int64((try? diskURL(name).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        return Int(bytes / Self.bytesPerGiB + (bytes % Self.bytesPerGiB == 0 ? 0 : 1))
    }

    /// What the disk's files take on this Mac.
    private func diskUsage(_ name: String) -> Int64 {
        Int64((try? diskURL(name).resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }

    /// The free space of the volume that holds the disk, with what macOS can clear for it.
    private func freeSpace(_ name: String) -> Int64? {
        let values = volumeValues(name, [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // Some volumes do not have the first one.
        if let free = values?.volumeAvailableCapacityForImportantUsage, free > 0 { return free }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Of the volume that holds the disk, or would hold a new one.
    private func volumeValues(_ name: String, _ keys: Set<URLResourceKey>) -> URLResourceValues? {
        [diskURL(name), instances, FileManager.default.homeDirectoryForCurrentUser].lazy
            .compactMap { try? $0.resourceValues(forKeys: keys) }.first
    }

    /// The limits of a disk. Linux, Steam and VRChat take 10 GiB without VRChat's cache, and the files
    /// need 4 GiB more for updates and new worlds. The disk is sparse and grows as data is written.
    private func guestDisk(_ name: String) -> SettingsSnapshot.GuestDisk {
        typealias Disk = SettingsSnapshot.GuestDisk
        let usage = diskUsage(name)
        let needed = max(Disk.minimumCapacityGiB, Int((usage + Self.bytesPerGiB - 1) / Self.bytesPerGiB) + 4)
        let total = volumeValues(name, [.volumeTotalCapacityKey])?.volumeTotalCapacity
        let maximum = max(needed, total.map { Int(Int64($0) / Self.bytesPerGiB) } ?? 0)
        let available = freeSpace(name).map { min(maximum, Int((usage + $0) / Self.bytesPerGiB)) } ?? maximum
        // The disk's own size, unless the Mac has no space for it.
        let size = diskSizeGiB(name)
        let unsaved = size > available ? min(size, Disk.recommendedCapacityGiB(needed: needed, available: available)) : size
        return Disk(name: name, savedCapacityGiB: savedCapacityGiB(name), sizeGiB: unsaved, neededCapacityGiB: needed,
                    availableCapacityGiB: available, maximumCapacityGiB: maximum)
    }

    /// What the files can take in this session.
    private var launchCapacityGiB: Int {
        launchConfiguration.diskCapacityGiB > 0
            ? launchConfiguration.diskCapacityGiB : guestDisk(launchConfiguration.instance).sizeGiB
    }

    var settingsSnapshot: SettingsSnapshot {
        let available = availableInstances
        let saved = savedConfiguration
        let disks = available.contains(saved.instance) ? available : [saved.instance] + available
        return SettingsSnapshot(
            buildVersion: Self.buildVersion,
            hardware: hardware,
            host: host,
            disks: disks.map(guestDisk),
            // No disk has an empty name.
            newDisk: guestDisk(""),
            diskAddition: guestDisks.addition,
            saved: saved,
            cameraQuality: savedCameraQuality,
            audio: savedAudio,
            defaults: defaultConfiguration,
            defaultCameraQuality: Self.defaultCameraQuality,
            active: activeConfiguration,
            diskExpansionFailed: diskExpansionFailed,
            screenshotsFolders: screenshotsFolders,
            screenshotsUnavailable: screenshotsUnavailable
        )
    }

    func settingsError(_ configuration: VMConfiguration) -> String? {
        if let message = configurationError(configuration) { return message }
        if configuration.instance != savedConfiguration.instance, !isDisk(diskURL(configuration.instance)) {
            return "Choose a guest disk in Application Support."
        }
        let disk = guestDisk(configuration.instance)
        if configuration.diskCapacityGiB != disk.savedCapacityGiB,
           let warning = disk.fitting(configuration.diskCapacityGiB).warning {
            return "\(warning). Choose another maximum data capacity."
        }
        return nil
    }

    /// The settings a new installation has on this Mac, for the saved disk.
    private var defaultConfiguration: VMConfiguration {
        VMConfiguration(
            instance: savedConfiguration.instance,
            cpus: host.defaultCPUs,
            vcpuQoSEnabled: Self.defaultVcpuQoSEnabled,
            memoryGiB: host.defaultMemoryGiB,
            screenshotsFolder: Self.defaultScreenshotsFolder,
            diskCapacityGiB: savedConfiguration.diskCapacityGiB
        )
    }

    func apply(_ configuration: VMConfiguration, cameraQuality: String, audio: AudioSettings) -> String? {
        if let message = settingsError(configuration) { return message }
        guard Self.cameraQualities.contains(cameraQuality) else { return "Choose a camera quality." }
        guard audio.isValid else { return "Choose a sound level in its range." }
        // First, because only this can fail.
        if configuration.diskCapacityGiB != savedCapacityGiB(configuration.instance) {
            do { try saveCapacity(configuration.diskCapacityGiB, of: configuration.instance) } catch {
                return "Could not save the maximum data capacity. \(error.localizedDescription)"
            }
        }
        let preferences = UserDefaults.standard
        // A default value is stored as no value, so a later default (another Mac, a new release) applies.
        func store<Value: Equatable>(_ key: String, _ value: Value, default defaultValue: Value) {
            if value == defaultValue {
                preferences.removeObject(forKey: key)
            } else {
                preferences.set(value, forKey: key)
            }
        }
        if cameraQuality != savedCameraQuality {
            // Write the live setting before saving any preferences so a failure leaves the draft intact.
            do {
                try cameraPermission?.setQuality(cameraQuality)
            } catch {
                return "Could not change camera quality. \(error.localizedDescription)"
            }
            store("cameraQuality", cameraQuality, default: Self.defaultCameraQuality)
            savedCameraQuality = cameraQuality
        }
        if audio != savedAudio {
            do {
                try audioFile?.write(audio)
            } catch {
                return "Could not change the audio settings. \(error.localizedDescription)"
            }
            audio.save(to: preferences)
            savedAudio = audio
        }
        if configuration.instance != savedConfiguration.instance {
            store("instance", configuration.instance, default: Self.defaultInstance)
            preferences.removeObject(forKey: Self.comingDiskKey)
        }
        if configuration.cpus != savedConfiguration.cpus {
            store("cpus", configuration.cpus, default: host.defaultCPUs)
        }
        if configuration.vcpuQoSEnabled != savedConfiguration.vcpuQoSEnabled {
            store("vcpuQoSEnabled", configuration.vcpuQoSEnabled, default: Self.defaultVcpuQoSEnabled)
        }
        if configuration.memoryGiB != savedConfiguration.memoryGiB {
            store("memoryGiB", configuration.memoryGiB, default: host.defaultMemoryGiB)
        }
        if configuration.screenshotsFolder != savedConfiguration.screenshotsFolder {
            store("screenshotsFolder", configuration.screenshotsFolder, default: Self.defaultScreenshotsFolder)
        }
        savedConfiguration = configuration
        return nil
    }

    /// Opens Settings in front, centered on `screen` when it was closed: the game window's
    /// display when the game asks, otherwise the splash's display or the primary display.
    func showSettings(on screen: NSScreen? = nil) {
        let window: NSWindow
        let wasVisible = settingsWindow?.isVisible == true
        if let settingsWindow {
            window = settingsWindow
            if !window.isVisible {
                window.contentView = NSHostingView(rootView: RuntimeSettings(runtime: self, guestDisks: guestDisks))
            }
        } else {
            window = LauncherSettingsWindow(
                contentRect: NSRect(x: 0, y: 0, width: RuntimeSettings.width, height: 616),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.hideTitleBar()
            window.title = "VRChat Settings"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: RuntimeSettings(runtime: self, guestDisks: guestDisks))
            window.delegate = self
            // Open on the desktop in view, or over the game in its fullscreen space.
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            settingsWindow = window
        }
        if !wasVisible { RuntimeSettings.size(window, forSetup: firstRunSetup) }
        if !wasVisible, let target = screen ?? splashScreen ?? NSScreen.screens.first {
            let visible = target.visibleFrame
            let size = window.frame.size
            window.setFrameOrigin(CGPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
        }
        window.makeKeyAndOrderFront(nil)
        // AppKit selects the first number, and what the user is typing as the window opens would replace it.
        if !wasVisible { window.makeFirstResponder(nil) }
        // From the game's menu, the game window activates the launcher itself.
        NSApp.activate()
    }

    /// Posts a notification whose state names a display for its host listeners (0 for none).
    private static func post(_ name: String, display: CGDirectDisplayID?) {
        var token: Int32 = 0
        let registered = notify_register_check(name, &token) == NOTIFY_STATUS_OK
        if registered { notify_set_state(token, UInt64(display ?? 0)) }
        notify_post(name)
        if registered { notify_cancel(token) }
    }

    /// The display a host process named in a notification's state, if it is connected.
    private static func screen(notifiedBy token: Int32) -> NSScreen? {
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == NOTIFY_STATUS_OK, state != 0 else { return nil }
        return NSScreen.screens.first { $0.displayID == UInt32(truncatingIfNeeded: state) }
    }

    func closeSettings() {
        settingsWindow?.close()
    }

    func confirmSettingsApply() async -> Bool {
        guard let settingsWindow else { return false }
        let alert = NSAlert()
        alert.messageText = SettingsConfirmation.message
        alert.addButton(withTitle: SettingsConfirmation.permit)
        alert.addButton(withTitle: SettingsConfirmation.keepEditing).keyEquivalent = "\u{1b}"
        return await alert.beginSheetModal(for: settingsWindow) == .alertFirstButtonReturn
    }

    func chooseScreenshotsFolder(from current: String) async -> String? {
        if let folderPanel {
            folderPanel.makeKeyAndOrderFront(nil)
            return nil
        }
        let panel = NSOpenPanel()
        folderPanel = panel
        defer { folderPanel = nil }
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        panel.message = "Choose where VRChat screenshots appear on this Mac."
        let response: NSApplication.ModalResponse
        if let settingsWindow, settingsWindow.isVisible {
            response = await panel.beginSheetModal(for: settingsWindow)
        } else {
            // The game window asked. Open over it, also in its fullscreen space.
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            NSApp.activate()
            response = await panel.begin()
        }
        guard response == .OK, let folder = panel.url?.path else { return nil }
        if !screenshotsFolders.contains(folder) {
            // The default folder is always listed.
            let others = screenshotsFolders.dropFirst() + [folder]
            UserDefaults.standard.set(Array(others.suffix(Self.maximumScreenshotsFolders - 1)),
                                      forKey: "screenshotsFolders")
        }
        return folder
    }

    /// VRChat keeps running while the disk is created. The installer would update a disk that exists.
    func addGuestDisk(_ disk: NewGuestDisk) -> String? {
        guard !guestDisks.isAdding else { return "Another guest disk is being created." }
        guard Self.validInstanceName(disk.name), disk.name.count <= SettingsDraft.NewDisk.maximumNameLength else {
            return "Guest disk names use lowercase letters, digits and hyphens."
        }
        guard !FileManager.default.fileExists(atPath: diskURL(disk.name).path) else {
            return "A guest disk named “\(disk.name)” already exists."
        }
        if let warning = guestDisk("").fitting(disk.capacityGiB).warning {
            return "\(warning). Choose another maximum data capacity."
        }
        guestDisks.add(disk)
        chooseComingDisk(true)
        return nil
    }

    func deleteGuestDisk(_ name: String) async -> String? {
        if let deletionAlert {
            NSApp.activate()
            deletionAlert.window.makeKeyAndOrderFront(nil)
            return nil
        }
        // Checked again after the question: VRChat can start with the disk in the meantime.
        func problem() -> String? {
            settingsSnapshot.canDelete(name) ? nil : "“\(name)” can’t be deleted. VRChat is using it, or it is the only guest disk."
        }
        if let problem = problem() { return problem }
        guard await confirmDeletion(of: name) else { return nil }
        do {
            // Another copy of the app can use it.
            if try await inUse(diskURL(name)) { return "“\(name)” can’t be deleted, because another program is using it." }
            if let problem = problem() { return problem }
            try FileManager.default.trashItem(at: diskURL(name).deletingLastPathComponent(), resultingItemURL: nil)
        } catch {
            return "Could not move “\(name)” to the Trash. \(error.localizedDescription)"
        }
        if savedConfiguration.instance == name, let next = diskAfterDeleting(name) {
            UserDefaults.standard.set(next, forKey: "instance")
            savedConfiguration.instance = next
            savedConfiguration.diskCapacityGiB = savedCapacityGiB(next)
        }
        // After a failed start, Retry uses this.
        if launchConfiguration.instance == name { launchConfiguration = savedConfiguration }
        // The list of disks comes from their folders.
        objectWillChange.send()
        return nil
    }

    /// The disk to use when the chosen one is deleted.
    private func diskAfterDeleting(_ name: String) -> String? {
        let others = availableInstances.filter { $0 != name }
        return others.first { $0 == activeConfiguration?.instance } ?? others.first
    }

    private func confirmDeletion(of name: String) async -> Bool {
        let alert = NSAlert()
        deletionAlert = alert
        defer { deletionAlert = nil }
        let size = ByteCountFormatter.string(fromByteCount: diskUsage(name), countStyle: .file)
        alert.messageText = "Move the guest disk “\(name)” to the Trash?"
        alert.informativeText = "Its Steam sign-in and VRChat installation go with it. It takes \(size), which is free again once you empty the Trash."
        if savedConfiguration.instance == name, let next = diskAfterDeleting(name) {
            alert.informativeText += " VRChat will use “\(next)” the next time you open it."
        }
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return await firstButtonChosen(in: alert)
    }

    /// Shows ALERT over the Settings window or the game.
    private func firstButtonChosen(in alert: NSAlert) async -> Bool {
        // AppKit ignores Quit while an alert is open. The launcher must still quit when the game closes.
        alert.window.preventsApplicationTerminationWhenModal = false
        if let settingsWindow, settingsWindow.isVisible {
            return await alert.beginSheetModal(for: settingsWindow) == .alertFirstButtonReturn
        }
        // The game window asked. Open over it, also in its fullscreen space.
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        NSApp.activate()
        return await withCheckedContinuation { continuation in
            // Not from the main queue, which would stop until the alert closes, with all that runs VRChat.
            RunLoop.main.perform {
                MainActor.assumeIsolated { continuation.resume(returning: alert.runModal() == .alertFirstButtonReturn) }
            }
        }
    }

    /// Not while the installer replaces the app: it would finish after the uninstaller.
    var canUninstall: Bool { updater == nil && !stopping && !signingOutOfSteam && !uninstalling }

    /// Asks, then quits and leaves the rest to the uninstaller that the app carries (ADR-0063).
    func uninstall() async {
        if let uninstallAlert {
            NSApp.activate()
            uninstallAlert.window.makeKeyAndOrderFront(nil)
            return
        }
        guard canUninstall else { return }
        let alert = NSAlert()
        uninstallAlert = alert
        defer { uninstallAlert = nil }
        if installedWithHomebrew {
            let command = "brew uninstall --cask vrchat-for-mac"
            alert.messageText = "Use Homebrew to uninstall VRChat for Mac"
            alert.informativeText = "You installed it with Homebrew. Quit VRChat, then enter this command in Terminal:\n\n"
                + "\(command)\n\nTo remove the guest disks too, add --zap to the command."
            alert.addButton(withTitle: "Copy Command")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            guard await firstButtonChosen(in: alert) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            return
        }

        let disks = availableInstances
        alert.messageText = "Uninstall VRChat for Mac?"
        alert.informativeText = "VRChat quits, and the app moves to the Trash. Its settings and logs are deleted. "
            + "Your screenshots stay where they are."
        if !disks.isEmpty {
            let size = ByteCountFormatter.string(fromByteCount: disks.reduce(0) { $0 + diskUsage($1) }, countStyle: .file)
            let names = disks.count == 1 ? "guest disk" : "\(disks.count) guest disks"
            alert.informativeText += "\n\nThe \(names) with your Steam sign-in and VRChat can stay for a later installation."
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Move the \(names) to the Trash too (\(size))"
            alert.suppressionButton?.state = .on
        }
        alert.addButton(withTitle: "Uninstall").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        // VRChat can quit or update in the meantime.
        guard await firstButtonChosen(in: alert), canUninstall else { return }

        let uninstaller = Process()
        uninstaller.executableURL = URL(fileURLWithPath: "/bin/sh")
        uninstaller.arguments = [Installer.workspace.appending(path: "uninstall.sh").path,
                                 "--app", Bundle.main.bundleURL.path, "--from-app", String(getpid())]
            + (alert.suppressionButton?.state == .off ? ["--keep-data"] : [])
        uninstaller.standardInput = FileHandle.nullDevice
        uninstaller.standardOutput = FileHandle.nullDevice
        uninstaller.standardError = FileHandle.nullDevice
        do {
            // It waits until this process and the virtual machine are gone.
            try uninstaller.run()
        } catch {
            let failure = NSAlert(error: error)
            failure.messageText = "VRChat for Mac wasn’t uninstalled"
            _ = await firstButtonChosen(in: failure)
            return
        }
        uninstalling = true
        guestDisks.cancel()
        for viewer in NSRunningApplication.runningApplications(withBundleIdentifier: "org.vfm.launcher.pictures") {
            viewer.terminate()
        }
        closeSession()
    }

    /// Homebrew would go on listing an app that something else removed.
    private var installedWithHomebrew: Bool {
        ReleaseCheck.repository != nil && ["/opt/homebrew", "/usr/local"].contains {
            FileManager.default.fileExists(atPath: "\($0)/Caskroom/vrchat-for-mac")
        }
    }

    func cancelGuestDisk() async {
        chooseComingDisk(false)
        guestDisks.cancel()
    }

    func chooseComingDisk(_ isChosen: Bool) {
        guestDisks.choose(isChosen)
        guard isChosen, let coming = guestDisks.addition, coming.isRunning else {
            return UserDefaults.standard.removeObject(forKey: Self.comingDiskKey)
        }
        UserDefaults.standard.set(coming.name, forKey: Self.comingDiskKey)
    }

    func showGuestDiskLog() async { NSWorkspace.shared.activateFileViewerSelecting([guestDisks.log]) }

    /// Answers the game window's sidebar. The executor that sends the request handles guest data,
    /// so its configuration passes the same checks as the form's, and a screenshots folder counts
    /// only if this launcher named it.
    /// The only page that the game window can open.
    private static let website = URL(string: "https://yuitof.github.io/vrchat-for-mac/")!

    /// The disk to use in the last reply to the panel.
    private var shownInstance: String?

    private func answer(_ request: SettingsRequest) async -> SettingsReply {
        var error: String?
        var folder: String?
        switch request.action {
        case .load:
            break
        case .check, .apply:
            guard var configuration = request.configuration else {
                error = "The settings are incomplete."
                break
            }
            // The panel does not know yet that a new disk has become the disk to use.
            if savedConfiguration.instance != shownInstance, configuration.instance == shownInstance {
                configuration.instance = savedConfiguration.instance
                configuration.diskCapacityGiB = savedConfiguration.diskCapacityGiB
            }
            if !screenshotsFolders.contains(configuration.screenshotsFolder) {
                error = "Choose the screenshots folder again."
            } else if request.action == .check {
                error = settingsError(configuration)
            } else {
                error = apply(configuration, cameraQuality: request.cameraQuality ?? savedCameraQuality,
                              audio: request.audio ?? savedAudio)
            }
        case .chooseScreenshotsFolder:
            folder = await chooseScreenshotsFolder(from: savedConfiguration.screenshotsFolder)
            _ = focusGameWindow()
        case .addGuestDisk:
            error = request.newDisk.map(addGuestDisk) ?? "The new disk’s name and capacity are missing."
        case .cancelGuestDisk:
            await cancelGuestDisk()
        case .chooseComingDisk:
            chooseComingDisk(request.isChosen ?? false)
        case .showGuestDiskLog:
            await showGuestDiskLog()
        case .deleteGuestDisk:
            // The user confirms it in the launcher's own alert.
            error = await deleteGuestDisk(request.disk ?? "")
            if deletionAlert == nil { _ = focusGameWindow() }
        case .openPictures:
            PictureViewer.open()
        case .openWebsite:
            NSWorkspace.shared.open(Self.website)
        }
        shownInstance = savedConfiguration.instance
        return SettingsReply(snapshot: settingsSnapshot, error: error, screenshotsFolder: folder)
    }

    func windowWillClose(_ notification: Notification) {
        if firstRunSetup {
            // Closing first-run setup quits without starting VRChat. Setup opens again next time.
            closeSession()
            return
        }
        scheduleStartupAlert()
    }

    /// Show Settings before the first launch. Later launches start VRChat directly.
    func launch() {
        if UserDefaults.standard.bool(forKey: Self.completedFirstRunSetupKey) {
            start()
        } else {
            firstRunSetup = true
            showSettings()
        }
    }

    /// Save the first-run settings and start VRChat with them.
    func completeFirstRunSetup(_ configuration: VMConfiguration, cameraQuality: String,
                               audio: AudioSettings) -> String? {
        guard firstRunSetup else { return nil }
        if let message = apply(configuration, cameraQuality: cameraQuality, audio: audio) { return message }
        UserDefaults.standard.set(true, forKey: Self.completedFirstRunSetupKey)
        launchConfiguration = savedConfiguration
        firstRunSetup = false
        closeSettings()
        start()
        return nil
    }

    func start() {
        if !updateCheckDone {
            updateCheckDone = true
            if let repository = ReleaseCheck.repository,
               UserDefaults.standard.object(forKey: Self.checkForUpdatesKey) as? Bool ?? true,
               appFolderWritable, !guestDisks.isAdding {
                busy = true
                setMilestone(.checkingForUpdates)
                Task {
                    let latest = await ReleaseCheck.latestVersion(of: repository)
                    if let latest, ReleaseCheck.isNewer(latest, than: ReleaseCheck.appVersion) {
                        update(to: latest, from: repository)
                    } else {
                        start()
                    }
                }
                return
            }
        }
        let files = FileManager.default
        guard files.isExecutableFile(atPath: vmExecutable.path), files.fileExists(atPath: gpuProvider.path) else {
            failStartup("The app is missing its VM runtime. Rebuild VRChat.app.")
            return
        }
        if let message = configurationError(launchConfiguration) {
            failStartup(message)
            return
        }
        let name = launchConfiguration.instance
        guard isDisk(disk) else {
            if name != Self.defaultInstance {
                failStartup("Could not find system.img in Instances/\(name). Choose another guest disk in Settings.")
            } else if files.fileExists(atPath: applicationSupport.appending(path: "system.img").path) {
                failStartup("Move the existing VM files with scripts/guest-disk.sh --migrate.")
            } else {
                failStartup("Could not find the VRChat for Mac disk in Application Support. Run the installer again.")
            }
            return
        }
        guard isDisk(sshKey) else {
            failStartup(name == Self.defaultInstance
                ? "The default VM is missing its SSH key. Run scripts/guest-disk.sh --migrate from the original checkout."
                : "Instances/\(name) is missing its SSH key in ssh/id_ed25519.")
            return
        }
        if !diskSystemCheckDone {
            diskSystemCheckDone = true
            if let repository = ReleaseCheck.repository, !diskSystemIsCurrent() {
                busy = true
                updateDisk(name, from: repository)
                return
            }
        }
        if !warnedAboutStorage, let warning = lowStorageWarning() {
            warnedAboutStorage = true
            // Give the splash time to appear before entering the modal event loop.
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "This Mac is low on storage."
                alert.informativeText = warning
                alert.addButton(withTitle: "Continue")
                alert.addButton(withTitle: "Quit").keyEquivalent = "\u{1b}"
                NSApp.activate()
                if alert.runModal() == .alertFirstButtonReturn {
                    self.start()
                } else {
                    self.closeSession()
                }
            }
            return
        }
        busy = true
        setMilestone(.checkingGuestImage)
        Task {
            do {
                if try await inUse(disk) {
                    reportGuestDiskInUse()
                    return
                }
                boot()
            } catch {
                failStartup("Could not check the guest disk. \(error.localizedDescription)")
            }
        }
    }

    /// Whether the guest disk has the system files of this release. An app update changes only the
    /// disk that is selected then, so a disk chosen later can be behind. install.sh records the
    /// release in the instance folder. A disk without a record was installed before that, when the
    /// installer had always updated the disk that starts now, so it gets this release's record.
    private func diskSystemIsCurrent() -> Bool {
        let record = instance.appending(path: "system-version")
        if let system = try? String(contentsOf: record, encoding: .utf8) {
            return system.trimmingCharacters(in: .whitespacesAndNewlines) == ReleaseCheck.appVersion
        }
        try? Data("\(ReleaseCheck.appVersion)\n".utf8).write(to: record, options: .atomic)
        return true
    }

    /// A warning when the guest disk could fill this Mac: free space on its volume is below what the
    /// disk can still grow (it is sparse) and below 20 GiB. If the volume fills, guest writes fail and
    /// Linux can stop writing to the disk.
    private func lowStorageWarning() -> String? {
        let name = launchConfiguration.instance
        guard let free = freeSpace(name) else { return nil }
        let growth = max(0, Int64(launchCapacityGiB) * Self.bytesPerGiB - diskUsage(name))
        guard free < min(growth, Self.lowStorageGiB * Self.bytesPerGiB) else { return nil }
        let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        return "Only \(format(free)) is free. The VRChat disk can grow by up to \(format(growth)) as Steam updates "
            + "and VRChat’s cache fill it. If the Mac runs out of space, the game can stop working and Linux may "
            + "stop writing to the disk. Free space in System Settings > General > Storage before playing."
    }

    private func configurationError(_ configuration: VMConfiguration) -> String? {
        let files = FileManager.default
        guard Self.validInstanceName(configuration.instance) else {
            return "Guest disk folder names use lowercase letters, digits and hyphens."
        }
        let required = ["build/guest/Image", "scripts/guest-disk.sh", "scripts/guest-ssh.sh",
                        "scripts/guest-poweroff.sh", "scripts/guest-launch-vrchat.sh",
                        "scripts/guest-quit-vrchat.sh"]
        if let missing = required.first(where: { !files.fileExists(atPath: workspace.appending(path: $0).path) }) {
            return "The app is missing \(missing). Rebuild VRChat.app."
        }
        guard host.cpuRange.contains(configuration.cpus) else { return "Choose a CPU count supported by this Mac." }
        let memory = host.memoryRange
        guard memory.contains(configuration.memoryGiB) else {
            return "Guest memory can be from \(memory.lowerBound) to \(memory.upperBound) GB on this Mac."
        }
        return nil
    }

    /// Whether a program has the guest disk open.
    private func inUse(_ disk: URL) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            check.arguments = ["-t", "--", disk.path]
            check.standardInput = FileHandle.nullDevice
            check.standardOutput = FileHandle.nullDevice
            check.standardError = FileHandle.nullDevice
            check.terminationHandler = { process in
                switch (process.terminationReason, process.terminationStatus) {
                case (.exit, 0): continuation.resume(returning: true)
                case (.exit, 1): continuation.resume(returning: false)
                default: continuation.resume(throwing: POSIXError(.EIO))
                }
            }
            do { try check.run() } catch { continuation.resume(throwing: error) }
        }
    }

    private func boot() {
        setMilestone(.preparingVM)
        var arguments = ["--kernel", workspace.appending(path: "build/guest/Image").path,
                         "--disk", disk.path, "--cpus", String(launchConfiguration.cpus),
                         "--ram-mib", String(launchConfiguration.memoryGiB * 1024),
                         "--dev-ssh", "--vnc", "--gpu-provider", gpuProvider.path,
                         "--cmdline", "vfm.launcher"]
        // Prebuilt disks carry no SSH key; the guest authorizes this Mac's key at boot.
        let publicKey = sshKey.path + ".pub"
        if FileManager.default.fileExists(atPath: publicKey) { arguments += ["--ssh-authorized-key", publicKey] }
        do {
            try FileManager.default.createDirectory(atPath: launchConfiguration.screenshotsFolder,
                                                    withIntermediateDirectories: true)
            arguments += ["--screenshots", launchConfiguration.screenshotsFolder]
        } catch {
            screenshotsUnavailable = true
            NSLog("Could not prepare the VRChat screenshot folder. %@", error.localizedDescription)
        }
        widgets.follow(screenshotsFolders)
        Task { await ArtworkStore.fetch() }
        if launchConfiguration.diskCapacityGiB > 0 {
            arguments += ["--disk-capacity-gib", String(launchConfiguration.diskCapacityGiB)]
        }
        do {
            let cameras = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
                mediaType: .video, position: .unspecified
            ).devices.filter(\.isConnected)
            let cameraPermission = cameras.isEmpty ? nil : try CameraPermission()
            if let cameraPermission {
                try cameraPermission.setQuality(savedCameraQuality)
                arguments += ["--camera-permission", cameraPermission.socketPath,
                              "--camera-settings", cameraPermission.qualityPath]
                for camera in cameras.prefix(10) {
                    arguments += ["--camera-device", "uid:\(camera.uniqueID)", camera.localizedName]
                }
            }
            let audioFile = try AudioSettingsFile(savedAudio)
            arguments += ["--audio-settings", audioFile.path]
            let process = try command(vmExecutable, arguments, log: log)
            // The executor inherits these per-VM event names. They stay on the host.
            let session = "org.vfm.launcher.\(UUID().uuidString)"
            let closeEvent = "\(session).close"
            let windowReadyEvent = "\(session).window-ready"
            var token: Int32 = 0
            let result = notify_register_dispatch(closeEvent, &token, .main) { [weak self] receivedToken in
                MainActor.assumeIsolated {
                    if let self, self.closeToken == receivedToken, !self.stopping { self.closeSession() }
                }
            }
            guard result == NOTIFY_STATUS_OK else {
                failStartup("Could not listen for game window close requests.")
                return
            }
            closeToken = token
            let readyResult = notify_register_dispatch(windowReadyEvent, &token, .main) { [weak self] receivedToken in
                MainActor.assumeIsolated {
                    guard let self, self.windowReadyToken == receivedToken, !self.stopping,
                          !self.signingOutOfSteam else { return }
                    self.setMilestone(.ready)
                    if NSApp.activationPolicy() == .regular, NSApp.setActivationPolicy(.accessory) {
                        // The Dock keeps the launcher's tile for about 550 ms as it removes it.
                        self.gameDockHandoffDeadline = .now() + .milliseconds(600)
                    }
                    DispatchQueue.main.asyncAfter(deadline: self.gameDockHandoffDeadline) { [weak self] in
                        guard let self, self.windowReadyToken == receivedToken, !self.stopping,
                              !self.signingOutOfSteam else { return }
                        self.startup = .ready
                        self.splashWindow?.orderOut(nil)
                        // The game opens on the splash's display. This event also unmutes the VM.
                        Self.post("\(windowReadyEvent).show", display: self.splashScreen?.displayID)
                    }
                }
            }
            guard readyResult == NOTIFY_STATUS_OK else {
                cancelWindowEvents()
                failStartup("Could not listen for the game window.")
                return
            }
            windowReadyToken = token
            gameActivationEvent = "\(windowReadyEvent).activate"
            missionControl = MissionControlObserver(name: "\(windowReadyEvent).mission-control")
            let settingsResult = notify_register_dispatch("\(windowReadyEvent).settings", &token, .main) { [weak self] token in
                MainActor.assumeIsolated {
                    guard let self, self.settingsToken == token, !self.stopping else { return }
                    // The game window names its display and yields activation to the launcher.
                    self.showSettings(on: Self.screen(notifiedBy: token))
                }
            }
            guard settingsResult == NOTIFY_STATUS_OK else {
                cancelWindowEvents()
                failStartup("Could not listen for game settings requests.")
                return
            }
            settingsToken = token
            let clearCacheResult = notify_register_dispatch("\(windowReadyEvent).clear-cache", &token, .main) { [weak self] token in
                MainActor.assumeIsolated {
                    guard let self, self.clearCacheToken == token else { return }
                    // The game window names its display, where the splash shows the restart.
                    self.restartGameClearingCache(on: Self.screen(notifiedBy: token))
                }
            }
            guard clearCacheResult == NOTIFY_STATUS_OK else {
                cancelWindowEvents()
                failStartup("Could not listen for cache clearing requests.")
                return
            }
            clearCacheToken = token
            let steamSignOutResult = notify_register_dispatch("\(windowReadyEvent).sign-out-steam", &token, .main) { [weak self] token in
                MainActor.assumeIsolated {
                    guard let self, self.steamSignOutToken == token else { return }
                    self.signOutOfSteam(on: Self.screen(notifiedBy: token))
                }
            }
            guard steamSignOutResult == NOTIFY_STATUS_OK else {
                cancelWindowEvents()
                failStartup("Could not listen for Steam sign-out requests.")
                return
            }
            steamSignOutToken = token
            let uninstallResult = notify_register_dispatch("\(windowReadyEvent).uninstall", &token, .main) { [weak self] token in
                MainActor.assumeIsolated {
                    guard let self, self.uninstallToken == token else { return }
                    Task { await self.uninstall() }
                }
            }
            if uninstallResult == NOTIFY_STATUS_OK {
                uninstallToken = token
            } else {
                NSLog("Could not listen for uninstall requests (%u).", uninstallResult)
            }
            // Finder requests stay in the launcher; the executor has no access to the log files.
            for (event, url) in [("vm-log", log), ("launch-log", launchLog)] {
                let result = notify_register_dispatch("\(windowReadyEvent).\(event)", &token, .main) { [weak self] token in
                    MainActor.assumeIsolated {
                        guard let self, self.logTokens.contains(token) else { return }
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                guard result == NOTIFY_STATUS_OK else {
                    NSLog("Could not listen for %@ requests (%u).", event, result)
                    continue
                }
                logTokens.append(token)
            }
            var environment = process.environment ?? ProcessInfo.processInfo.environment
            let password = String((0..<8).map { _ in
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".randomElement()!
            })
            environment["VFM_VNC_PASSWORD"] = password
            environment["VFM_VCPU_QOS"] = launchConfiguration.vcpuQoSEnabled ? "1" : "0"
            // The VMM writes the microphone's levels, and the game window's sidebar reads them.
            environment["VFM_AUDIO_LEVELS"] = audioFile.levelsPath
            environment["VFM_WINDOW_CLOSE_EVENT"] = closeEvent
            environment["VFM_WINDOW_READY_EVENT"] = windowReadyEvent
            // The game window yields activation to this process when it opens Settings.
            environment["VFM_LAUNCHER_PID"] = String(getpid())
            // Without this socket the game window has no sidebar and opens the Settings window.
            do {
                let server = try SettingsServer { [weak self] request in
                    guard let self else { throw CancellationError() }
                    return await self.answer(request)
                }
                environment["VFM_SETTINGS_SOCKET"] = server.socketPath
                settingsServer = server
            } catch {
                NSLog("Could not listen for the game window's settings. %@", error.localizedDescription)
            }
            process.environment = environment
            process.terminationHandler = { [weak self] process in
                let result = process.terminationStatus
                Task { @MainActor in self?.didStop(result) }
            }
            try process.run()
            self.cameraPermission = cameraPermission
            self.audioFile = audioFile
            vm = process
            ProcessInfo.processInfo.disableAutomaticTermination("The virtual machine is running.")
            waitForGuest(process)
        } catch {
            cancelWindowEvents()
            failStartup("Could not start the virtual machine. \(error.localizedDescription)")
        }
    }

    private func waitForGuest(_ process: Process) {
        busy = true
        setMilestone(.bootingVM)
        readiness = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<60 {
                guard !Task.isCancelled, self.vm === process else { return }
                if await self.guestCommand("scripts/guest-ssh.sh", ["true"]) == 0 {
                    guard !Task.isCancelled, self.vm === process else { return }
                    let capacity = self.launchCapacityGiB
                    if capacity > 0 {
                        self.setMilestone(.expandingDisk)
                        let result = await self.guestCommand("scripts/guest-set-capacity.sh", [String(capacity)])
                        guard !Task.isCancelled, self.vm === process else { return }
                        self.diskExpansionFailed = result != 0
                    }
                    if !self.screenshotsUnavailable {
                        self.setMilestone(.mountingScreenshots)
                        self.screenshotsUnavailable = await self.guestCommand("scripts/guest-mount-screenshots.sh", []) != 0
                        guard !Task.isCancelled, self.vm === process else { return }
                    }
                    let free = await self.guestFreeMiB()
                    guard !Task.isCancelled, self.vm === process else { return }
                    self.running = true
                    self.busy = false
                    if let free, free < Self.lowGuestStorageMiB {
                        self.warnAboutGuestStorage(freeMiB: free, process)
                    } else {
                        self.launchGame()
                    }
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled, self.vm === process else { return }
            self.failStartup("The virtual machine did not become ready.")
        }
    }

    /// What the files in the guest can still take. Nil if the guest does not say.
    private func guestFreeMiB() async -> Int? {
        await withCheckedContinuation { continuation in
            do {
                let process = try command("scripts/guest-free-space.sh", [])
                let output = Pipe()
                process.standardOutput = output
                process.terminationHandler = { process in
                    let text = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
                    let free = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
                    continuation.resume(returning: process.terminationStatus == 0 ? free : nil)
                }
                try process.run()
            } catch { continuation.resume(returning: nil) }
        }
    }

    /// Before Steam starts, because its updates and VRChat's downloads fail on a full disk.
    private func warnAboutGuestStorage(freeMiB: Int, _ process: Process) {
        // In the unit of the capacity in Settings.
        let free = String(format: "%.1f GiB", locale: .current, Double(max(0, freeMiB)) / 1024)
        let capacity = launchCapacityGiB
        // Give the splash time to appear before entering the modal event loop.
        DispatchQueue.main.async {
            guard self.vm === process, self.startup == .inProgress, !self.stopping else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "The VRChat disk is almost full."
            alert.informativeText = "Only \(free) is left\(capacity > 0 ? " of \(capacity) GiB" : ""). "
                + "Updates and new worlds may not fit. Clear VRChat’s cache, or raise the maximum data capacity "
                + "in Settings for the next launch."
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Clear Cache")
            alert.addButton(withTitle: "Quit").keyEquivalent = "\u{1b}"
            NSApp.activate()
            let response = alert.runModal()
            guard self.vm === process, self.startup == .inProgress, !self.stopping else { return }
            switch response {
            case .alertFirstButtonReturn: self.launchGame()
            case .alertSecondButtonReturn: self.clearCacheAndLaunch(process)
            default: self.closeSession()
            }
        }
    }

    private func setMilestone(_ next: Milestone) {
        milestone = next
        status = next.message
        signInPresentation?.cancel()
        signInPresentation = nil
        if next.needsSignIn {
            signInPresentation = Task { [weak self] in
                // Steam can show its sign-in window during session restoration.
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, self.startup == .inProgress,
                      self.milestone == next else { return }
                self.showNativeSignIn()
            }
        } else if next >= .restartingSteam {
            closeNativeSignIn()
        }
        if next > .waitingForAgreement { closeAgreement() }
    }

    /// Keep one startup surface in front: first-run Settings, Steam Sign-In or an agreement
    /// while it is open, then the splash again while startup continues. Hiding orders the window
    /// out without dismissing the scene, so the splash's cancellation on disappearance does not apply.
    private func updateSplashVisibility() {
        let review = startup == .inProgress && !stopping &&
            (firstRunSetup || nativeSignInWindow != nil || agreementWindow != nil)
        guard review != splashHiddenForReview, let splashWindow else { return }
        splashHiddenForReview = review
        if review {
            splashWindow.orderOut(nil)
        } else if startup == .inProgress && milestone != .ready {
            splashWindow.orderFront(nil)
        }
    }

    private func failStartup(_ message: String, title: String = "VRChat couldn’t start") {
        readiness?.cancel()
        cancelGameLaunch()
        startupFailure = (title, message)
        status = message
        busy = false
        startup = .failed
        splashWindow?.close()
        closeNativeSignIn()
        closeAgreement()
        scheduleStartupAlert()
    }

    private func scheduleStartupAlert() {
        guard startupFailure != nil, !startupAlertPending else { return }
        startupAlertPending = true
        // Give the splash or Settings time to close before entering the modal event loop.
        DispatchQueue.main.async {
            guard let failure = self.startupFailure, !self.quitPending, !self.quitAfterShutdown else {
                self.startupAlertPending = false
                return
            }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = failure.title
            alert.informativeText = failure.message
            alert.addButton(withTitle: "Try Again")
            let settings = alert.addButton(withTitle: "Open Settings")
            settings.keyEquivalent = ","
            settings.keyEquivalentModifierMask = [.command]
            let quit = alert.addButton(withTitle: "Quit")
            quit.keyEquivalent = "\u{1b}"
            quit.keyEquivalentModifierMask = []
            NSApp.activate()
            let response = alert.runModal()
            self.startupAlertPending = false
            switch response {
            case .alertFirstButtonReturn: Task { await self.retryStartup() }
            case .alertSecondButtonReturn: self.showSettings()
            case .alertThirdButtonReturn: self.closeSession()
            default: break
            }
        }
    }

    private func reportGuestDiskInUse() {
        failStartup("The previous VRChat session may still be running. Shut it down, then try again.",
                    title: "The guest disk is already open")
    }

    private func retryStartup() async {
        do {
            if try await inUse(disk) {
                reportGuestDiskInUse()
                return
            }
        } catch {
            failStartup("Could not check the guest disk. \(error.localizedDescription)")
            return
        }
        guard vm?.isRunning != true else {
            failStartup("Shut down the previous VRChat session, then try again.",
                        title: "The virtual machine is still running")
            return
        }
        do {
            try relaunchAfterExit()
            closeSession()
        } catch {
            failStartup(error.localizedDescription, title: "VRChat couldn’t restart")
        }
    }

    /// Starts a helper without UI that reopens this bundle path after the launcher exits, with
    /// the same arguments. After an update the path holds the new version.
    private func relaunchAfterExit() throws {
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", """
            pid=$1 app=$2
            shift 2
            while /bin/kill -0 "$pid" 2>/dev/null; do /bin/sleep 0.1; done
            if [ "$#" -gt 0 ]; then exec /usr/bin/open -n -- "$app" --args "$@"; fi
            exec /usr/bin/open -n -- "$app"
            """, "vfm-relaunch", String(getpid()), Bundle.main.bundleURL.path]
            + CommandLine.arguments.dropFirst()
        relaunch.standardInput = FileHandle.nullDevice
        relaunch.standardOutput = FileHandle.nullDevice
        try relaunch.run()
    }

    /// An update replaces the bundle, so its folder must be writable. A translocated or
    /// read-only copy keeps its version.
    private var appFolderWritable: Bool {
        let app = Bundle.main.bundleURL
        guard !app.path.contains("/AppTranslocation/") else { return false }
        return FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    /// Runs the installer that this app carries against this app: it downloads the release,
    /// checks it, adds the artwork, updates the virtual disk and replaces the bundle. Then the
    /// new version starts. The VM has not started yet, and the installer waits for nothing else.
    private func update(to version: String, from repository: String) {
        runInstaller(["--version", "v\(version)"], from: repository,
                     activity: "Updating VRChat for Mac to \(version)") { failure in
            guard let failure else { return self.finishUpdate(to: version) }
            self.reportUpdateFailure(
                failure, title: "VRChat for Mac couldn’t update to \(version)",
                advice: "You can start version \(ReleaseCheck.appVersion) now. The next launch tries the update again.")
        }
    }

    /// Gives the selected guest disk the system files of this release, then goes on starting it.
    /// Its Steam sign-in and VRChat stay.
    private func updateDisk(_ name: String, from repository: String) {
        runInstaller(["--disk-only"], from: repository, activity: "Updating the guest disk “\(name)”") { failure in
            guard let failure else { return self.start() }
            self.reportUpdateFailure(
                failure, title: "VRChat for Mac couldn’t update the guest disk “\(name)”",
                advice: "The disk has the system of another version of the app, so VRChat may not start with it. "
                    + "The next launch tries the update again.")
        }
    }

    /// COMPLETION gets the installer's last error lines, or nil when it succeeded.
    private func runInstaller(_ arguments: [String], from repository: String, activity: String,
                              completion: @escaping @MainActor (String?) -> Void) {
        setMilestone(.updatingApp)
        status = "\(activity)…"
        do {
            try Installer.createLog(updateLog)
            let sink = InstallerOutput(log: try FileHandle(forWritingTo: updateLog))
            let process = Installer.process(arguments + ["--launcher-pid", String(getpid())],
                                            instance: launchConfiguration.instance, repository: repository)
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                guard let step = sink.append(data) else { return }
                Task { @MainActor in
                    guard let self, self.milestone == .updatingApp else { return }
                    self.status = "\(activity): \(step)…"
                }
            }
            process.terminationHandler = { [weak self] process in
                let succeeded = process.terminationReason == .exit && process.terminationStatus == 0
                // The installer's output ends with it; keep what the handler has not read yet.
                output.fileHandleForReading.readabilityHandler = nil
                _ = sink.append(output.fileHandleForReading.readDataToEndOfFile())
                let reason = sink.finish()
                Task { @MainActor in
                    self?.updater = nil
                    completion(succeeded ? nil : reason)
                }
            }
            try process.run()
            updater = process
        } catch {
            updater = nil
            completion(error.localizedDescription)
        }
    }

    private func finishUpdate(to version: String) {
        status = "Starting VRChat for Mac \(version)…"
        do {
            try relaunchAfterExit()
            closeSession()
        } catch {
            failStartup("VRChat for Mac \(version) is installed. Open it again. \(error.localizedDescription)",
                        title: "VRChat for Mac couldn’t restart")
        }
    }

    /// The current version can still start: the installer replaces the app only after the disk
    /// update succeeded.
    private func reportUpdateFailure(_ reason: String, title: String, advice: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = "\(reason.isEmpty ? "The installer stopped." : reason)\n\n\(advice)"
        alert.addButton(withTitle: "Start VRChat")
        alert.addButton(withTitle: "Show Log")
        let quit = alert.addButton(withTitle: "Quit")
        quit.keyEquivalent = "\u{1b}"
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            start()
        case .alertSecondButtonReturn:
            NSWorkspace.shared.activateFileViewerSelecting([updateLog])
            reportUpdateFailure(reason, title: title, advice: advice)
        default:
            closeSession()
        }
    }

    private func stop() {
        guard let process = vm, !stopping else { return }
        stopping = true
        readiness?.cancel()
        cancelGameLaunch()
        closeNativeSignIn()
        closeAgreement()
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
            if self.forceStartupShutdown {
                if process.isRunning { process.terminate() }
                return
            }
            self.stopping = false
            self.quitAfterShutdown = false
            self.reopenAfterShutdown = false
            if self.quitPending {
                self.quitPending = false
                NSApp.reply(toApplicationShouldTerminate: false)
            }
            self.failStartup(result == 0 ? "The virtual machine has yet to power off."
                                         : "The virtual machine could not shut down.",
                             title: "VRChat couldn’t shut down")
        }
    }

    private func stopStartup(_ message: String) {
        guard !stopping else { return }
        NSLog("%@", message)
        forceStartupShutdown = true
        if let process = vm {
            // Bound shutdown even when the guest's poweroff command is stuck.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(100))
                guard self?.vm === process, process.isRunning else { return }
                process.terminate()
                try? await Task.sleep(for: .seconds(5))
                if self?.vm === process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        closeSession()
        status = "\(message) Shutting down the VM…"
    }

    private func didStop(_ result: Int32) {
        let interruptedSignOut = signingOutOfSteam
        readiness?.cancel()
        readiness = nil
        cancelGameLaunch()
        cancelWindowEvents()
        widgets.stop()
        signingOutOfSteam = false
        vm = nil
        cameraPermission = nil
        audioFile = nil
        ProcessInfo.processInfo.enableAutomaticTermination("The virtual machine is running.")
        running = false
        busy = false
        if reopenAfterShutdown {
            reopenAfterShutdown = false
            quitAfterShutdown = false
            stopping = false
            forceStartupShutdown = false
            guard result == 0 else {
                failStartup("The virtual machine exited with status \(result).", title: "VRChat couldn’t shut down")
                return
            }
            launchConfiguration = savedConfiguration
            updateCheckDone = false
            diskSystemCheckDone = false
            warnedAboutStorage = false
            diskExpansionFailed = false
            screenshotsUnavailable = false
            startupFailure = nil
            startup = .inProgress
            setMilestone(.checkingLauncherFiles)
            start()
        } else if quitPending {
            quitPending = false
            NSApp.reply(toApplicationShouldTerminate: true)
        } else if quitAfterShutdown {
            NSApp.terminate(nil)
        } else if startup == .failed {
            stopping = false
        } else {
            let title = if interruptedSignOut {
                "Couldn’t sign out of Steam"
            } else if startup == .ready {
                "VRChat stopped unexpectedly"
            } else {
                "VRChat couldn’t start"
            }
            failStartup(result == 0 ? "The virtual machine stopped unexpectedly."
                                    : "The virtual machine exited with status \(result).",
                        title: title)
            stopping = false
        }
    }

    func closeSession() {
        // The sign-out flow owns shutdown after it starts closing the game.
        guard !signingOutOfSteam else { return }
        // AppKit can wait in a modal run loop when terminate() is deferred.
        // Finish the asynchronous shutdown before initiating a programmatic quit.
        if reopenAfterShutdown {
            reopenAfterShutdown = false
            status = "Shutting down VRChat, Steam, and the VM…"
        }
        if vm != nil {
            quitAfterShutdown = true
            stop()
        } else {
            NSApp.terminate(nil)
        }
    }

    func requestQuit() -> NSApplication.TerminateReply {
        guard !signingOutOfSteam else { return .terminateCancel }
        if vm != nil {
            quitPending = true
            closeSession()
            return .terminateLater
        }
        return .terminateNow
    }

    /// Keep a single reopen request while the previous VM finishes powering off.
    func showSplashForReopen() -> Bool {
        guard stopping, !uninstalling else { return false }
        if !reopenAfterShutdown {
            reopenAfterShutdown = true
            setMilestone(.finishingPreviousSession)
        }
        if quitPending {
            quitPending = false
            NSApp.reply(toApplicationShouldTerminate: false)
        }
        NSApp.setActivationPolicy(.regular)
        guard let splashWindow else { return false }
        splashWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }

    private func cancelGameLaunch() {
        signInPresentation?.cancel()
        signInPresentation = nil
        disconnectLaunch()
        if let gameLaunch, gameLaunch.isRunning { gameLaunch.terminate() }
        gameLaunch = nil
        gameExitWatch?.cancel()
        gameExitWatch = nil
    }

    private func disconnectLaunch() {
        launchProgress?.readabilityHandler = nil
        launchProgress = nil
        try? launchInput?.close()
        launchInput = nil
        launchOutput.removeAll()
    }

    private func cancelWindowEvents() {
        settingsServer = nil
        missionControl?.stop()
        missionControl = nil
        if let closeToken { notify_cancel(closeToken) }
        if let windowReadyToken { notify_cancel(windowReadyToken) }
        if let settingsToken { notify_cancel(settingsToken) }
        if let clearCacheToken { notify_cancel(clearCacheToken) }
        if let steamSignOutToken { notify_cancel(steamSignOutToken) }
        if let uninstallToken { notify_cancel(uninstallToken) }
        for token in logTokens { notify_cancel(token) }
        closeToken = nil
        windowReadyToken = nil
        settingsToken = nil
        clearCacheToken = nil
        steamSignOutToken = nil
        uninstallToken = nil
        logTokens.removeAll()
        gameActivationEvent = nil
    }

    func focusGameWindow() -> Bool {
        guard startup == .ready, !stopping, let gameActivationEvent else { return false }
        return notify_post(gameActivationEvent) == NOTIFY_STATUS_OK
    }

    /// Quits VRChat, deletes its cache and starts it again in the same VM, so Steam stays
    /// signed in. The splash shows the progress until the new game window opens.
    private func restartGameClearingCache(on screen: NSScreen?) {
        guard startup == .ready, running, !stopping, let process = vm else { return }
        cancelGameLaunch()
        startup = .inProgress
        if let target = screen ?? splashScreen { centerSplash(on: target) }
        splashWindow?.orderFront(nil)
        NSApp.activate()
        clearCacheAndLaunch(process)
    }

    private func clearCacheAndLaunch(_ process: Process) {
        setMilestone(.clearingCache)
        Task { [weak self] in
            guard let self else { return }
            let result = await self.guestCommand("scripts/guest-quit-vrchat.sh", ["--clear-cache"])
            guard self.vm === process, !self.stopping, self.startup == .inProgress,
                  self.milestone == .clearingCache else { return }
            let title = "VRChat couldn’t restart"
            switch result {
            case 0: self.launchGame()
            case 1: self.failStartup("VRChat did not quit.", title: title)
            case 2: self.failStartup("Steam did not finish closing VRChat.", title: title)
            case 3: self.failStartup("VRChat quit, but its cache could not be deleted.", title: title)
            default: self.failStartup("The virtual machine did not respond.", title: title)
            }
        }
    }

    private func signOutOfSteam(on screen: NSScreen?) {
        guard startup == .ready, running, !stopping, !signingOutOfSteam, let process = vm else { return }
        signingOutOfSteam = true
        cancelGameLaunch()
        startup = .inProgress
        setMilestone(.signingOutOfSteam)
        if let target = screen ?? splashScreen { centerSplash(on: target) }
        splashWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()

        Task {
            while vm === process {
                let quitResult = await guestCommand("scripts/guest-quit-vrchat.sh", ["--graceful"])
                guard vm === process else { return }
                let message: String
                switch quitResult {
                case 0:
                    let signOutResult = await guestCommand("scripts/guest-steam-sign-out.sh", [])
                    guard vm === process else { return }
                    if signOutResult == 0 {
                        signingOutOfSteam = false
                        closeSession()
                        return
                    }
                    message = "Steam didn’t return to its sign-in window."
                case 1: message = "VRChat didn’t close."
                case 2: message = "Steam is still closing the VRChat session."
                default: message = "The virtual machine didn’t respond."
                }

                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Couldn’t sign out of Steam"
                alert.informativeText = message
                alert.addButton(withTitle: "Retry")
                alert.addButton(withTitle: "Quit VRChat").keyEquivalent = "\u{1b}"
                NSApp.activate()
                let response = alert.runModal()
                guard vm === process else { return }
                if response == .alertFirstButtonReturn { continue }
                signingOutOfSteam = false
                closeSession()
                return
            }
        }
    }

    private func launchGame() {
        do {
            let process = try command("scripts/guest-launch-vrchat.sh", ["--progress"], log: launchLog)
            let progress = Pipe()
            let decisions = Pipe()
            process.standardOutput = progress
            process.standardInput = decisions
            let writer = decisions.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            let reader = progress.fileHandleForReading
            reader.readabilityHandler = { [weak self] handle in
                let bytes = handle.availableData
                if bytes.isEmpty { handle.readabilityHandler = nil; return }
                DispatchQueue.main.async {
                    guard let self, self.launchProgress === handle, self.startup == .inProgress,
                          !self.stopping else { return }
                    self.receiveLaunchProgress(bytes)
                }
            }
            process.terminationHandler = { [weak self] process in
                let result = process.terminationStatus
                Task { @MainActor in
                    guard let self, self.gameLaunch === process else { return }
                    self.disconnectLaunch()
                    self.gameLaunch = nil
                    guard result != 0 else {
                        if self.startup != .ready {
                            self.failStartup("VRChat's window did not open.")
                        }
                        return
                    }
                    if result == 10 {
                        self.stopStartup("Steam sign-in did not complete.")
                    } else if result == 19 || self.milestone == .waitingForAgreement {
                        self.stopStartup("VRChat agreement review did not complete.")
                    } else if result == 11 {
                        self.failStartup("VRChat couldn’t connect to Steam’s update server. Check your Mac’s internet connection, then try again.",
                                         title: "Internet connection problem")
                    } else if result == 12 {
                        self.failStartup("Steam could not start or finish installing.")
                    } else if result == 13 {
                        self.failStartup("Steam could not prepare the Windows build of VRChat. Check Steam Downloads.")
                    } else if result == 14 {
                        self.failStartup("Steam could not prepare Proton or FEX. Check Steam Downloads.")
                    } else if result == 15 {
                        self.failStartup("VRChat couldn’t find Steam’s update server. Check your Mac’s internet connection and DNS settings, then try again.",
                                         title: "Internet connection problem")
                    } else if result == 16 {
                        self.failStartup("The connection to Steam’s update server timed out. Check your Mac’s internet connection, then try again.",
                                         title: "Internet connection problem")
                    } else if result == 17 {
                        self.failStartup("The virtual machine could not verify Steam’s secure connection.")
                    } else if result == 18 {
                        self.failStartup("The guest needs a launcher update.")
                    } else if result == 20 {
                        self.failStartup("VRChat couldn’t complete Steam’s update check. Try again in a moment.",
                                         title: "Steam update check failed")
                    } else if self.startup != .ready {
                        self.failStartup("VRChat did not finish starting. Check Steam.")
                    }
                }
            }
            do { try process.run() } catch {
                reader.readabilityHandler = nil
                throw error
            }
            gameLaunch = process
            launchProgress = reader
            launchInput = writer
            setMilestone(.checkingInternet)
        } catch { failStartup("Could not start VRChat. \(error.localizedDescription)") }
    }

    private func receiveLaunchProgress(_ bytes: Data) {
        launchOutput.append(bytes)
        while let newline = launchOutput.firstIndex(of: 10) {
            let line = launchOutput.prefix(upTo: newline)
            launchOutput.removeSubrange(...newline)
            if line.count == 1, let code = line.first,
               let next = Milestone(launchProgress: code), next > milestone {
                setMilestone(next)
                if next >= .requestingGame, gameExitWatch == nil, let vm {
                    watchGameExit(in: vm)
                }
            } else if line.starts(with: "E ".utf8) {
                guard milestone == .checkingAgreement || milestone == .waitingForAgreement,
                      line.count <= 4096,
                      let document = try? JSONDecoder().decode(
                        SteamAgreementWindow.Document.self, from: Data(line.dropFirst(2))
                      ), document.isValid else {
                    stopStartup("Steam returned an invalid VRChat agreement.")
                    return
                }
                showAgreement(document)
            }
        }
        if launchOutput.count > 4096 {
            stopStartup("Steam returned an oversized launch message.")
        }
    }

    private func showAgreement(_ document: SteamAgreementWindow.Document) {
        // Replace the previous document's window without showing the splash in between.
        let previous = agreementWindow
        setMilestone(.waitingForAgreement)
        let process = gameLaunch
        let window = SteamAgreementWindow(document: document, agree: { [weak self] in
            guard let self, self.gameLaunch === process, !self.stopping, let input = self.launchInput else { return }
            do {
                try input.write(contentsOf: Data("agree \(document.id) \(document.version)\n".utf8))
            } catch {
                self.stopStartup("Could not send the agreement decision to Steam.")
            }
        }, cancel: { [weak self] in
            self?.stopStartup("VRChat agreement review was cancelled.")
        }, failed: { [weak self] in
            self?.stopStartup("Could not load the VRChat agreement from Steam.")
        })
        // Documents follow one another in the same place: the next one keeps the frame the
        // user left the previous one at, including its display and size.
        if let frame = previous?.window?.frame {
            window.window?.setFrame(frame, display: false)
        } else if let window = window.window {
            placeOverSplash(window)
        }
        agreementWindow = window
        window.showWindow(nil)
        previous?.close()
    }

    fileprivate func centerSplash(on screen: NSScreen) {
        guard let splashWindow else { return }
        splashDisplayID = screen.displayID
        let frame = splashWindow.frame
        let origin = CGPoint(x: screen.frame.midX - frame.width / 2,
                             y: screen.frame.midY - frame.height / 2)
        if frame.origin != origin { splashWindow.setFrameOrigin(origin) }
    }

    @objc private func splashWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, splashWindow === window else { return }
        if startup == .inProgress || reopenAfterShutdown { closeSession() }
    }

    @objc private func splashDidChangeScreen(_: Notification) {
        guard !splashCenteringPending, let splashDisplayID, let splashWindow, splashWindow.isVisible,
              let display = splashWindow.screen?.displayID, display != splashDisplayID else { return }
        splashCenteringPending = true
        Task { [weak self] in
            defer { self?.splashCenteringPending = false }
            // A system window drag can change screens before releasing the mouse.
            while NSEvent.pressedMouseButtons & 1 != 0, self?.splashWindow?.isVisible == true {
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard let self, self.splashWindow?.isVisible == true,
                  let screen = self.splashWindow?.screen, screen.displayID != self.splashDisplayID else { return }
            self.centerSplash(on: screen)
        }
    }

    /// The display the user left the splash on, also while it is ordered out.
    private var splashScreen: NSScreen? {
        func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
            let common = a.intersection(b)
            return common.isNull ? 0 : common.width * common.height
        }
        guard let splash = splashWindow?.frame,
              let screen = NSScreen.screens.max(by: { overlap($0.frame, splash) < overlap($1.frame, splash) }),
              overlap(screen.frame, splash) > 0 else { return nil }
        return screen
    }

    /// Centers a new sign-in or agreement window where the splash was before it was hidden,
    /// on the display the user left the splash on, kept inside that display's visible area.
    /// Without a splash, the window centers on the primary display.
    private func placeOverSplash(_ window: NSWindow) {
        guard let splash = splashWindow?.frame, let screen = splashScreen else {
            window.center()
            return
        }
        let visible = screen.visibleFrame
        let size = window.frame.size
        var origin = CGPoint(x: splash.midX - size.width / 2, y: splash.midY - size.height / 2)
        origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
        // Clamp the top last so the title bar stays reachable on a short display.
        origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        window.setFrameOrigin(origin)
    }

    private func closeAgreement() {
        agreementWindow?.close()
        agreementWindow = nil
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

    private func showNativeSignIn() {
        guard running, !stopping, startup == .inProgress, milestone.needsSignIn else { return }
        signInPresentation?.cancel()
        signInPresentation = nil
        if let nativeSignInWindow {
            nativeSignInWindow.showWindow(nil)
            return
        }
        let window = SteamSignInWindow(makeProcess: { [weak self] in
            guard let self else { throw CancellationError() }
            return try self.command("scripts/guest-ssh.sh", ["/usr/libexec/vfm/steam-sign-in"])
        }, cancelled: { [weak self] in
            self?.stopStartup("Steam sign-in was cancelled.")
        })
        if let window = window.window { placeOverSplash(window) }
        nativeSignInWindow = window
        window.showWindow(nil)
    }

    private func closeNativeSignIn() {
        nativeSignInWindow?.close()
        nativeSignInWindow = nil
    }

    private func command(_ path: String, _ args: [String], log: URL? = nil) throws -> Process {
        try command(workspace.appending(path: path), args, log: log)
    }

    private func command(_ executable: URL, _ args: [String], log: URL? = nil) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = workspace
        process.arguments = args
        // The helper scripts resolve the disk and SSH key of this instance (scripts/guest-disk.sh).
        var environment = ProcessInfo.processInfo.environment
        environment["VFM_INSTANCE"] = launchConfiguration.instance
        process.environment = environment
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
private final class LauncherSettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // When opened from the game, Settings belongs to an accessory app with no visible menu bar.
        if NSApp.activationPolicy() == .accessory,
           NSApp.mainMenu?.item(withTitle: "Edit")?.submenu?.performKeyEquivalent(with: event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var launched = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        launched = true
        Runtime.shared.launch()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // SwiftUI would take the link, close the window in front for it and not tell the delegate.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(openPicture(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    /// A click on the picture widget opens the app with the link of the picture or artwork, for the viewer.
    @objc private func openPicture(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        if let link = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
           link.hasPrefix(WidgetData.pictureScheme + ":") {
            // At once, because this app may not have finished launching and is about to quit.
            let opened = DispatchSemaphore(value: 0)
            PictureViewer.open(link) { opened.signal() }
            _ = opened.wait(timeout: .now() + 10)
        }
        // Looking at pictures does not start VRChat.
        if !launched { NSApp.terminate(nil) }
    }

    private var menuItems: [NSMenuItem] = []

    private func installMenu() {
        let menu = NSMenu()
        func addMenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            item.submenu = submenu
            menu.addItem(item)
            return submenu
        }

        let app = addMenu("VRChat")
        app.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        // Cache clearing requires a running game and is handled by the game window.
        app.addItem(withTitle: "Clear Cache…", action: nil, keyEquivalent: "").isEnabled = false
        app.addItem(.separator())
        app.addItem(withTitle: "Uninstall VRChat for Mac…", action: #selector(uninstall), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Quit VRChat", action: #selector(quitVRChat), keyEquivalent: "q").target = self

        let edit = addMenu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let help = addMenu("Help")
        for (title, url) in [("VM Log", Runtime.shared.log), ("Launch Log", Runtime.shared.launchLog)] {
            let item = help.addItem(withTitle: title, action: #selector(revealLog(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
        }
        NSApp.mainMenu = menu
        NSApp.helpMenu = help
        menuItems = menu.items
    }

    @objc private func openSettings() {
        Runtime.shared.showSettings()
    }

    @objc private func uninstall() {
        Task { await Runtime.shared.uninstall() }
    }

    @objc private func quitVRChat() {
        Runtime.shared.closeSession()
    }

    @objc private func revealLog(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL, FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(uninstall) { return Runtime.shared.canUninstall }
        guard item.action == #selector(revealLog(_:)) else { return true }
        guard let url = item.representedObject as? URL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Comes after each event. When another window gets the keyboard, SwiftUI takes the items out of
    /// the menu bar and leaves one of its own with only Enter Full Screen.
    func applicationDidUpdate(_ notification: Notification) {
        if launched, NSApp.mainMenu?.items != menuItems { installMenu() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // The game window can activate the launcher just before its Settings request arrives.
        // Pass focus back only if no launcher window has opened by then.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if NSApp.isActive, !NSApp.windows.contains(where: \.isVisible) {
                _ = Runtime.shared.focusGameWindow()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        let runtime = Runtime.shared
        if runtime.showSplashForReopen() {
            // SwiftUI can replace the menu when the splash becomes active again.
            installMenu()
            return false
        }
        return hasVisibleWindows || !runtime.focusGameWindow()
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
            // Stay transparent until placed so a splash on another display never flashes there.
            window.alphaValue = 0
            // Reappear on the desktop in view after a sign-in or agreement window.
            window.collectionBehavior.insert(.moveToActiveSpace)

            // SwiftUI applies the initial placement after attaching the content view.
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                defer { window.alphaValue = 1 }
                guard runtime.splashWindow === window else { return }
                if runtime.startup == .failed {
                    window.close()
                    return
                }
                window.setFrameAutosaveName("")
                let hidden = runtime.splashHiddenForReview
                // SwiftUI can order the splash in after first-run Settings has hidden it.
                if hidden { window.orderOut(nil) }
                guard window.isVisible || hidden, let primary = NSScreen.screens.first else { return }
                runtime.centerSplash(on: primary)
            }
        }
    }

    func makeNSView(context: Context) -> WindowView { WindowView() }
    func updateNSView(_ view: WindowView, context: Context) {}
}

struct StartupSplash: View {
    @ObservedObject var runtime: Runtime
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artworkIndex = 0

    private static let artwork = ["cover-art", "campfire", "treehouse"].compactMap { name in
        Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "SplashArtwork")
            .flatMap { NSImage(contentsOf: $0) }
    }

    var body: some View {
        loadingView
        .frame(width: 660, height: 357)
        .background(SplashWindowBinding())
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
                // The loading view disappeared.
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
}

/// The launcher's Settings window. The game window shows the same form in its sidebar.
struct RuntimeSettings: View {
    static let width: CGFloat = 530
    /// With room for an error above the button.
    private static let setupHeight: CGFloat = 540

    /// Before the first launch, the window shows all of its few settings and does not scroll, so its size is fixed.
    static func size(_ window: NSWindow, forSetup: Bool) {
        if forSetup { window.styleMask.remove(.resizable) } else { window.styleMask.insert(.resizable) }
        window.contentMinSize = NSSize(width: width, height: forSetup ? setupHeight : 400)
        window.contentMaxSize = NSSize(width: width, height: forSetup ? setupHeight : .greatestFiniteMagnitude)
        window.setContentSize(NSSize(width: width, height: forSetup ? setupHeight : 616))
    }

    @ObservedObject var runtime: Runtime
    /// Its progress is in the snapshot.
    @ObservedObject var guestDisks: GuestDisks

    var body: some View {
        SettingsForm(snapshot: runtime.settingsSnapshot, actions: runtime, close: runtime.closeSettings, launch: launch)
            .frame(width: Self.width)
            .frame(minHeight: 400)
    }

    private var launch: SettingsForm.Launch? {
        guard runtime.firstRunSetup else { return nil }
        return { runtime.completeFirstRunSetup($0, cameraQuality: $1, audio: $2) }
    }
}

extension NSWindow {
    /// The content fills the window, and only its buttons are left of the title bar (ADR-0057).
    /// The title stays for the menus and VoiceOver.
    func hideTitleBar() {
        styleMask.insert(.fullSizeContentView)
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        titlebarSeparatorStyle = .none
        // An empty toolbar gives the window the game window's larger corners (GameSidebar.swift).
        let toolbar = NSToolbar()
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = false
        self.toolbar = toolbar
        toolbarStyle = .unified
    }
}

extension NSScreen {
    /// The Core Graphics display ID, shared with the game window's process.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// The app inside this one that shows the pictures.
enum PictureViewer {
    /// With the LINK of a picture or artwork, it shows where that is. DONE comes on another thread.
    @MainActor static func open(_ link: String? = nil, done: @escaping @Sendable () -> Void = {}) {
        let viewer = Bundle.main.bundleURL.appending(path: "Contents/Helpers/VRChat Pictures.app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if let identifier = Bundle(url: viewer)?.bundleIdentifier {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: identifier)
        }
        let finished: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { _, error in
            if let error { NSLog("Could not open the pictures. %@", error.localizedDescription) }
            done()
        }
        if let url = link.flatMap(URL.init(string:)) {
            NSWorkspace.shared.open([url], withApplicationAt: viewer, configuration: configuration, completionHandler: finished)
        } else {
            NSWorkspace.shared.openApplication(at: viewer, configuration: configuration, completionHandler: finished)
        }
    }
}

@main
enum Main {
    @MainActor static func main() {
        // The viewer runs this for the widgets. It has no window or Dock icon.
        guard CommandLine.arguments.contains("--update-widgets") else { return VRChatForMacApp.main() }
        Task.detached {
            await WidgetExport.update(Screenshot.folders(.standard),
                                      fetchArtworks: CommandLine.arguments.contains("--fetch-artworks"))
            exit(0)
        }
        dispatchMain()
    }
}

struct VRChatForMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("VRChat", id: "startup") {
            StartupSplash(runtime: .shared)
        }
        .windowResizability(.contentSize)
        .windowStyle(.plain)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        .defaultWindowPlacement { content, context in
            let display = context.defaultDisplay
            let size = content.sizeThatFits(.unspecified)
            // The splash opens on the primary display (the one with the menu bar), like
            // first-run Settings. Sign-in and agreement windows later follow the splash.
            let primary = NSScreen.screens.first
            // SwiftUI only places windows on its default display. On another display, the
            // splash's window binding moves the splash to the primary display before showing it.
            guard let primary, screen(for: display) == primary else { return WindowPlacement(size: size) }

            // SwiftUI flips the requested y using the selected display's local bounds.
            let frame = primary.frame
            let position = CGPoint(x: frame.midX - size.width / 2,
                                   y: display.bounds.maxY - frame.midY - size.height / 2)
            return WindowPlacement(position, size: size)
        }
    }

    private func screen(for display: DisplayProxy) -> NSScreen? {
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
