// SPDX-License-Identifier: MIT
//
// Settings as a Liquid Glass sidebar over the right side of the game window (ADR-0048). One piece
// of glass is the button in the window's corner and grows into the sidebar, which shades the game
// around it. scripts/build-app.sh builds this with SettingsForm.swift into libvfm_sidebar.dylib. A
// build with an SDK older than macOS 26 has no sidebar, and the game keeps the Settings window.
#if compiler(>=6.2)
import AppKit
import SwiftUI

@available(macOS 26.0, *)
@objc(VfmGameSidebarController)
@MainActor
final class GameSidebar: NSObject, VfmGameSidebar {
    private weak var gameView: NSView?
    private let model: SidebarModel
    private let openChanged: () -> Void
    private let overlay: SidebarOverlay
    private let titlebarPassage: TitlebarPassage

    init(window: NSWindow, gameView: NSView, settingsSocket: String,
         openChanged: @escaping () -> Void, activateLauncher: @escaping () -> Void) {
        self.gameView = gameView
        self.openChanged = openChanged
        model = SidebarModel(socketPath: settingsSocket, activateLauncher: activateLauncher)
        overlay = SidebarOverlay(model: model)
        titlebarPassage = TitlebarPassage(to: overlay)
        super.init()
        model.open = { [weak self] in self?.isOpen = true }
        model.close = { [weak self] in self?.isOpen = false }
        overlay.frame = gameView.bounds
        gameView.addSubview(overlay)
        // An empty toolbar gives the window the larger corners, and puts the close button in the
        // center of its corner as the glass button is in this one.
        let toolbar = NSToolbar()
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = titlebarPassage
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)
        // The settings are then in the glass from the start when it first grows.
        model.load()
    }

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            if isOpen { show() } else { hide() }
            titlebarPassage.coversSidebar = isOpen
            openChanged()
        }
    }

    var showsButton: Bool {
        get { model.showsButton }
        set {
            guard newValue != model.showsButton else { return }
            overlay.isHidden = false
            withAnimation(.easeOut(duration: newValue ? 0.15 : 0.35)) {
                model.showsButton = newValue
            } completion: { [self] in hideUnusedOverlay() }
        }
    }

    var buttonFrame: NSRect {
        model.showsButton && !isOpen ? overlay.convert(SidebarLayout.buttonFrame(in: overlay.bounds), to: nil) : .zero
    }

    private func show() {
        model.load()
        model.presentsSettings = true
        overlay.isHidden = false
        // Lay the settings out in the button's glass first, so that they grow with it.
        overlay.layoutSubtreeIfNeeded()
        overlay.window?.makeFirstResponder(overlay)
        DispatchQueue.main.async { [self] in
            guard isOpen else { return }
            withAnimation(animation(.spring(duration: 0.5, bounce: 0.24))) { model.expanded = true }
        }
    }

    private func hide() {
        model.answerConfirmation(false)
        withAnimation(animation(.spring(duration: 0.36, bounce: 0.1))) {
            model.expanded = false
        } completion: { [self] in
            guard !isOpen else { return }
            // Their keyboard shortcuts go too: the Escape key is the game's again.
            model.presentsSettings = false
            hideUnusedOverlay()
        }
    }

    /// During play there is nothing over the game to draw or to take clicks.
    private func hideUnusedOverlay() {
        if !isOpen, !model.presentsSettings, !model.showsButton { overlay.isHidden = true }
    }

    private func animation(_ animation: Animation) -> Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .linear(duration: 0) : animation
    }
}

/// The corners of the window and of the sidebar and the round button share one center.
private enum SidebarLayout {
    /// The corner radius of a window with a toolbar in macOS 26.
    static let windowCornerRadius: CGFloat = 26
    /// From the window to the sidebar, and from the sidebar to its round buttons.
    static let margin: CGFloat = 6
    static let cornerRadius = windowCornerRadius - margin
    static let buttonSize = (cornerRadius - margin) * 2
    /// From the window's corner. The sidebar's Cancel button takes the place of the button.
    static let buttonInset = margin * 2

    static let cardInset: CGFloat = 10
    static let cardCornerRadius: CGFloat = 12
    static let rowInset: CGFloat = 16
    static let textInset = cardInset + rowInset
    static let rowHeight: CGFloat = 46
    /// Of the game under and close around the sidebar.
    static let dimming = 0.4
    /// How far around the sidebar half of the dimming reaches.
    static let shade: CGFloat = 40
    /// Of what is under clear glass, so that white text is legible on it.
    static let glassDimming = 0.35

    /// As high as the settings, which scroll in a window that is lower.
    static func size(in game: CGSize, settingsHeight: CGFloat) -> CGSize {
        CGSize(width: max(buttonSize, min(400, game.width - margin * 2)),
               height: max(buttonSize, min(settingsHeight, game.height - margin * 2)))
    }

    static func frame(in game: NSRect, settingsHeight: CGFloat) -> NSRect {
        let size = size(in: game.size, settingsHeight: settingsHeight)
        return NSRect(x: game.maxX - margin - size.width, y: game.maxY - margin - size.height,
                      width: size.width, height: size.height)
    }

    static func buttonFrame(in game: NSRect) -> NSRect {
        NSRect(x: game.maxX - buttonInset - buttonSize, y: game.maxY - buttonInset - buttonSize,
               width: buttonSize, height: buttonSize)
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
    @Published var showsButton = true
    @Published var presentsSettings = false
    /// What the settings need at the sidebar's width, without scrolling.
    @Published private(set) var headerHeight: CGFloat = 66
    @Published private(set) var rowsHeight: CGFloat = 160
    @Published private(set) var footerHeight: CGFloat = 66
    var settingsHeight: CGFloat { headerHeight + rowsHeight + footerHeight }
    let mouse = MousePress()
    var open: () -> Void = {}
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

    func measured(header: CGFloat? = nil, rows: CGFloat? = nil, footer: CGFloat? = nil) {
        // An error or a note makes an open sidebar higher.
        withAnimation(expanded ? .smooth(duration: 0.25) : nil) {
            if let header { headerHeight = header }
            if let rows { rowsHeight = rows }
            if let footer { footerHeight = footer }
        }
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

/// One piece of glass, which is the button or the sidebar.
@available(macOS 26.0, *)
private struct SidebarView: View {
    @ObservedObject var model: SidebarModel
    @State private var press = LiquidPress()

    var body: some View {
        GeometryReader { geometry in
            glass(SidebarLayout.size(in: geometry.size, settingsHeight: model.settingsHeight))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .ignoresSafeArea()
        // Clear glass over the dimmed game has light text in light mode too.
        .environment(\.colorScheme, .dark)
    }

    private func glass(_ size: CGSize) -> some View {
        let expanded = model.expanded
        let button = SidebarLayout.buttonSize
        // The glass grows around the button's place, and what is in it stays where it is.
        let shift = SidebarLayout.margin
        let closeButton = UnitPoint(x: 1 - (shift + button / 2) / size.width, y: (shift + button / 2) / size.height)
        return ZStack(alignment: .topTrailing) {
            if model.presentsSettings {
                settings
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(expanded ? 1 : 0.6, anchor: closeButton)
                    .blur(radius: expanded ? 0 : 16)
                    .opacity(expanded ? 1 : 0)
                    .offset(x: expanded ? 0 : shift, y: expanded ? 0 : -shift)
            }
            Button("Settings", systemImage: "square.and.pencil", action: model.open)
                .labelStyle(GlassIconStyle(offset: CGSize(width: -0.5, height: -1)))
                .buttonStyle(LiquidPressReader(mouse: model.mouse, press: $press))
                .help("Settings (⌘,)")
                .blur(radius: expanded ? 8 : 0)
                .opacity(expanded ? 0 : 1)
                .offset(x: expanded ? -shift : 0, y: expanded ? shift : 0)
                .allowsHitTesting(!expanded)
                .accessibilityHidden(expanded)
        }
        .frame(width: expanded ? size.width : button, height: expanded ? size.height : button,
               alignment: .topTrailing)
        .liquidGlass(in: RoundedRectangle(cornerRadius: expanded ? SidebarLayout.cornerRadius : button / 2,
                                          style: .circular),
                     press: expanded ? LiquidPress() : press, dimming: SidebarLayout.glassDimming,
                     shadow: expanded ? 28 : 7)
        .background {
            // The shade on the game, which fades out around the sidebar.
            RoundedRectangle(cornerRadius: SidebarLayout.cornerRadius + SidebarLayout.shade)
                .fill(.black.opacity(expanded ? SidebarLayout.dimming : 0))
                .padding(-SidebarLayout.shade)
                .blur(radius: SidebarLayout.shade)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .opacity(expanded || model.showsButton ? 1 : 0)
        .padding([.top, .trailing], expanded ? SidebarLayout.margin : SidebarLayout.buttonInset)
    }

    @ViewBuilder
    private var settings: some View {
        if let draft = model.draft {
            GlassSettings(model: model, draft: draft)
        } else if let error = model.loadError {
            VStack(spacing: 12) {
                Text(error).multilineTextAlignment(.center)
                Button(action: model.load) { Text("Try Again").padding(.horizontal, 14).frame(minHeight: 32) }
                    .buttonStyle(LiquidButtonStyle(mouse: model.mouse))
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
        ScrollView {
            VStack(spacing: 20) {
                if let error = draft.error {
                    Text(error)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, SidebarLayout.rowInset)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                GlassCard(title: "Virtual machine", appliesNextLaunch: draft.virtualMachineChangesPending) {
                    VirtualMachineRows(draft: draft)
                }
                GlassCard(title: "Screenshots", appliesNextLaunch: draft.screenshotChangesPending) {
                    ScreenshotRows(draft: draft)
                }
                GlassCard(title: "Webcam") { WebcamRows(draft: draft) }
            }
            .padding(SidebarLayout.cardInset)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.measured(rows: $0) }
            .padding(.top, model.headerHeight)
            .padding(.bottom, model.footerHeight)
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
        // The system's own effect under bars does not blur anything inside clear glass.
        .scrollEdgeEffectHidden(true, for: .all)
        .coordinateSpace(.settings)
        .environment(\.settingsBars, SettingsBars(top: model.headerHeight, bottom: model.footerHeight))
        .mask { fadeUnderBars }
        .overlay(alignment: .top) {
            header.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.measured(header: $0) }
        }
        .overlay(alignment: .bottom) {
            footer.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.measured(footer: $0) }
        }
        .font(.system(size: 14))
        .labeledContentStyle(GlassRowStyle())
        .textFieldStyle(.plain)
        .buttonBorderShape(.capsule)
        .environment(\.usesGlassControls, true)
        .disabled(model.confirmation != nil)
        .overlay { if model.confirmation != nil { confirmation } }
    }

    /// Rows and their cards are faint under the title and gone at the edge of the glass.
    private var fadeUnderBars: some View {
        VStack(spacing: 0) {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.35), location: 0.55),
                                   .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom)
                .frame(height: model.headerHeight)
            Color.black
            LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black.opacity(0.35), location: 0.45),
                                   .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
                .frame(height: model.footerHeight)
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 0) {
                Text("VRChat for Mac")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(height: SidebarLayout.buttonSize)
                    .accessibilityAddTraits(.isHeader)
                // Selectable, so it can be pasted into a bug report.
                Text("Version \(draft.snapshot.buildVersion)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.leading, SidebarLayout.textInset)
            Spacer()
            // The shortcut works when no view has the keyboard, as after its text field went away.
            Button("Cancel", systemImage: "xmark", action: model.cancel)
                .labelStyle(GlassIconStyle())
                .buttonStyle(LiquidButtonStyle(mouse: model.mouse))
                .keyboardShortcut(.cancelAction)
                .help("Cancel")
        }
        .padding([.top, .trailing], SidebarLayout.margin)
        .padding(.bottom, 8)
        .background(ClickShield())
    }

    private var footer: some View {
        HStack {
            ResetButton(mouse: model.mouse, action: draft.restoreDefaults)
                .disabled(draft.showsDefaults)
                .help("Use this Mac’s recommended settings. The disk keeps its capacity. Apply saves them.")
            Spacer()
            Button(action: model.applyAndClose) { GlassText("Apply") }
                .buttonStyle(LiquidButtonStyle(mouse: model.mouse, tint: .accentColor))
                .disabled(!draft.hasChanges || draft.applying)
        }
        .padding([.bottom, .horizontal], SidebarLayout.margin)
        .padding(.top, 8)
        .background(ClickShield())
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(SettingsConfirmation.message)
                .font(.system(size: 14, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button { model.answerConfirmation(false) } label: {
                    Text(SettingsConfirmation.keepEditing).frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(LiquidButtonStyle(mouse: model.mouse))
                .keyboardShortcut(.cancelAction)
                Button { model.answerConfirmation(true) } label: {
                    Text(SettingsConfirmation.permit).frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(LiquidButtonStyle(mouse: model.mouse, tint: .accentColor))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(maxWidth: 320)
        .liquidGlass(in: .rect(cornerRadius: 28), dimming: 0.5, shadow: 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.25))
        .transition(.scale(scale: 1.1).combined(with: .opacity))
    }
}

/// The heights that the header and the footer cover of the scrolling settings.
private struct SettingsBars: Equatable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
}

private struct SettingsBarsKey: EnvironmentKey {
    static let defaultValue = SettingsBars()
}

extension EnvironmentValues {
    fileprivate var settingsBars: SettingsBars {
        get { self[SettingsBarsKey.self] }
        set { self[SettingsBarsKey.self] = newValue }
    }
}

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace {
    fileprivate static var settings: NamedCoordinateSpace { .named("settings") }
}

/// Blurs a row more the further it has scrolled under the header or the footer.
private struct BlurUnderBars: ViewModifier {
    @Environment(\.settingsBars) private var bars

    func body(content: Content) -> some View {
        content.visualEffect { [bars] effect, geometry in
            let row = geometry.frame(in: .settings)
            let height = geometry.bounds(of: .settings)?.height ?? .infinity
            let covered = max(bars.top - row.minY, row.maxY - (height - bars.bottom))
            return effect.blur(radius: 9 * min(max(covered / max(row.height, 1), 0), 1))
        }
    }
}

/// Keeps clicks on a bar from the rows under it.
private struct ClickShield: View {
    var body: some View { Color.clear.contentShape(Rectangle()).onTapGesture {} }
}

/// A rounded group of rows, as in iOS lists.
@available(macOS 26.0, *)
private struct GlassCard<Content: View>: View {
    var title: LocalizedStringKey?
    var appliesNextLaunch = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, SidebarLayout.rowInset)
                    .accessibilityAddTraits(.isHeader)
                    .modifier(BlurUnderBars())
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        row
                            .frame(maxWidth: .infinity, minHeight: SidebarLayout.rowHeight, alignment: .leading)
                            .padding(.horizontal, SidebarLayout.rowInset)
                            .modifier(BlurUnderBars())
                            .modifier(HoverLight(isFirst: row.id == rows.first?.id, isLast: row.id == rows.last?.id))
                        if row.id != rows.last?.id { Divider().padding(.horizontal, SidebarLayout.rowInset) }
                    }
                }
            }
            .background(.white.opacity(0.1), in: .rect(cornerRadius: SidebarLayout.cardCornerRadius))
            if appliesNextLaunch {
                Text("Applies next launch")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, SidebarLayout.rowInset)
                    .modifier(BlurUnderBars())
            }
        }
    }
}

/// Makes a row a little brighter under the pointer.
private struct HoverLight: ViewModifier {
    /// The first and the last row have the corners of the card.
    let isFirst: Bool
    let isLast: Bool
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let top = isFirst ? SidebarLayout.cardCornerRadius : 0
        let bottom = isLast ? SidebarLayout.cardCornerRadius : 0
        let row = UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                         bottomTrailingRadius: bottom, topTrailingRadius: top)
        content
            .background(.white.opacity(isHovered && isEnabled ? 0.1 : 0), in: row)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .animation(.easeOut(duration: 0.15), value: isHovered)
    }
}

@available(macOS 26.0, *)
private struct GlassRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 0)
            configuration.content.foregroundStyle(.secondary)
        }
    }
}

@available(macOS 26.0, *)
private struct GlassIconStyle: LabelStyle {
    /// Centers a symbol that is heavier on one side.
    var offset = CGSize.zero

    func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .font(.system(size: 13.5, weight: .semibold))
            .offset(offset)
            .frame(width: SidebarLayout.buttonSize, height: SidebarLayout.buttonSize)
            .contentShape(Circle())
            .accessibilityLabel { _ in configuration.title }
    }
}

/// A bin that turns into its name under the pointer.
@available(macOS 26.0, *)
private struct ResetButton: View {
    let mouse: MousePress
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let showsName = isHovered && isEnabled
        Button(action: action) {
            ZStack {
                if showsName {
                    GlassText("Reset").transition(.blurReplace)
                } else {
                    Label("Reset", systemImage: "trash").labelStyle(GlassIconStyle()).transition(.blurReplace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(LiquidButtonStyle(mouse: mouse, foreground: .red, isTransparent: true))
        .animation(.spring(duration: 0.3, bounce: 0.2), value: showsName)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Reset")
    }
}

/// The text of a button that is as high as the round ones.
private struct GlassText: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .padding(.horizontal, 16)
            .frame(height: SidebarLayout.buttonSize)
            .contentShape(Capsule())
    }
}

/// How a finger on Liquid Glass changes it in iOS: it swells, lights up and stretches with the drag.
private struct LiquidPress: Equatable {
    var isPressed = false
    var drag = CGSize.zero

    /// The drag, held back more the further it goes.
    private var pull: CGSize {
        let length = hypot(drag.width, drag.height)
        guard isPressed, length > 0 else { return .zero }
        let held = 14 * tanh(length / 48) / length
        return CGSize(width: drag.width * held, height: drag.height * held)
    }

    var offset: CGSize { CGSize(width: pull.width / 2, height: pull.height / 2) }

    /// Small and wide glass grow by the same distance. The system's glass cannot be turned, so it
    /// stretches only along its sides.
    func scale(_ size: CGSize) -> CGSize {
        guard isPressed else { return CGSize(width: 1, height: 1) }
        let along = abs(pull.width), down = abs(pull.height)
        return CGSize(width: 1 + (6 + along - down / 2) / max(size.width, 1),
                      height: 1 + (6 + down - along / 2) / max(size.height, 1))
    }

    var animation: Animation {
        isPressed ? .spring(duration: 0.22, bounce: 0.35) : .spring(duration: 0.5, bounce: 0.55)
    }
}

/// Where the mouse went down in the sidebar, and how far it has been dragged since. SwiftUI's button
/// reports a press only with the release on the Mac, and a gesture for it can lose the click.
@MainActor
private final class MousePress: ObservableObject {
    struct Drag: Equatable {
        let start: CGPoint
        var translation = CGSize.zero
    }

    @Published private(set) var drag: Drag?
    private var downTime = 0.0
    private var clicks = 0

    func down(at point: CGPoint) {
        clicks += 1
        downTime = ProcessInfo.processInfo.systemUptime
        drag = Drag(start: point)
    }

    func dragged(to point: CGPoint) {
        guard let start = drag?.start else { return }
        drag?.translation = CGSize(width: point.x - start.x, height: point.y - start.y)
    }

    /// A quick click shows for long enough to be seen.
    func up() {
        let click = clicks
        let left = downTime + 0.12 - ProcessInfo.processInfo.systemUptime
        guard left > 0 else { return drag = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { [self] in if click == clicks { drag = nil } }
    }
}

/// Reports a press on the button to the glass around it.
private struct LiquidPressReader: ButtonStyle {
    let mouse: MousePress
    @Binding var press: LiquidPress

    func makeBody(configuration: Configuration) -> some View {
        Label(label: configuration.label, mouse: mouse, press: $press)
    }

    private struct Label: View {
        let label: Configuration.Label
        let mouse: MousePress
        @Binding var press: LiquidPress
        @State private var frame = CGRect.zero
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            label
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
                .onReceive(mouse.$drag) { drag in
                    let pressed = drag.flatMap { isEnabled && frame.contains($0.start) ? $0 : nil }
                    let new = LiquidPress(isPressed: pressed != nil, drag: pressed?.translation ?? .zero)
                    if new != press { press = new }
                }
        }
    }
}

/// A capsule of glass. Its label gives it its size.
@available(macOS 26.0, *)
private struct LiquidButtonStyle: ButtonStyle {
    let mouse: MousePress
    var tint: Color?
    var foreground = Color.white
    /// Only the outline of the glass, over the glass of the sidebar.
    var isTransparent = false

    func makeBody(configuration: Configuration) -> some View { Button(style: self, configuration: configuration) }

    private struct Button: View {
        let style: LiquidButtonStyle
        let configuration: Configuration
        @State private var press = LiquidPress()
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            LiquidPressReader(mouse: style.mouse, press: $press).makeBody(configuration: configuration)
                .foregroundStyle(isEnabled ? AnyShapeStyle(style.foreground) : AnyShapeStyle(.tertiary))
                .liquidGlass(in: Capsule(), glass: style.isTransparent ? .identity : .clear,
                             tint: isEnabled ? style.tint?.opacity(0.5) : nil, press: press,
                             shadow: isEnabled && !style.isTransparent ? 4 : 0)
        }
    }
}

@available(macOS 26.0, *)
extension View {
    /// Glass with the light on its edge, the shadow and the press that it has in iOS.
    fileprivate func liquidGlass(in shape: some InsettableShape, glass: Glass = .clear, tint: Color? = nil,
                                 press: LiquidPress = LiquidPress(), dimming: Double = 0,
                                 shadow: CGFloat) -> some View {
        modifier(LiquidGlass(shape: shape, glass: glass, tint: tint, press: press, dimming: dimming, shadow: shadow))
    }
}

@available(macOS 26.0, *)
private struct LiquidGlass<Outline: InsettableShape>: ViewModifier {
    let shape: Outline
    let glass: Glass
    let tint: Color?
    let press: LiquidPress
    /// Glass on glass is over what the lower one has dimmed.
    let dimming: Double
    let shadow: CGFloat

    func body(content: Content) -> some View {
        content
            // The light of a press, behind the label.
            .background(.white.opacity(press.isPressed ? 0.35 : 0))
            .clipShape(shape)
            .glassEffect(glass.tint(tint), in: shape)
            .background { shape.fill(.black.opacity(dimming)).allowsHitTesting(false).accessibilityHidden(true) }
            .overlay { edge.allowsHitTesting(false).accessibilityHidden(true) }
            .background { dropShadow.allowsHitTesting(false).accessibilityHidden(true) }
            .visualEffect { [press] effect, geometry in
                effect.scaleEffect(press.scale(geometry.size)).offset(press.offset)
            }
            .animation(press.animation, value: press)
    }

    /// A glint at the top left, which the glass also bends to the opposite corner.
    private var edge: some View {
        let light = LinearGradient(stops: [.init(color: .white.opacity(0.7), location: 0),
                                           .init(color: .white.opacity(0.12), location: 0.3),
                                           .init(color: .white.opacity(0.08), location: 0.7),
                                           .init(color: .white.opacity(0.5), location: 1)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
        return shape.strokeBorder(light, lineWidth: 1)
    }

    /// Only around the glass, which would otherwise show it through.
    private var dropShadow: some View {
        ZStack {
            shape.fill(.black.opacity(0.45)).blur(radius: shadow).offset(y: shadow / 3)
            shape.fill(.black).blendMode(.destinationOut)
        }
        .compositingGroup()
        .opacity(shadow > 0 ? 1 : 0)
    }
}

/// The title bar's end, over the corner of the game view, where the title bar would take the clicks
/// to drag the window. The glass under it gets them instead.
@available(macOS 26.0, *)
private final class TitlebarPassage: NSView {
    private let overlay: SidebarOverlay

    /// The rest of the title bar drags the window.
    var coversSidebar = false {
        didSet {
            let sidebar = SidebarLayout.size(in: overlay.bounds.size, settingsHeight: 0).width + SidebarLayout.margin
            setFrameSize(NSSize(width: coversSidebar ? sidebar : Self.size.width, height: frame.height))
        }
    }
    private static let size = NSSize(width: SidebarLayout.windowCornerRadius * 2,
                                     height: SidebarLayout.windowCornerRadius * 2)

    init(to overlay: SidebarOverlay) {
        self.overlay = overlay
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // In fullscreen the title bar has its own window.
        guard let superview, let parent = overlay.superview, window === overlay.window, !overlay.isHidden,
              frame.contains(point) else { return nil }
        return overlay.hitTest(parent.convert(point, from: superview))
    }
}

/// Covers the game view. Clicks beside the glass go to the game view, which closes the sidebar.
/// The sidebar takes the mouse and keyboard events that its controls leave.
@available(macOS 26.0, *)
private final class SidebarOverlay: NSView {
    private final class Content: NSHostingView<SidebarView> {
        /// The button leaves the keyboard to the game.
        override var acceptsFirstResponder: Bool { rootView.model.expanded && super.acceptsFirstResponder }

        private var mouse: MousePress { rootView.model.mouse }

        override func mouseDown(with event: NSEvent) {
            mouse.down(at: convert(event.locationInWindow, from: nil))
            super.mouseDown(with: event)
        }

        override func mouseDragged(with event: NSEvent) {
            mouse.dragged(to: convert(event.locationInWindow, from: nil))
            super.mouseDragged(with: event)
        }

        override func mouseUp(with event: NSEvent) {
            mouse.up()
            super.mouseUp(with: event)
        }
    }

    private let model: SidebarModel

    init(model: SidebarModel) {
        self.model = model
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        autoresizingMask = [.width, .height]
        let content = Content(rootView: SidebarView(model: model))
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
        let glass = model.expanded ? SidebarLayout.frame(in: bounds, settingsHeight: model.settingsHeight)
            : model.showsButton ? SidebarLayout.buttonFrame(in: bounds) : .zero
        return glass.contains(convert(point, from: superview)) ? super.hitTest(point) : nil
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
