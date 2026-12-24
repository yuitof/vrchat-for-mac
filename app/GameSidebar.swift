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
            withAnimation(animation(newValue ? .spring(duration: 0.45, bounce: 0.4) : .smooth(duration: 0.3))) {
                model.showsButton = newValue
            } completion: { [self] in hideUnusedOverlay() }
        }
    }

    var buttonFrame: NSRect {
        model.showsButton && !isOpen ? overlay.convert(SidebarLayout.buttonFrame(in: overlay.bounds), to: nil) : .zero
    }

    var backdropFrame: NSRect { overlay.convert(SidebarLayout.buttonFrame(in: overlay.bounds), to: nil) }

    func updateBackdrop(withRed red: CGFloat, green: CGFloat, blue: CGFloat) {
        let new = Backdrop(red: red, green: green, blue: blue, after: model.backdrop)
        guard new.differs(from: model.backdrop) else { return }
        withAnimation(.easeInOut(duration: 0.35)) { model.backdrop = new }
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
        Task { await model.save(withCapacity: true) }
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

/// The color of the game under the round button, which turns dark on a bright one as in iOS.
private struct Backdrop: Equatable {
    var red = 1.0, green = 1.0, blue = 1.0
    var isBright = false

    init() {}

    /// Between bright and dark, the button stays as it is.
    init(red: CGFloat, green: CGFloat, blue: CGFloat, after old: Backdrop) {
        (self.red, self.green, self.blue) = (red, green, blue)
        isBright = 0.2126 * red + 0.7152 * green + 0.0722 * blue > (old.isBright ? 0.5 : 0.6)
    }

    func differs(from old: Backdrop) -> Bool {
        isBright != old.isBright || max(abs(red - old.red), abs(green - old.green), abs(blue - old.blue)) > 0.04
    }

    /// For the icon: nearly black or white, with a little of the game's color.
    var label: Color {
        let base = isBright ? 0.0 : 1.0, share = isBright ? 0.25 : 0.15
        func mix(_ value: Double) -> Double { base + (value - base) * share }
        return Color(.sRGB, red: mix(red), green: mix(green), blue: mix(blue))
    }

    /// Of a button on the sidebar, which is darker than the game.
    var fill: Double { isBright ? 0.6 : 0.16 }
}

/// The corners of the window and of the sidebar and the round button share one center.
private enum SidebarLayout {
    /// The corner radius of a window with a toolbar in macOS 26.
    static let windowCornerRadius: CGFloat = 26
    /// From the window to the sidebar.
    static let margin: CGFloat = 3
    static let cornerRadius = windowCornerRadius - margin
    /// From the sidebar to its round buttons.
    static let buttonMargin: CGFloat = 7
    static let buttonSize = (cornerRadius - buttonMargin) * 2
    /// From the window's corner. The sidebar's Close button takes the place of the button.
    static let buttonInset = margin + buttonMargin

    static let cardInset: CGFloat = 13
    static let cardCornerRadius: CGFloat = 12
    static let rowInset: CGFloat = 16
    static let rowHeight: CGFloat = 46
    /// Of the game under and close around the sidebar.
    static let dimming = 0.4
    /// How far around the sidebar half of the dimming reaches.
    static let shade: CGFloat = 40
    /// How much of what is under clear glass is blurred, so that white text is legible on it.
    static let haze = 0.7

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
    /// The glass has the sidebar's size, not the button's.
    @Published var expanded = false
    /// The list of folders for screenshots is open.
    @Published var showsLocations = false
    @Published var highlightedLocation: Int?
    @Published var locationDrag: LocationDrag?
    /// When the drag that is under way opened the list.
    var locationDragOpened: TimeInterval?

    struct LocationDrag: Equatable {
        var start: CGPoint
        var location: CGPoint
        var isOver: Bool
    }

    @Published var showsButton = true
    @Published var backdrop = Backdrop()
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
    private var saving: Task<Bool, Never>?
    private var nextSave: Task<Void, Never>?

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

    /// The rows say what applies at the next launch.
    func confirmSettingsApply() async -> Bool { true }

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

    /// Saves when the user has stopped changing for a moment, as a held button repeats.
    func saveSoon() {
        nextSave?.cancel()
        nextSave = Task {
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            await save(withCapacity: false)
        }
    }

    /// One save at a time, in order.
    @discardableResult
    func save(withCapacity: Bool) async -> Bool {
        let previous = saving
        let task = Task {
            _ = await previous?.value
            return await draft?.save(withCapacity: withCapacity) ?? true
        }
        saving = task
        return await task.value
    }

    /// Closing saves. A capacity that this Mac cannot have is explained first.
    func saveAndClose() {
        guard !showsLocations else { return showsLocations = false }
        guard draft?.capacityEdited == true else { return close() }
        Task { if await save(withCapacity: true) { close() } }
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
        // Hidden, the button is a drop of glass without a size. Glass does not fade.
        let isShown = expanded || model.showsButton
        let drop = isShown ? button : 0
        // The glass grows around the button's place, and what is in it stays where it is.
        let shift = SidebarLayout.buttonMargin
        let closeButton = UnitPoint(x: 1 - (shift + button / 2) / size.width, y: (shift + button / 2) / size.height)
        return ZStack(alignment: .topTrailing) {
            if model.presentsSettings {
                settings
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(expanded ? 1 : 0.6, anchor: closeButton)
                    .blur(radius: expanded ? 0 : 16)
                    // The growing glass uncovers the settings. They give way to the icon at its size.
                    .animation(expanded ? .easeOut(duration: 0.08) : .easeIn(duration: 0.1).delay(0.16)) {
                        $0.opacity(expanded ? 1 : 0)
                    }
                    .offset(x: expanded ? 0 : shift, y: expanded ? 0 : -shift)
            }
            Button("Settings", systemImage: "square.and.pencil", action: model.open)
                .labelStyle(GlassIconStyle(offset: CGSize(width: -0.5, height: -1)))
                .buttonStyle(LiquidPressReader(mouse: model.mouse, press: $press))
                .foregroundStyle(model.backdrop.label)
                .help("Settings (⌘,)")
                .scaleEffect(isShown ? 1 : 0.3)
                .blur(radius: expanded || !isShown ? 8 : 0)
                .animation(expanded ? .easeOut(duration: 0.08) : .easeOut(duration: 0.12).delay(0.16)) {
                    $0.opacity(expanded ? 0 : 1)
                }
                .offset(x: expanded ? -shift : 0, y: expanded ? shift : 0)
                .allowsHitTesting(!expanded)
                .accessibilityHidden(expanded)
        }
        .frame(width: expanded ? size.width : button, height: expanded ? size.height : button,
               alignment: .topTrailing)
        .frame(width: expanded ? size.width : drop, height: expanded ? size.height : drop)
        .modifier(LiquidGlass(shape: RoundedRectangle(cornerRadius: expanded ? SidebarLayout.cornerRadius : drop / 2,
                                                      style: .circular),
                              press: expanded ? LiquidPress() : press,
                              isBright: model.backdrop.isBright && !expanded, shadow: expanded ? 28 : 7))
        .background {
            // The shade on the game, which fades out around the sidebar.
            RoundedRectangle(cornerRadius: SidebarLayout.cornerRadius + SidebarLayout.shade)
                .fill(.black.opacity(expanded ? SidebarLayout.dimming : 0))
                .padding(-SidebarLayout.shade)
                .blur(radius: SidebarLayout.shade)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .padding([.top, .trailing], expanded ? SidebarLayout.margin : SidebarLayout.buttonInset + (button - drop) / 2)
    }

    @ViewBuilder
    private var settings: some View {
        if let draft = model.draft {
            GlassSettings(model: model, draft: draft)
        } else if let error = model.loadError {
            VStack(spacing: 12) {
                Text(error).multilineTextAlignment(.center)
                Button(action: model.load) { Text("Try Again").padding(.horizontal, 14).frame(minHeight: 32) }
                    .buttonStyle(FlatButtonStyle(mouse: model.mouse))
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
        .environment(\.choiceControl) { AnyView(GlassChoices(picker: $0)) }
        .environment(\.locationControl, AnyView(LocationControl(model: model, draft: draft)))
        .overlayPreferenceValue(LocationAnchor.self) { anchor in
            if let anchor {
                GeometryReader { LocationList(model: model, draft: draft, size: $0.size, control: $0[anchor]) }
            }
        }
        .onChange(of: draft.configuration) { model.saveSoon() }
        .onChange(of: draft.cameraQuality) { model.saveSoon() }
        .onSubmit { Task { await model.save(withCapacity: true) } }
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
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                Text("VRChat for Mac")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(height: SidebarLayout.buttonSize)
                    .accessibilityAddTraits(.isHeader)
                // Selectable, so it can be pasted into a bug report.
                Group {
                    Text("Version \(draft.snapshot.buildVersion)")
                    Text(draft.snapshot.mac)
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity)
            // The shortcut works when no view has the keyboard, as after its text field went away.
            Button("Close", systemImage: "xmark", action: model.saveAndClose)
                .labelStyle(GlassIconStyle())
                .buttonStyle(FlatButtonStyle(mouse: model.mouse, foreground: model.backdrop.label,
                                               fill: model.backdrop.fill))
                .keyboardShortcut(.cancelAction)
                .help("Close")
        }
        .padding([.top, .horizontal], SidebarLayout.buttonMargin)
        .padding(.bottom, 8)
        .background(ClickShield())
    }

    private var footer: some View {
        HStack {
            ResetButton(mouse: model.mouse, action: draft.restoreDefaults)
                .disabled(draft.showsDefaults)
                .help("Use this Mac’s recommended settings. The disk keeps its capacity.")
            Spacer()
        }
        .padding([.bottom, .horizontal], SidebarLayout.buttonMargin)
        .padding(.top, 8)
        .background(ClickShield())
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
            // A second line of a label is its detail.
            VStack(alignment: .leading, spacing: 1) {
                Group(subviews: configuration.label) { lines in
                    lines.first
                    ForEach(lines.dropFirst()) { $0.font(.system(size: 11)).foregroundStyle(.secondary) }
                }
            }
            Spacer(minLength: 0)
            configuration.content.foregroundStyle(.secondary)
        }
    }
}

/// Choices side by side or in a list, with a thumb on the current one. The thumb follows the pointer,
/// stretches with its speed and springs to a choice.
@available(macOS 26.0, *)
private struct GlassChoices: View {
    let picker: ChoicePicker
    /// The center of the thumb along the choices while it is held.
    @State private var held: CGFloat?
    /// From the center of the thumb to the pointer.
    @State private var grip: CGFloat = 0
    @State private var stretch: CGFloat = 0
    @State private var widestName: CGFloat = 0
    @GestureState private var isDragging = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private static let height: CGFloat = 28
    private static let maximumWidth: CGFloat = 214

    private var isVertical: Bool { picker.axis == .vertical }
    private var count: CGFloat { CGFloat(max(picker.choices.count, 1)) }
    private var selected: Int { picker.choices.firstIndex { $0.id == picker.selection } ?? 0 }

    /// The size of one choice.
    private var item: CGSize {
        CGSize(width: isVertical ? min(max(widestName + 36, 120), Self.maximumWidth)
                   : min(max(widestName + 22, 56), Self.maximumWidth / count),
               height: Self.height)
    }

    private var size: CGSize {
        isVertical ? CGSize(width: item.width, height: item.height * count)
            : CGSize(width: item.width * count, height: item.height)
    }

    /// From one choice to the next.
    private var step: CGFloat { isVertical ? item.height : item.width }

    private func along(_ point: CGPoint) -> CGFloat { isVertical ? point.y : point.x }

    private func center(of index: Int) -> CGFloat { (CGFloat(index) + 0.5) * step }

    var body: some View {
        let isHeld = held != nil
        let position = held ?? center(of: selected)
        let center = isVertical ? CGPoint(x: size.width / 2, y: position) : CGPoint(x: position, y: size.height / 2)
        let thumb = thumb(isHeld: isHeld)
        names
            .foregroundStyle(.white.opacity(0.7))
            // The thumb has its own copy of what is under it.
            .mask {
                Rectangle()
                    .overlay {
                        Capsule().frame(width: thumb.width, height: thumb.height)
                            .position(center)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
            }
            .background(.white.opacity(0.1), in: .rect(cornerRadius: Self.height / 2))
            .overlay {
                Capsule()
                    .fill(.white.opacity(isHeld ? 0.36 : 0.24))
                    .frame(width: thumb.width, height: thumb.height)
                    .overlay {
                        names
                            .foregroundStyle(.white)
                            .offset(x: size.width / 2 - center.x, y: size.height / 2 - center.y)
                    }
                    .clipShape(Capsule())
                    .position(center)
            }
            .contentShape(Rectangle())
            .gesture(drag)
            .onChange(of: isDragging) { if !isDragging, held != nil { settle(at: selected) } }
            .task(id: stretch) {
                // The pointer rests: no more changes come.
                guard stretch != 0, (try? await Task.sleep(for: .milliseconds(60))) != nil else { return }
                withAnimation(.spring(duration: 0.3, bounce: 0.4)) { stretch = 0 }
            }
            .background {
                ZStack { ForEach(picker.choices) { Text($0.name).fixedSize() } }
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widestName = $0 }
            }
            .focusable(interactions: .activate)
            .onMoveCommand { direction in
                if direction == (isVertical ? .up : .left) { settle(at: selected - 1) }
                if direction == (isVertical ? .down : .right) { settle(at: selected + 1) }
            }
            .accessibilityRepresentation { picker.menu }
            // The row's label is beside the first choice of a list.
            .alignmentGuide(VerticalAlignment.center) { _ in Self.height / 2 }
            .padding(.vertical, (SidebarLayout.rowHeight - Self.height) / 2)
    }

    private func thumb(isHeld: Bool) -> CGSize {
        let rest = CGSize(width: item.width + (isHeld ? 2 : -4), height: item.height + (isHeld ? 2 : -4))
        return isVertical ? CGSize(width: rest.width * (1 - stretch / 4), height: rest.height * (1 + stretch))
            : CGSize(width: rest.width * (1 + stretch), height: rest.height * (1 - stretch / 2))
    }

    private var names: some View {
        let layout = isVertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            ForEach(picker.choices) { choice in
                Text(choice.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
                    .frame(width: item.width, height: item.height)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    /// The choice changes when the thumb is let go, so that those it passes are not saved.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { value in
                if held == nil {
                    let offset = along(value.startLocation) - center(of: selected)
                    grip = abs(offset) < step / 2 ? offset : 0
                }
                let speed = isVertical ? value.velocity.height : value.velocity.width
                withAnimation(.interactiveSpring(response: held == nil ? 0.3 : 0.14, dampingFraction: 0.75)) {
                    held = limited(along(value.location) - grip)
                    stretch = reducesMotion ? 0 : min(abs(speed) / 4000, 0.22)
                }
            }
            .onEnded { value in settle(at: Int((limited(along(value.location) - grip) / step).rounded(.down))) }
    }

    /// The thumb gives a little at the ends.
    private func limited(_ position: CGFloat) -> CGFloat {
        let inside = min(max(position, center(of: 0)), center(of: picker.choices.count - 1))
        return inside + 8 * tanh((position - inside) / 40)
    }

    private func settle(at index: Int) {
        guard !picker.choices.isEmpty else { return }
        let choice = picker.choices[min(max(index, 0), picker.choices.count - 1)].id
        withAnimation(reducesMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.42, bounce: 0.32)) {
            if choice != picker.selection { picker.selection = choice }
            held = nil
            stretch = 0
        }
    }
}

private struct LocationAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// A folder, or the place to add one.
private struct LocationLabel: View {
    static let height: CGFloat = 28
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 12)).frame(width: 16)
            Text(title).lineLimit(1).truncationMode(.middle)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 11)
        .frame(height: Self.height)
    }

    static func path(_ folder: String) -> String { (folder as NSString).abbreviatingWithTildeInPath }
}

/// The folder for screenshots. Pressed, it grows into the list of folders. A drag goes on in the
/// list, and a click leaves it open.
@available(macOS 26.0, *)
private struct LocationControl: View {
    @ObservedObject var model: SidebarModel
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        let folder = draft.configuration.screenshotsFolder
        LocationLabel(title: LocationLabel.path(folder), symbol: "folder")
            .foregroundStyle(.white)
            .background(.white.opacity(0.1), in: Capsule())
            .contentShape(Capsule())
            .help(folder)
            .anchorPreference(key: LocationAnchor.self, value: .bounds) { $0 }
            .gesture(LocationList.drag(model))
            .accessibilityRepresentation {
                Menu(LocationLabel.path(folder)) {
                    ForEach(draft.snapshot.screenshotsFolders, id: \.self) { folder in
                        Button(LocationLabel.path(folder)) { draft.configuration.screenshotsFolder = folder }
                    }
                    Button("Add Location…") { Task { await draft.chooseScreenshotsFolder() } }
                }
            }
    }
}

/// The folders for screenshots, over the other settings. The list grows out of the control around the
/// current folder, which stays in its place if there is room.
@available(macOS 26.0, *)
private struct LocationList: View {
    private static let inset: CGFloat = 5
    /// Between the folders and the place to add one.
    private static let gap: CGFloat = 9

    @ObservedObject var model: SidebarModel
    @ObservedObject var draft: SettingsDraft
    let size: CGSize
    /// Where the control is.
    let control: CGRect
    @State private var isPresented = false
    @State private var isGrown = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    /// A press or drag in the control or the list.
    static func drag(_ model: SidebarModel) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .settings)
            .onChanged { model.locationDrag = .init(start: $0.startLocation, location: $0.location, isOver: false) }
            .onEnded { model.locationDrag = .init(start: $0.startLocation, location: $0.location, isOver: true) }
    }

    private var folders: [String] {
        let listed = draft.snapshot.screenshotsFolders, current = draft.configuration.screenshotsFolder
        return listed.contains(current) ? listed : listed + [current]
    }

    private var current: Int { folders.firstIndex(of: draft.configuration.screenshotsFolder) ?? 0 }

    private var rowHeight: CGFloat {
        min(32, (size.height - 2 * SidebarLayout.margin - 2 * Self.inset - Self.gap) / CGFloat(folders.count + 1))
    }

    private var frame: CGRect {
        let height = rowHeight * CGFloat(folders.count + 1) + Self.gap + 2 * Self.inset
        let width = min(300, size.width - 2 * SidebarLayout.cardInset)
        let top = control.midY - Self.inset - (CGFloat(current) + 0.5) * rowHeight
        return CGRect(x: max(control.maxX - width, SidebarLayout.cardInset),
                      y: max(min(top, size.height - SidebarLayout.margin - height), SidebarLayout.margin),
                      width: width, height: height)
    }

    /// The row at POINT. The last one adds a folder.
    private func row(at point: CGPoint) -> Int? {
        guard frame.contains(point) else { return nil }
        let y = point.y - frame.minY - Self.inset
        let folder = Int((y / rowHeight).rounded(.down))
        if (0..<folders.count).contains(folder) { return folder }
        return y >= CGFloat(folders.count) * rowHeight + Self.gap ? folders.count : nil
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if isPresented {
                // A click beside the list closes it.
                Color.clear.contentShape(Rectangle())
                list
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .coordinateSpace(.settings)
        .gesture(Self.drag(model))
        .onContinuousHover(coordinateSpace: .settings) { phase in
            if case .active(let point) = phase, model.locationDrag == nil { model.highlightedLocation = row(at: point) }
        }
        .allowsHitTesting(isPresented)
        .onChange(of: model.locationDrag) { _, drag in if let drag { follow(drag) } }
        .onChange(of: model.showsLocations) { _, shows in shows ? open() : close() }
        .onChange(of: model.expanded) { if !model.expanded { model.showsLocations = false } }
    }

    private var list: some View {
        let shape = RoundedRectangle(cornerRadius: isGrown ? 17 : LocationLabel.height / 2)
        let list = frame
        let shown = isGrown ? list : control
        // The current row is on the control until the list grows.
        let content = CGFloat(current) * rowHeight + Self.inset + (rowHeight - control.height) / 2
        return rows
            .frame(width: list.width, height: list.height)
            .offset(x: isGrown ? 0 : -Self.inset, y: isGrown ? 0 : -content)
            .frame(width: shown.width, height: shown.height, alignment: .topLeading)
            .background(Color(white: isGrown ? 0.34 : 0.45))
            .clipShape(shape)
            .shadow(color: .black.opacity(isGrown ? 0.35 : 0), radius: 12, y: 4)
            .offset(x: shown.minX, y: shown.minY)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(folders.enumerated()), id: \.element) { index, folder in
                HStack(spacing: 0) {
                    LocationLabel(title: LocationLabel.path(folder), symbol: "folder")
                    Spacer(minLength: 0)
                    if index == current, isGrown {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).padding(.trailing, 12)
                    }
                }
                .frame(height: rowHeight)
            }
            LocationLabel(title: "Add Location…", symbol: "plus")
                .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
                .padding(.top, Self.gap)
                .overlay(alignment: .top) { Divider().padding(.horizontal, 11).padding(.top, Self.gap / 2) }
        }
        .foregroundStyle(.white)
        .background(alignment: .top) {
            if let row = model.highlightedLocation {
                Capsule()
                    .fill(.white.opacity(0.22))
                    .frame(height: rowHeight - 2)
                    .offset(y: CGFloat(row) * rowHeight + 1 + (row == folders.count ? Self.gap : 0))
                    .animation(.spring(duration: 0.22, bounce: 0.25), value: row)
            }
        }
        .padding(Self.inset)
    }

    private func follow(_ drag: SidebarModel.LocationDrag) {
        let wasOpen = model.showsLocations
        if !wasOpen {
            guard !drag.isOver else { return model.locationDrag = nil }
            model.locationDragOpened = ProcessInfo.processInfo.systemUptime
            model.showsLocations = true
        }
        let row = row(at: drag.location)
        if row != model.highlightedLocation { model.highlightedLocation = row }
        guard drag.isOver else { return }
        model.locationDrag = nil
        let opened = model.locationDragOpened
        model.locationDragOpened = nil
        let moved = hypot(drag.location.x - drag.start.x, drag.location.y - drag.start.y) > 4
        // The click that opened the list leaves it open.
        if let opened, !moved, ProcessInfo.processInfo.systemUptime - opened < 0.4 { return }
        model.showsLocations = false
        guard let row else { return }
        if row < folders.count {
            draft.configuration.screenshotsFolder = folders[row]
        } else {
            Task { await draft.chooseScreenshotsFolder() }
        }
    }

    private func open() {
        isPresented = true
        withAnimation(reducesMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.38, bounce: 0.28)) { isGrown = true }
    }

    private func close() {
        model.highlightedLocation = nil
        withAnimation(reducesMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.1)) {
            isGrown = false
        } completion: {
            if !model.showsLocations { isPresented = false }
        }
    }
}

@available(macOS 26.0, *)
private struct GlassIconStyle: LabelStyle {
    /// Centers a symbol that is heavier on one side.
    var offset = CGSize.zero

    func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .font(.system(size: 15, weight: .semibold))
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
        .buttonStyle(FlatButtonStyle(mouse: mouse, foreground: .red, fill: 0))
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

/// A flat capsule for a button on the sidebar, where glass would be on glass. Its label gives it its size.
private struct FlatButtonStyle: ButtonStyle {
    let mouse: MousePress
    var foreground = Color.white
    /// The light in it.
    var fill = 0.16

    func makeBody(configuration: Configuration) -> some View { Button(style: self, configuration: configuration) }

    private struct Button: View {
        let style: FlatButtonStyle
        let configuration: Configuration
        @State private var press = LiquidPress()
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            LiquidPressReader(mouse: style.mouse, press: $press).makeBody(configuration: configuration)
                .foregroundStyle(isEnabled ? AnyShapeStyle(style.foreground) : AnyShapeStyle(.tertiary))
                .background(.white.opacity(style.fill))
                .modifier(PressLight(press: press, shape: Capsule()))
                .modifier(PressStretch(press: press))
        }
    }
}

/// The light of a press, behind the label.
private struct PressLight<Outline: Shape>: ViewModifier {
    let press: LiquidPress
    let shape: Outline

    func body(content: Content) -> some View {
        content
            .background {
                // Without the speed of the spring, which would make it white when the glass grows.
                Color.white.opacity(press.isPressed ? 0.35 : 0)
                    .animation(.easeOut(duration: press.isPressed ? 0.08 : 0.3), value: press.isPressed)
            }
            .clipShape(shape)
    }
}

private struct PressStretch: ViewModifier {
    let press: LiquidPress

    func body(content: Content) -> some View {
        content
            .visualEffect { [press] effect, geometry in
                effect.scaleEffect(press.scale(geometry.size)).offset(press.offset)
            }
            .animation(press.animation, value: press)
    }
}

/// Clear glass with the light on its edge, the shadow and the press that it has in iOS. It is the only
/// glass: glass cannot show what is under other glass.
@available(macOS 26.0, *)
private struct LiquidGlass<Outline: InsettableShape>: ViewModifier {
    let shape: Outline
    let press: LiquidPress
    /// Whether it is light, for a dark icon.
    let isBright: Bool
    let shadow: CGFloat

    func body(content: Content) -> some View {
        content
            .modifier(PressLight(press: press, shape: shape))
            .glassEffect(.clear, in: shape)
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial).opacity(isBright ? 0 : SidebarLayout.haze)
                    shape.fill(.ultraThinMaterial).opacity(isBright ? SidebarLayout.haze : 0)
                        .environment(\.colorScheme, .light)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .overlay { edge.allowsHitTesting(false).accessibilityHidden(true) }
            .background { dropShadow.allowsHitTesting(false).accessibilityHidden(true) }
            .modifier(PressStretch(press: press))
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
    override func cancelOperation(_ sender: Any?) { model.saveAndClose() }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\u{1b}" { model.saveAndClose() }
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
