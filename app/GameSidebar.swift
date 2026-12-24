// SPDX-License-Identifier: MIT
//
// Settings as a Liquid Glass sidebar over the right side of the game window (ADR-0048). The
// glass button in the window's corner grows into the sidebar, above the dimmed game, and shrinks back.
// scripts/build-app.sh builds this with SettingsForm.swift into libvfm_sidebar.dylib. A build
// with an SDK older than macOS 26 has no sidebar, and the game keeps the Settings window.
#if compiler(>=6.2)
import AppKit
import SwiftUI

@available(macOS 26.0, *)
@objc(VfmGameSidebarController)
@MainActor
final class GameSidebar: NSObject, VfmGameSidebar {
    private weak var gameView: NSView?
    private let button = NSButton()
    private let titleBarSlot = NSView()
    private let model: SidebarModel
    private let openChanged: () -> Void
    /// Made when the sidebar first opens. It leaves the window while the sidebar is closed, so it
    /// costs the game nothing, and keeps edits that have not been applied.
    private var overlay: SidebarOverlay?

    init(window: NSWindow, gameView: NSView, settingsSocket: String,
         openChanged: @escaping () -> Void, activateLauncher: @escaping () -> Void) {
        self.gameView = gameView
        self.openChanged = openChanged
        model = SidebarModel(socketPath: settingsSocket, activateLauncher: activateLauncher)
        super.init()
        model.close = { [weak self] in self?.isOpen = false }
        addButton(to: window)
        // The settings are then in the glass from the start when it first grows.
        model.load()
    }

    private func addButton(to window: NSWindow) {
        button.image = NSImage(systemSymbolName: SidebarLayout.symbol, accessibilityDescription: nil)
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel("Settings")
        button.toolTip = "Settings (⌘,)"
        button.bezelStyle = .glass
        button.borderShape = .circle
        button.refusesFirstResponder = true
        button.target = self
        button.action = #selector(openFromButton)

        let size = SidebarLayout.buttonSize
        titleBarSlot.frame = NSRect(x: 0, y: 0, width: size + SidebarLayout.margin * 2, height: size)
        moveButtonToTitleBar()
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        accessory.view = titleBarSlot
        window.addTitlebarAccessoryViewController(accessory)
        // Fullscreen hides the title bar, so the button is then in the corner of the game.
        NotificationCenter.default.addObserver(self, selector: #selector(moveButtonToGame),
                                               name: NSWindow.didEnterFullScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(moveButtonToTitleBar),
                                               name: NSWindow.willExitFullScreenNotification, object: window)
    }

    @objc private func moveButtonToTitleBar() {
        let size = SidebarLayout.buttonSize
        button.frame = NSRect(x: 0, y: (titleBarSlot.bounds.height - size) / 2, width: size, height: size)
        button.autoresizingMask = [.minYMargin, .maxYMargin]
        titleBarSlot.addSubview(button)
    }

    @objc private func moveButtonToGame() {
        guard let gameView else { return }
        // The strip that the title bar would cover: the game leaves it to the Mac's pointer.
        let size = SidebarLayout.buttonSize, margin = SidebarLayout.fullscreenMargin
        button.frame = NSRect(x: gameView.bounds.maxX - margin - size, y: gameView.bounds.maxY - margin - size,
                              width: size, height: size)
        button.autoresizingMask = [.minXMargin, .minYMargin]
        gameView.addSubview(button, positioned: .below, relativeTo: overlay)
    }

    @objc private func openFromButton() { isOpen = true }

    var showsButton = true {
        didSet { if showsButton != oldValue { fadeButton() } }
    }

    private func fadeButton() {
        // The sidebar's glass stands in for the button until it has shrunk back.
        guard !isOpen, overlay?.superview == nil else { return }
        let shows = showsButton
        if shows { button.isHidden = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = shows ? 0.15 : 0.35
            button.animator().alphaValue = shows ? 1 : 0
        } completionHandler: {
            // Hidden, so that it takes no clicks.
            MainActor.assumeIsolated { if !self.showsButton { self.button.isHidden = true } }
        }
    }

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            if isOpen { show() } else { hide() }
            openChanged()
        }
    }

    private func show() {
        guard let gameView else { return }
        model.load()
        let overlay = overlay ?? SidebarOverlay(model: model)
        self.overlay = overlay
        if overlay.superview == nil {
            model.buttonInset = buttonInset(in: gameView)
            overlay.frame = gameView.bounds
            gameView.addSubview(overlay)
            // Draw the glass at the button's place first, so that it grows from there.
            overlay.layoutSubtreeIfNeeded()
        }
        overlay.window?.makeFirstResponder(overlay)
        DispatchQueue.main.async { [self] in
            guard isOpen else { return }
            button.isHidden = true
            withAnimation(animation(.spring(duration: 0.5, bounce: 0.24))) { model.expanded = true }
        }
    }

    private func hide() {
        model.answerConfirmation(false)
        if let gameView { model.buttonInset = buttonInset(in: gameView) }
        withAnimation(animation(.spring(duration: 0.36, bounce: 0.1))) {
            model.expanded = false
        } completion: { [self] in
            guard !isOpen else { return }
            button.isHidden = false
            button.alphaValue = 1
            overlay?.removeFromSuperview()
            if !showsButton { fadeButton() }
        }
    }

    private func animation(_ animation: Animation) -> Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .linear(duration: 0) : animation
    }

    /// The button's distance from the top right corner of the game.
    private func buttonInset(in gameView: NSView) -> NSSize {
        guard button.window === gameView.window else {
            return NSSize(width: SidebarLayout.fullscreenMargin, height: SidebarLayout.fullscreenMargin)
        }
        let frame = gameView.convert(button.bounds, from: button)
        return NSSize(width: gameView.bounds.maxX - frame.maxX, height: gameView.bounds.maxY - frame.maxY)
    }
}

private enum SidebarLayout {
    static let symbol = "sidebar.trailing"
    static let buttonSize: CGFloat = 24
    static let margin: CGFloat = 10
    /// The button's distance from the corner of the screen.
    static let fullscreenMargin: CGFloat = 8
    static let cornerRadius: CGFloat = 34
    static let cardInset: CGFloat = 12
    /// Concentric with the glass around it.
    static let cardCornerRadius = cornerRadius - cardInset
    static let rowHeight: CGFloat = 46
    static let dimming = 0.4

    static func size(in game: CGSize) -> CGSize {
        CGSize(width: max(buttonSize, min(400, game.width - margin * 2)),
               height: max(buttonSize, game.height - margin * 2))
    }
}

/// The sidebar's settings, kept by the launcher.
@available(macOS 26.0, *)
@MainActor
private final class SidebarModel: ObservableObject, SettingsActions {
    private static let unavailable = "The launcher did not respond. Try again."

    @Published private(set) var draft: SettingsDraft?
    @Published private(set) var loadError: String?
    /// The answer that the confirmation over the settings waits for.
    @Published private(set) var confirmation: CheckedContinuation<Bool, Never>?
    /// The glass has the sidebar's size, not the button's.
    @Published var expanded = false
    @Published var buttonInset = NSSize.zero
    var close: () -> Void = {}
    private let socketPath: String
    private let activateLauncher: () -> Void

    init(socketPath: String, activateLauncher: @escaping () -> Void) {
        self.socketPath = socketPath
        self.activateLauncher = activateLauncher
    }

    private func send(_ request: SettingsRequest) async -> SettingsReply? {
        do {
            let reply = try await SettingsClient.send(request, to: socketPath)
            if let draft {
                draft.follow(reply.snapshot)
            } else {
                draft = SettingsDraft(snapshot: reply.snapshot, actions: self)
            }
            return reply
        } catch {
            NSLog("Settings request failed. %@", error.localizedDescription)
            return nil
        }
    }

    func load() {
        loadError = nil
        Task { if await send(SettingsRequest(action: .load)) == nil { loadError = Self.unavailable } }
    }

    func settingsError(_ configuration: VMConfiguration) async -> String? {
        guard let reply = await send(SettingsRequest(action: .check, configuration: configuration)) else {
            return Self.unavailable
        }
        return reply.error
    }

    func confirmSettingsApply() async -> Bool {
        answerConfirmation(false)
        return await withCheckedContinuation { continuation in
            withAnimation(.spring(duration: 0.35, bounce: 0.2)) { confirmation = continuation }
        }
    }

    func answerConfirmation(_ permitted: Bool) {
        guard let continuation = confirmation else { return }
        withAnimation(.smooth(duration: 0.2)) { confirmation = nil }
        continuation.resume(returning: permitted)
    }

    func apply(_ configuration: VMConfiguration, cameraQuality: String) async -> String? {
        guard let reply = await send(SettingsRequest(action: .apply, configuration: configuration,
                                                     cameraQuality: cameraQuality)) else {
            return Self.unavailable
        }
        return reply.error
    }

    func chooseScreenshotsFolder(from current: String) async -> String? {
        // The sandbox keeps this process out of the user's folders, so the launcher shows the panel.
        activateLauncher()
        return await send(SettingsRequest(action: .chooseScreenshotsFolder))?.screenshotsFolder
    }

    func cancel() {
        if confirmation != nil {
            answerConfirmation(false)
        } else {
            draft?.discardChanges()
            close()
        }
    }

    func applyAndClose() {
        Task { if await draft?.apply() == true { close() } }
    }
}

/// The dimmed game and one piece of glass, which is the button or the sidebar.
@available(macOS 26.0, *)
private struct SidebarView: View {
    @ObservedObject var model: SidebarModel

    var body: some View {
        GeometryReader { geometry in
            Color.black.opacity(model.expanded ? SidebarLayout.dimming : 0)
                .overlay(alignment: .topTrailing) { glass(SidebarLayout.size(in: geometry.size)) }
        }
        .ignoresSafeArea()
    }

    private func glass(_ size: CGSize) -> some View {
        let expanded = model.expanded
        let button = SidebarLayout.buttonSize
        let shape = RoundedRectangle(cornerRadius: expanded ? SidebarLayout.cornerRadius : button / 2)
        return ZStack(alignment: .topTrailing) {
            // The settings keep their final size, and the growing glass uncovers them.
            settings
                .frame(width: size.width, height: size.height)
                .scaleEffect(expanded ? 1 : 0.5, anchor: .topTrailing)
                .blur(radius: expanded ? 0 : 16)
                .opacity(expanded ? 1 : 0)
            Image(systemName: SidebarLayout.symbol)
                .frame(width: button, height: button)
                .blur(radius: expanded ? 8 : 0)
                .opacity(expanded ? 0 : 1)
                .accessibilityHidden(true)
        }
        .frame(width: expanded ? size.width : button, height: expanded ? size.height : button,
               alignment: .topTrailing)
        .clipShape(shape)
        .glassEffect(.regular, in: shape)
        .padding(.top, expanded ? SidebarLayout.margin : model.buttonInset.height)
        .padding(.trailing, expanded ? SidebarLayout.margin : model.buttonInset.width)
    }

    @ViewBuilder
    private var settings: some View {
        if let draft = model.draft {
            GlassSettings(model: model, draft: draft)
        } else if let error = model.loadError {
            VStack(spacing: 12) {
                Text(error).multilineTextAlignment(.center)
                Button("Try Again", action: model.load)
                    .buttonStyle(.glass)
            }
            .padding()
        } else {
            ProgressView()
        }
    }
}

/// Settings laid out like a Liquid Glass sheet in iOS.
@available(macOS 26.0, *)
private struct GlassSettings: View {
    @ObservedObject var model: SidebarModel
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 20) {
                    if let error = draft.error {
                        Text(error)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                    GlassCard(title: "Virtual machine", appliesNextLaunch: draft.virtualMachineChangesPending) {
                        VirtualMachineRows(draft: draft)
                    }
                    GlassCard(title: "Screenshots", appliesNextLaunch: draft.screenshotChangesPending) {
                        ScreenshotRows(draft: draft)
                    }
                    GlassCard(title: "Webcam") { WebcamRows(draft: draft) }
                    GlassCard {
                        Button(action: draft.restoreDefaults) {
                            Text("Restore Defaults")
                                .frame(maxWidth: .infinity, minHeight: SidebarLayout.rowHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(draft.showsDefaults ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
                        .disabled(draft.showsDefaults)
                        .help("Use this Mac’s recommended settings. The disk keeps its capacity. Apply saves them.")
                    }
                }
                .padding(.horizontal, SidebarLayout.cardInset)
                .padding(.vertical, SidebarLayout.cardInset)
            }
            .scrollIndicators(.never)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        }
        .font(.system(size: 14))
        .labeledContentStyle(GlassRowStyle())
        .textFieldStyle(.plain)
        .buttonBorderShape(.capsule)
        .environment(\.usesGlassControls, true)
        .disabled(model.confirmation != nil)
        .overlay { if model.confirmation != nil { confirmation } }
    }

    private var header: some View {
        HStack {
            // The shortcut works when no view has the keyboard, as after its text field went away.
            Button("Cancel", systemImage: "xmark", action: model.cancel)
                .buttonStyle(.glass)
                .keyboardShortcut(.cancelAction)
                .help("Cancel")
            Spacer()
            VStack(spacing: 1) {
                Text("VRChat for Mac")
                    .font(.system(size: 16, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                // Selectable, so it can be pasted into a bug report.
                Text("Version \(draft.snapshot.buildVersion)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            Button("Apply", systemImage: "checkmark", action: model.applyAndClose)
                .buttonStyle(.glassProminent)
                .disabled(!draft.hasChanges || draft.applying)
                .help("Apply")
        }
        .labelStyle(GlassIconStyle())
        .buttonBorderShape(.circle)
        // The title bar over the sidebar's top would take clicks to drag the window.
        .padding(.top, 24)
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(SettingsConfirmation.message)
                .font(.system(size: 14, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button { model.answerConfirmation(false) } label: {
                    Text(SettingsConfirmation.keepEditing).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .keyboardShortcut(.cancelAction)
                Button { model.answerConfirmation(true) } label: {
                    Text(SettingsConfirmation.permit).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.extraLarge)
        }
        .padding(20)
        .frame(maxWidth: 320)
        .glassEffect(.regular, in: .rect(cornerRadius: SidebarLayout.cornerRadius))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.25))
        .transition(.scale(scale: 1.1).combined(with: .opacity))
    }
}

/// A rounded group of rows, as in iOS lists.
@available(macOS 26.0, *)
private struct GlassCard<Content: View>: View {
    var title: LocalizedStringKey?
    var appliesNextLaunch = false
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        row
                            .frame(maxWidth: .infinity, minHeight: SidebarLayout.rowHeight, alignment: .leading)
                            .padding(.horizontal, 16)
                        if row.id != rows.last?.id { Divider().padding(.horizontal, 16) }
                    }
                }
            }
            .background(.white.opacity(colorScheme == .dark ? 0.08 : 0.42),
                        in: .rect(cornerRadius: SidebarLayout.cardCornerRadius))
            if appliesNextLaunch {
                Text("Applies next launch")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
        }
    }
}

@available(macOS 26.0, *)
private struct GlassRowStyle: LabeledContentStyle {
    private struct Control: View {
        let configuration: Configuration
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            configuration.content
                .foregroundStyle(.secondary)
                // Menus keep their first text color when macOS changes between light and dark.
                .id(colorScheme)
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 0)
            Control(configuration: configuration)
        }
    }
}

@available(macOS 26.0, *)
private struct GlassIconStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 24, height: 28)
            .accessibilityLabel { _ in configuration.title }
    }
}

/// Covers the game view. Clicks beside the sidebar go to the game view, which closes it. The
/// sidebar takes the mouse and keyboard events that its controls leave.
@available(macOS 26.0, *)
private final class SidebarOverlay: NSView {
    private let model: SidebarModel

    init(model: SidebarModel) {
        self.model = model
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        let content = NSHostingView(rootView: SidebarView(model: model))
        // The window sets the content's size, not the other way around.
        content.sizingOptions = []
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Settings")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let size = SidebarLayout.size(in: bounds.size)
        let sidebar = NSRect(x: bounds.maxX - SidebarLayout.margin - size.width, y: SidebarLayout.margin,
                             width: size.width, height: size.height)
        return model.expanded && sidebar.contains(convert(point, from: superview)) ? super.hitTest(point) : nil
    }

    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { model.cancel() }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\u{1b}" { model.cancel() }
    }
    override func keyUp(with event: NSEvent) {}
    override func flagsChanged(with event: NSEvent) {}
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}
#endif
