// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices

/// The launcher owns Accessibility access. The executor receives only the
/// current state through its per-session host notification.
@MainActor
final class MissionControlObserver: NSObject {
    // Keep in sync with window.m.
    private enum State: UInt64 { case unavailable, closed, open }
    private static let opened = "AXExposeShowAllWindows"
    private static let frontWindows = "AXExposeShowFrontWindows"
    private static let closed = "AXExposeExit"

    // WindowServer's Dock swipe event on macOS 26. The public event tap has
    // no symbolic constants for these fields. The tap sees only this event type.
    fileprivate enum DockSwipe {
        static let mask: CGEventMask = 1 << 30
        static let subtype = CGEventField(rawValue: 110)!
        static let axis = CGEventField(rawValue: 123)!
        static let phase = CGEventField(rawValue: 132)!
        static let swipe: Int64 = 23
        static let vertical: Int64 = 2
        static let began: Int64 = 1
        static let ended: Int64 = 4
        static let cancelled: Int64 = 8
    }

    private let name: String
    private let token: Int32
    private var refreshToken: Int32?
    private var state = State.unavailable
    private var observer: AXObserver?
    private var dockPID: pid_t?
    private var dock: AXUIElement?
    private var gestureTap: CFMachPort?
    private var unconfirmedEntry = false
    private var gestureExitCheck: Task<Void, Never>?
    // The game was frontmost when the overview opened.
    private var gameAtEntry: NSRunningApplication?
    private var returnDeadline: Date?
    // System UI that can keep focus after the overview closes without the user choosing it.
    private static let overviewApps: Set<String> = ["com.apple.WindowManager", "com.apple.dock"]

    static var hasAccess: Bool { AXIsProcessTrusted() }

    private static var askedThisLaunch = false
    private var hadAccess = false
    private var accessTimer: Timer?
    // The prompt has been shown once. Afterwards the user turns access on in System Settings.
    private static let promptShownKey = "accessibilityPromptShown"
    // The code directory hash of the build the user granted access to.
    private static let grantedBuildKey = "accessibilityGrantedBuild"

    private static let buildHash: String? = {
        var code: SecCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code as! SecStaticCode, [], &info) == errSecSuccess,
              let unique = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }()

    /// Shows the system Accessibility prompt. This app is ad-hoc signed, so a grant
    /// covers one build only. After an update the old entry still exists. It hides
    /// the app in System Settings and suppresses the prompt. Clear this app's own
    /// entry first. That is harmless when there is none or the user denied access.
    private static func askForAccess() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        Task.detached {
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", "Accessibility", bundleID]
            reset.standardOutput = FileHandle.nullDevice
            reset.standardError = FileHandle.nullDevice
            if (try? reset.run()) != nil { reset.waitUntilExit() }
            await MainActor.run {
                guard !hasAccess else { return }
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            }
        }
    }

    /// Asks once ever. A user who declines turns access on in System Settings.
    /// The one exception restores a grant that an update voided.
    private static func askIfAppropriate() {
        let preferences = UserDefaults.standard
        let grantedBuild = preferences.string(forKey: grantedBuildKey)
        if grantedBuild != nil, grantedBuild == buildHash {
            preferences.removeObject(forKey: grantedBuildKey)  // the user revoked it
            return
        }
        guard grantedBuild != nil || !preferences.bool(forKey: promptShownKey), !askedThisLaunch else { return }
        askedThisLaunch = true
        preferences.set(true, forKey: promptShownKey)
        preferences.removeObject(forKey: grantedBuildKey)
        askForAccess()
    }

    private static func recordGrant() {
        UserDefaults.standard.set(buildHash, forKey: grantedBuildKey)
    }

    private func watchAccess() {
        hadAccess = Self.hasAccess
        if hadAccess { Self.recordGrant() } else { Self.askIfAppropriate() }
        accessTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkAccess() }
        }
    }

    private func checkAccess() {
        let access = Self.hasAccess
        guard access != hadAccess else { return }
        hadAccess = access
        if access {
            Self.recordGrant()
        } else {
            UserDefaults.standard.removeObject(forKey: Self.grantedBuildKey)  // revoked by the user
        }
        refresh()
    }

    init?(name: String) {
        var token: Int32 = 0
        guard notify_register_check(name, &token) == NOTIFY_STATUS_OK else { return nil }
        self.name = name
        self.token = token
        super.init()

        let workspace = NSWorkspace.shared.notificationCenter
        for transition in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspace.addObserver(self, selector: #selector(workspaceChanged(_:)), name: transition, object: nil)
        }
        for transition in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspace.addObserver(self, selector: #selector(dockChanged(_:)), name: transition, object: nil)
        }
        var refreshToken: Int32 = 0
        if notify_register_dispatch("\(name).refresh", &refreshToken, .main, { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }) == NOTIFY_STATUS_OK {
            self.refreshToken = refreshToken
        }
        refresh()
        watchAccess()
    }

    func stop() {
        accessTimer?.invalidate()
        accessTimer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        removeObserver()
        if let refreshToken { notify_cancel(refreshToken) }
        notify_cancel(token)
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        refresh()
        returnFocusToGame()
    }

    @objc private func dockChanged(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard app?.bundleIdentifier == "com.apple.dock" else { return }
        refresh()
    }

    func refresh() {
        guard Self.hasAccess,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
                .first(where: { !$0.isTerminated }) else {
            removeObserver()
            publish(.unavailable)
            return
        }
        if dockPID == app.processIdentifier {
            // Some returns can miss the exit callback. Focus/space changes and
            // clicks addressed to the game can ask us to confirm the overview closed.
            if state == .open, !unconfirmedEntry, overviewIsOpen() == false { publish(.closed) }
            return
        }
        removeObserver()

        let dock = AXUIElementCreateApplication(app.processIdentifier)
        var newObserver: AXObserver?
        let status = AXObserverCreate(app.processIdentifier, { _, _, notification, context in
            guard let context else { return }
            let owner = Unmanaged<MissionControlObserver>.fromOpaque(context).takeUnretainedValue()
            let notification = notification as String
            MainActor.assumeIsolated { owner.handleDockNotification(notification) }
        }, &newObserver)
        guard status == .success, let newObserver else {
            publish(.unavailable)
            return
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        for notification in [Self.opened, Self.closed] {
            guard AXObserverAddNotification(newObserver, dock, notification as CFString, context) == .success else {
                publish(.unavailable)
                return
            }
        }
        // The same vertical gesture stream is used for App Exposé.
        AXObserverAddNotification(newObserver, dock, Self.frontWindows as CFString, context)
        self.observer = newObserver
        self.dock = dock
        dockPID = app.processIdentifier
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
        publish(overviewIsOpen() == true ? .open : .closed)
        observeGesture()
    }

    private func handleDockNotification(_ notification: String) {
        gestureExitCheck?.cancel()
        gestureExitCheck = nil
        unconfirmedEntry = false
        publish(notification == Self.closed ? .closed : .open)
    }

    // A listen-only tap needs Input Monitoring on macOS 26. A tap that passes
    // every event through unchanged needs only the Accessibility access this
    // observer already has. It runs on its own thread so a busy main thread
    // cannot delay the system's gesture.
    private func observeGesture() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: DockSwipe.mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let owner = Unmanaged<MissionControlObserver>.fromOpaque(context).takeUnretainedValue()
                let disabled = type == .tapDisabledByTimeout || type == .tapDisabledByUserInput
                let phase: Int64? = disabled ? nil : MissionControlObserver.verticalSwipePhase(event)
                if disabled || phase != nil {
                    DispatchQueue.main.async { MainActor.assumeIsolated { owner.handleGesture(phase: phase) } }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: context
        ) else { return }
        gestureTap = tap
        nonisolated(unsafe) let port = tap  // CFMachPort is thread-safe
        let thread = Thread {
            guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            CFRunLoopRun()  // returns once removeObserver() invalidates the tap
        }
        thread.name = "Dock swipe tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    nonisolated private static func verticalSwipePhase(_ event: CGEvent) -> Int64? {
        guard event.getIntegerValueField(DockSwipe.subtype) == DockSwipe.swipe,
              event.getIntegerValueField(DockSwipe.axis) == DockSwipe.vertical else { return nil }
        return event.getIntegerValueField(DockSwipe.phase)
    }

    private func handleGesture(phase: Int64?) {
        guard let gestureTap else { return }
        guard let phase else {
            CGEvent.tapEnable(tap: gestureTap, enable: true)
            checkUnconfirmedExit()
            return
        }
        switch phase {
        case DockSwipe.began where state == .closed:
            unconfirmedEntry = true
            publish(.open)
        case DockSwipe.ended, DockSwipe.cancelled:
            checkUnconfirmedExit()
        default:
            break
        }
    }

    private func checkUnconfirmedExit() {
        guard unconfirmedEntry else { return }
        gestureExitCheck?.cancel()
        gestureExitCheck = Task { [weak self] in
            // An interrupted gesture normally produces AXExposeExit as the
            // animation finishes. Recheck once if the Dock never calls back.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            unconfirmedEntry = false
            gestureExitCheck = nil
            refresh()
        }
    }

    private func overviewIsOpen() -> Bool? {
        guard let dock else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(dock, kAXChildrenAttribute as CFString, &value) == .success,
              let children = value as? [AXUIElement] else { return nil }
        for child in children {
            var identifier: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, kAXIdentifierAttribute as CFString, &identifier) == .success,
               identifier as? String == "mc" {
                return true
            }
        }
        return false
    }

    private func removeObserver() {
        gestureExitCheck?.cancel()
        gestureExitCheck = nil
        unconfirmedEntry = false
        if let gestureTap { CFMachPortInvalidate(gestureTap) }
        gestureTap = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        dock = nil
        dockPID = nil
    }

    private func publish(_ newState: State) {
        guard state != newState else { return }
        if notify_set_state(token, newState.rawValue) == NOTIFY_STATUS_OK {
            let previous = state
            state = newState
            notify_post(name)
            if newState == .open {
                let front = NSWorkspace.shared.frontmostApplication
                gameAtEntry = Self.isGame(front) ? front : nil
                returnDeadline = nil
            } else if previous == .open, newState == .closed, gameAtEntry != nil {
                returnDeadline = Date().addingTimeInterval(1)
                returnFocusToGame()
            }
        }
    }

    private static func isGame(_ app: NSRunningApplication?) -> Bool {
        guard let executable = app?.executableURL?.resolvingSymlinksInPath() else { return false }
        return executable == Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/VRChat").resolvingSymlinksInPath()
    }

    // An interrupted swipe can leave WindowManager frontmost. Give focus back to the game
    // the user was playing, but keep any app they chose from the overview.
    private func returnFocusToGame() {
        guard let game = gameAtEntry, let deadline = returnDeadline, state == .closed else { return }
        guard Date() < deadline, !game.isTerminated, let front = NSWorkspace.shared.frontmostApplication else {
            gameAtEntry = nil
            returnDeadline = nil
            return
        }
        if front.processIdentifier == game.processIdentifier { return }  // macOS may still move focus
        gameAtEntry = nil
        returnDeadline = nil
        guard let id = front.bundleIdentifier, Self.overviewApps.contains(id) else { return }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(game.processIdentifier),
                                     kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
}
