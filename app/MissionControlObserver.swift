// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices

/// Watches the system UI that takes the keyboard and pointer away from a focused game:
/// Mission Control, App Exposé and the Cmd-Tab app switcher (Dock), Notification Center,
/// Control Center and Spotlight, which also shows Apps. Everything is event-driven through Accessibility.
/// The launcher owns that access. The executor receives only the combined state
/// through its per-session host notification, plus a release pulse.
@MainActor
final class MissionControlObserver: NSObject {
    // Keep in sync with window.m.
    private enum State: UInt64 { case unavailable, closed, open }
    private static let opened = "AXExposeShowAllWindows"
    private static let frontWindows = "AXExposeShowFrontWindows"
    private static let closed = "AXExposeExit"
    private static let dockID = "com.apple.dock"
    // The Cmd-Tab app switcher belongs to the Dock and announces itself by focusing this list.
    private static let switcherSubrole = "AXProcessSwitcherList"
    // Panels announce that they took the keyboard with a focused-window change. A
    // notification banner creates a window without taking focus, so it does not count.
    private static let panelIDs: Set<String> = ["com.apple.notificationcenterui", "com.apple.controlcenter", "com.apple.Spotlight"]

    private let name: String
    private let token: Int32
    private var refreshToken: Int32?
    private var state = State.unavailable
    private var observers: [pid_t: AXObserver] = [:]
    private var dockPID: pid_t?
    private var dock: AXUIElement?
    private var overviewOpen = false
    private var openPanels: [pid_t: AXUIElement] = [:]

    static var hasAccess: Bool { AXIsProcessTrusted() }

    private static var askedThisLaunch = false
    private var hadAccess = false
    private var accessChecks: [Task<Void, Never>] = []
    // System Settings posts this when any app's Accessibility switch changes.
    private static let accessChanged = Notification.Name("com.apple.accessibility.api")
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

    // Checked once at launch, while the splash is up, then only when the system says
    // an Accessibility switch changed. No polling.
    private func watchAccess() {
        hadAccess = Self.hasAccess
        if hadAccess { Self.recordGrant() } else { Self.askIfAppropriate() }
        // The launcher is a background app during play; AppKit can hold distributed
        // notifications for inactive apps, so ask for immediate delivery.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(accessChanged(_:)), name: Self.accessChanged, object: nil,
            suspensionBehavior: .deliverImmediately)
    }

    // Bring the stored grant up to date with the live state. Called on shutdown, so a
    // notification missed during the session cannot mislead the next launch.
    private static func reconcileGrant() {
        if hasAccess {
            recordGrant()
        } else if UserDefaults.standard.string(forKey: grantedBuildKey) == buildHash {
            UserDefaults.standard.removeObject(forKey: grantedBuildKey)  // revoked by the user
        }
    }

    // The trust state can lag the notification, so check twice.
    @objc private func accessChanged(_ notification: Notification) {
        accessChecks.forEach { $0.cancel() }
        accessChecks = [0.5, 3].map { delay in
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.checkAccess()
            }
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
            workspace.addObserver(self, selector: #selector(systemUIChanged(_:)), name: transition, object: nil)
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
        Self.reconcileGrant()
        accessChecks.forEach { $0.cancel() }
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        removeObservers()
        if let refreshToken { notify_cancel(refreshToken) }
        notify_cancel(token)
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        refresh()
    }

    @objc private func systemUIChanged(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let id = app.bundleIdentifier, id == Self.dockID || Self.panelIDs.contains(id) else { return }
        if notification.name == NSWorkspace.didTerminateApplicationNotification {
            forget(app.processIdentifier)
        }
        refresh()
    }

    func refresh() {
        guard Self.hasAccess,
              let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: Self.dockID)
                .first(where: { !$0.isTerminated }) else {
            removeObservers()
            publish(.unavailable)
            return
        }
        if dockPID != dockApp.processIdentifier {
            if let dockPID { forget(dockPID) }
            let pid = dockApp.processIdentifier
            // App Exposé and the app switcher are optional; the overview itself is required.
            guard observe(pid, required: [Self.opened, Self.closed],
                          optional: [Self.frontWindows, kAXFocusedUIElementChangedNotification]) else {
                publish(.unavailable)
                return
            }
            dockPID = pid
            dock = AXUIElementCreateApplication(pid)
            overviewOpen = overviewIsOpen() == true
        }
        for id in Self.panelIDs {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id)
            where !app.isTerminated && observers[app.processIdentifier] == nil {
                _ = observe(app.processIdentifier, required: [kAXFocusedWindowChangedNotification],
                            optional: [kAXApplicationHiddenNotification])
            }
        }
        // A missed callback must not leave input blocked. Focus and Space changes,
        // and clicks addressed to the game, ask for this check.
        if overviewOpen, overviewIsOpen() == false { overviewOpen = false }
        for (pid, element) in openPanels where !panelIsOpen(pid, element) { openPanels[pid] = nil }
        publishCurrent()
    }

    private func observe(_ pid: pid_t, required: [String], optional: [String]) -> Bool {
        var newObserver: AXObserver?
        let status = AXObserverCreate(pid, { _, element, notification, context in
            guard let context else { return }
            let owner = Unmanaged<MissionControlObserver>.fromOpaque(context).takeUnretainedValue()
            let notification = notification as String
            MainActor.assumeIsolated { owner.handle(notification, element: element) }
        }, &newObserver)
        guard status == .success, let newObserver else { return false }
        let app = AXUIElementCreateApplication(pid)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for notification in required {
            guard AXObserverAddNotification(newObserver, app, notification as CFString, context) == .success else { return false }
        }
        for notification in optional {
            AXObserverAddNotification(newObserver, app, notification as CFString, context)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
        observers[pid] = newObserver
        return true
    }

    private func handle(_ notification: String, element: AXUIElement) {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        switch notification {
        case Self.opened, Self.frontWindows:
            overviewOpen = true
        case Self.closed:
            if overviewOpen {
                overviewOpen = false
            } else {
                // A swipe that was cancelled before the overview opened. Keys pressed
                // during the gesture can have lost their key-up to the Dock.
                notify_post("\(name).release")
            }
        case kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification:
            // A panel's window, or the Dock's app switcher, took the keyboard. Its
            // destruction closes it. Other focus moves inside the Dock do not count.
            if pid == dockPID, Self.subrole(of: element) != Self.switcherSubrole { return }
            guard let observer = observers[pid] else { return }
            AXObserverAddNotification(observer, element, kAXUIElementDestroyedNotification as CFString,
                                      Unmanaged.passUnretained(self).toOpaque())
            openPanels[pid] = element
        case kAXUIElementDestroyedNotification, kAXApplicationHiddenNotification:
            if let entry = openPanels.first(where: { $0.key == pid || CFEqual($0.value, element) }) {
                openPanels[entry.key] = nil
            }
        default:
            return
        }
        publishCurrent()
    }

    private static func subrole(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value)
        return value as? String
    }

    // The element still exists and, for a panel, its process still has a focused window.
    private func panelIsOpen(_ pid: pid_t, _ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else { return false }
        if pid == dockPID { return true }
        return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString,
                                             &value) == .success && value != nil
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

    private func forget(_ pid: pid_t) {
        if let observer = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        openPanels[pid] = nil
        if pid == dockPID {
            dockPID = nil
            dock = nil
            overviewOpen = false
        }
    }

    private func removeObservers() {
        for pid in Array(observers.keys) { forget(pid) }
        openPanels.removeAll()
    }

    private func publishCurrent() {
        guard state != .unavailable || dockPID != nil else { return }
        publish(overviewOpen || !openPanels.isEmpty ? .open : .closed)
    }

    private func publish(_ newState: State) {
        guard state != newState else { return }
        if notify_set_state(token, newState.rawValue) == NOTIFY_STATUS_OK {
            state = newState
            notify_post(name)
        }
    }
}
