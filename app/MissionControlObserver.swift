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
    // no symbolic constants for these fields. Listen only to this event type.
    private enum DockSwipe {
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
    private var gestureSource: CFRunLoopSource?
    private var unconfirmedEntry = false
    private var gestureExitCheck: Task<Void, Never>?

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

    private func observeGesture() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: DockSwipe.mask, callback: { _, type, event, context in
                if let context {
                    let owner = Unmanaged<MissionControlObserver>.fromOpaque(context).takeUnretainedValue()
                    MainActor.assumeIsolated { owner.handleGesture(type: type, event: event) }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: context
        ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
        gestureTap = tap
        gestureSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func handleGesture(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let gestureTap { CGEvent.tapEnable(tap: gestureTap, enable: true) }
            checkUnconfirmedExit()
            return
        }
        guard event.getIntegerValueField(DockSwipe.subtype) == DockSwipe.swipe,
              event.getIntegerValueField(DockSwipe.axis) == DockSwipe.vertical else { return }

        switch event.getIntegerValueField(DockSwipe.phase) {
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
        if let gestureSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), gestureSource, .commonModes) }
        if let gestureTap { CFMachPortInvalidate(gestureTap) }
        gestureSource = nil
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
            state = newState
            notify_post(name)
        }
    }
}
