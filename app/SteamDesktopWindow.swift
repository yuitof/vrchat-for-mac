// SPDX-License-Identifier: MIT
import AppKit
import Carbon

@MainActor
final class SteamDesktopWindow: NSWindowController, NSWindowDelegate {
    private let desktop = DesktopView()
    private let instructions = NSTextField(wrappingLabelWithString: "")
    private let connectionStatus = NSTextField(wrappingLabelWithString: "")
    private let reconnect = NSButton(title: "Reconnect", target: nil, action: nil)
    private let fullDesktop = NSButton(title: "Show Full Desktop", target: nil, action: nil)
    private var connection: SteamDesktopConnection?
    private var streaming: Task<Void, Never>?
    private var connectTimeout: Task<Void, Never>?
    private var previousActivationPolicy: NSApplication.ActivationPolicy?
    private let password: String
    var cancelSignIn: (() -> Void)?

    init(password: String) {
        self.password = password
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 520, height: 360)
        window.delegate = self
        window.center()

        instructions.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        connectionStatus.textColor = NSColor.white.withAlphaComponent(0.85)
        connectionStatus.alignment = .center
        reconnect.target = self
        reconnect.action = #selector(connect)
        fullDesktop.target = self
        fullDesktop.action = #selector(showFullDesktop)
        fullDesktop.isHidden = true

        guard let content = window.contentView else { return }
        let header = NSStackView(views: [instructions, fullDesktop])
        header.spacing = 12
        let overlay = NSStackView(views: [connectionStatus, reconnect])
        overlay.orientation = .vertical
        overlay.spacing = 12
        for view in [desktop, header, overlay] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            desktop.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            desktop.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            desktop.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            desktop.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            overlay.centerXAnchor.constraint(equalTo: desktop.centerXAnchor),
            overlay.centerYAnchor.constraint(equalTo: desktop.centerYAnchor),
            overlay.widthAnchor.constraint(lessThanOrEqualTo: desktop.widthAnchor, constant: -32),
        ])
        window.initialFirstResponder = desktop
    }

    required init?(coder: NSCoder) { nil }

    func show(signIn: Bool) {
        let policy = NSApp.activationPolicy()
        if policy != .regular, NSApp.setActivationPolicy(.regular) {
            previousActivationPolicy = policy
        }
        window?.title = signIn ? "Steam Sign-In" : "Steam Desktop"
        instructions.stringValue = signIn
            ? "Scan Steam’s QR code with the Steam Mobile app, or sign in below."
            : "Steam is running in the virtual machine."
        if connection == nil, window?.isVisible != true { connect() }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func focusSignIn(geometry: String) {
        guard window?.isVisible == true else { return }
        var values: [String: Int] = [:]
        for line in geometry.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, let value = Int(pair[1]), (-16384...16384).contains(value) else { continue }
            values[String(pair[0])] = value
        }
        guard let x = values["X"], let y = values["Y"],
              let width = values["WIDTH"], let height = values["HEIGHT"], width > 0, height > 0 else { return }
        // Leave room for the guest window frame and window-manager coordinate offsets.
        desktop.viewport = CGRect(x: x, y: y, width: width, height: height).insetBy(dx: -32, dy: -48)
        fullDesktop.isHidden = false
    }

    @objc private func showFullDesktop() {
        desktop.viewport = nil
        fullDesktop.isHidden = true
        window?.makeFirstResponder(desktop)
    }

    @objc private func connect() {
        disconnect()
        connectionStatus.stringValue = "Connecting to Steam…"
        connectionStatus.isHidden = false
        reconnect.isHidden = true
        let session = SteamDesktopConnection()
        connection = session
        let password = self.password
        streaming = Task.detached { [weak self] in
            do {
                try await session.stream(password: password) { [weak self] image in
                    self?.display(image, from: session)
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? LocalizedError)?.errorDescription ?? "Could not connect to the Steam desktop."
                await self?.connectionFailed(message, session: session)
            }
        }
        connectTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            self?.connectionFailed("The Steam desktop did not respond.", session: session)
        }
    }

    private func display(_ image: CGImage, from session: SteamDesktopConnection) {
        guard connection === session else { return }
        if desktop.connection == nil { window?.makeFirstResponder(desktop) }
        connectTimeout?.cancel()
        connectTimeout = nil
        desktop.connection = session
        desktop.image = image
        connectionStatus.isHidden = true
        reconnect.isHidden = true
    }

    private func connectionFailed(_ message: String, session: SteamDesktopConnection) {
        guard connection === session else { return }
        disconnect()
        connectionStatus.stringValue = message
        connectionStatus.isHidden = false
        reconnect.isHidden = false
    }

    private func disconnect() {
        connectTimeout?.cancel()
        connectTimeout = nil
        desktop.releaseInput()
        streaming?.cancel()
        streaming = nil
        connection?.cancel()
        connection = nil
        desktop.connection = nil
        desktop.image = nil
    }

    func windowDidResignKey(_ notification: Notification) { desktop.releaseInput() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let cancelSignIn else { return true }
        cancelSignIn()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        disconnect()
        showFullDesktop()
        if let previousActivationPolicy {
            NSApp.setActivationPolicy(previousActivationPolicy)
            self.previousActivationPolicy = nil
        }
    }
}

@MainActor
private final class DesktopView: NSView {
    var connection: SteamDesktopConnection?
    var image: CGImage? {
        didSet { updateImage() }
    }
    var viewport: CGRect? {
        didSet { updateImage() }
    }
    private var displayedRect: CGRect = .zero
    private var downKeys: [UInt16: [UInt32]] = [:]
    private var buttons: UInt8 = 0
    private var lastPointer = (x: 0, y: 0)
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        setAccessibilityElement(true)
        setAccessibilityLabel("Steam guest display")
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resignFirstResponder() -> Bool {
        releaseInput()
        return super.resignFirstResponder()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func updateImage() {
        guard let image else {
            displayedRect = .zero
            layer?.contents = nil
            return
        }
        let desktop = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if let viewport {
            let region = desktop.intersection(viewport)
            if !region.isEmpty, let crop = image.cropping(to: region) {
                displayedRect = region
                layer?.contents = crop
                return
            }
        }
        displayedRect = desktop
        layer?.contents = image
    }

    override func mouseDown(with event: NSEvent) { click(event, mask: 1, down: true) }
    override func mouseUp(with event: NSEvent) { click(event, mask: 1, down: false) }
    override func rightMouseDown(with event: NSEvent) { click(event, mask: 4, down: true) }
    override func rightMouseUp(with event: NSEvent) { click(event, mask: 4, down: false) }
    override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { click(event, mask: 2, down: true) } }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { click(event, mask: 2, down: false) } }
    override func mouseMoved(with event: NSEvent) { move(event) }
    override func mouseDragged(with event: NSEvent) { move(event) }
    override func rightMouseDragged(with event: NSEvent) { move(event) }
    override func otherMouseDragged(with event: NSEvent) { move(event) }

    private func position(_ event: NSEvent, clamp: Bool) -> (x: Int, y: Int)? {
        guard !displayedRect.isEmpty, bounds.width > 0, bounds.height > 0 else { return nil }
        let width = displayedRect.width, height = displayedRect.height
        let scale = min(bounds.width / width, bounds.height / height)
        let rect = CGRect(x: bounds.midX - width * scale / 2, y: bounds.midY - height * scale / 2,
                          width: width * scale, height: height * scale)
        let point = convert(event.locationInWindow, from: nil)
        guard clamp || rect.contains(point) else { return nil }
        return (Int(displayedRect.minX) + min(Int(width) - 1, max(0, Int((point.x - rect.minX) / scale))),
                Int(displayedRect.minY) + min(Int(height) - 1, max(0, Int((rect.maxY - point.y) / scale))))
    }

    private func click(_ event: NSEvent, mask: UInt8, down: Bool) {
        guard let point = position(event, clamp: !down) else { return }
        if down {
            window?.makeFirstResponder(self)
            buttons |= mask
        } else {
            buttons &= ~mask
        }
        lastPointer = point
        connection?.pointer(x: point.x, y: point.y, buttons: buttons)
    }

    private func move(_ event: NSEvent) {
        guard let point = position(event, clamp: buttons != 0) else { return }
        lastPointer = point
        connection?.pointer(x: point.x, y: point.y, buttons: buttons)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let point = position(event, clamp: false) else { return }
        lastPointer = point
        let axes: [(CGFloat, UInt8, UInt8)] = [(event.scrollingDeltaY, 8, 16), (event.scrollingDeltaX, 32, 64)]
        for (delta, positive, negative) in axes where delta != 0 {
            connection?.pointer(x: point.x, y: point.y, buttons: buttons | (delta > 0 ? positive : negative))
            connection?.pointer(x: point.x, y: point.y, buttons: buttons)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let connection else { return }
        if let key = Self.specialKeys[Int(event.keyCode)] {
            connection.key(key, down: true)
            downKeys[event.keyCode] = [key]
            return
        }
        let text = event.modifierFlags.contains(.control) ? event.charactersIgnoringModifiers : event.characters
        guard let text else { return }
        let keys = text.unicodeScalars.compactMap { scalar -> UInt32? in
            switch scalar.value {
            case 0x20...0x7e, 0xa0...0xff: scalar.value
            case 0x100...0x10ffff where !(0xf700...0xf8ff).contains(scalar.value): 0x01000000 | scalar.value
            default: nil
            }
        }
        for key in downKeys.updateValue(keys, forKey: event.keyCode) ?? [] where !keys.contains(key) {
            connection.key(key, down: false)
        }
        for key in keys { connection.key(key, down: true) }
    }

    override func keyUp(with event: NSEvent) {
        for key in downKeys.removeValue(forKey: event.keyCode) ?? [] { connection?.key(key, down: false) }
    }

    override func flagsChanged(with event: NSEvent) {
        let modifier: (NSEvent.ModifierFlags, UInt32)
        switch Int(event.keyCode) {
        case kVK_Shift: modifier = (.shift, 0xffe1)
        case kVK_RightShift: modifier = (.shift, 0xffe2)
        case kVK_Control: modifier = (.control, 0xffe3)
        case kVK_RightControl: modifier = (.control, 0xffe4)
        default: return  // Option and Caps Lock already affect the typed characters.
        }
        let down = event.modifierFlags.contains(modifier.0) && downKeys[event.keyCode] == nil
        if down { downKeys[event.keyCode] = [modifier.1] }
        else { downKeys.removeValue(forKey: event.keyCode) }
        connection?.key(modifier.1, down: down)
    }

    func releaseInput() {
        for keys in downKeys.values {
            for key in keys { connection?.key(key, down: false) }
        }
        downKeys.removeAll()
        if buttons != 0 {
            connection?.pointer(x: lastPointer.x, y: lastPointer.y, buttons: 0)
            buttons = 0
        }
    }

    private static let specialKeys: [Int: UInt32] = [
        kVK_Delete: 0xff08, kVK_Tab: 0xff09, kVK_Return: 0xff0d, kVK_ANSI_KeypadEnter: 0xff0d,
        kVK_Escape: 0xff1b, kVK_Home: 0xff50, kVK_LeftArrow: 0xff51, kVK_UpArrow: 0xff52,
        kVK_RightArrow: 0xff53, kVK_DownArrow: 0xff54, kVK_PageUp: 0xff55, kVK_PageDown: 0xff56,
        kVK_End: 0xff57, kVK_ForwardDelete: 0xffff,
    ]
}
