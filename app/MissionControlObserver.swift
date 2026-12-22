// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices

/// The launcher owns Accessibility access. The executor receives only the
/// current state through its per-session host notification.
@MainActor
final class MissionControlObserver: NSObject {
    // Keep in sync with window.m.
    private enum State: UInt64 { case unavailable, closed, open }
    nonisolated private static let opened = "AXExposeShowAllWindows"
    private static let closed = "AXExposeExit"

    private let name: String
    private let token: Int32
    private var refreshToken: Int32?
    private var state = State.unavailable
    private var observer: AXObserver?
    private var dockPID: pid_t?
    private var dock: AXUIElement?

    static var hasAccess: Bool { AXIsProcessTrusted() }

    static func requestAccess() -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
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
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        removeObserver()
        if let refreshToken { notify_cancel(refreshToken) }
        notify_cancel(token)
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        refresh()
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
            if state == .open, overviewIsOpen() == false { publish(.closed) }
            return
        }
        removeObserver()

        let dock = AXUIElementCreateApplication(app.processIdentifier)
        var newObserver: AXObserver?
        let status = AXObserverCreate(app.processIdentifier, { _, _, notification, context in
            guard let context else { return }
            let owner = Unmanaged<MissionControlObserver>.fromOpaque(context).takeUnretainedValue()
            let opened = notification as String == MissionControlObserver.opened
            MainActor.assumeIsolated { owner.publish(opened ? .open : .closed) }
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
        self.observer = newObserver
        self.dock = dock
        dockPID = app.processIdentifier
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
        publish(overviewIsOpen() == true ? .open : .closed)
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
            state = newState
            notify_post(name)
        }
    }
}
