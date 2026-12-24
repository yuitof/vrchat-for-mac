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
    /// The title of the field whose list is open.
    @Published var openList: String?
    @Published var highlightedRow: Int?
    @Published var listDrag: ListDrag?
    /// Whether the drag that is under way opened the list.
    var listDragOpened = false

    /// A press or drag in a field or its list.
    struct ListDrag: Equatable {
        var field: String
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
    var settingsHeight: CGFloat { headerHeight + rowsHeight }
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

    func openWebsite() {
        Task { await send(SettingsRequest(action: .openWebsite)) }
    }

    func measured(header: CGFloat? = nil, rows: CGFloat? = nil) {
        // An error or a note makes an open sidebar higher.
        withAnimation(expanded ? .smooth(duration: 0.25) : nil) {
            if let header { headerHeight = header }
            if let rows { rowsHeight = rows }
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
        guard openList == nil else { return openList = nil }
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
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
        // The system's own effect under bars does not blur anything inside clear glass.
        .scrollEdgeEffectHidden(true, for: .all)
        .coordinateSpace(.settings)
        .environment(\.headerHeight, model.headerHeight)
        .mask { fadeUnderBars }
        .overlay(alignment: .top) {
            header.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.measured(header: $0) }
        }
        .font(.system(size: 14))
        .labeledContentStyle(GlassRowStyle())
        .textFieldStyle(.plain)
        .buttonBorderShape(.capsule)
        .environment(\.usesGlassControls, true)
        .environment(\.isOverBright, model.backdrop.isBright)
        .environment(\.countControl) { AnyView(GlassStepper(counter: $0)) }
        .environment(\.choiceControl) { picker in
            picker.symbol == nil ? AnyView(GlassChoices(picker: picker)) : AnyView(ListField(model: model, picker: picker))
        }
        .overlayPreferenceValue(ListFields.self) { fields in
            GeometryReader { geometry in
                ForEach(fields) {
                    FieldList(model: model, picker: $0.picker, size: geometry.size, control: geometry[$0.bounds])
                }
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
        }
    }

    private var header: some View {
        ZStack(alignment: .top) {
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
            HStack(alignment: .top) {
                HeaderTools(model: model, draft: draft)
                Spacer()
                CloseButton(model: model)
            }
        }
        .padding([.top, .horizontal], SidebarLayout.buttonMargin)
        .padding(.bottom, 8)
        .background(ClickShield())
    }
}

private struct HeaderHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// What the header covers of the scrolling settings.
    fileprivate var headerHeight: CGFloat {
        get { self[HeaderHeightKey.self] }
        set { self[HeaderHeightKey.self] = newValue }
    }
}

private struct IsOverBrightKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether the game behind the sidebar is bright.
    fileprivate var isOverBright: Bool {
        get { self[IsOverBrightKey.self] }
        set { self[IsOverBrightKey.self] = newValue }
    }
}

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace {
    fileprivate static var settings: NamedCoordinateSpace { .named("settings") }
}

/// Blurs a row more the further it has scrolled under the header.
private struct BlurUnderBars: ViewModifier {
    @Environment(\.headerHeight) private var headerHeight

    func body(content: Content) -> some View {
        content.visualEffect { [headerHeight] effect, geometry in
            let row = geometry.frame(in: .settings)
            let covered = headerHeight - row.minY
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

/// Choices side by side, as in the tab bar of iOS. A flat piece of glass is on the current one. Held or on
/// its way, it is a lens that is larger than the track and that bends and tints the names under it.
@available(macOS 26.0, *)
private struct GlassChoices: View {
    let picker: ChoicePicker
    /// The center of the thumb while it is held.
    @State private var held: CGFloat?
    /// From the center of the thumb to the pointer.
    @State private var grip: CGFloat = 0
    @State private var stretch: CGFloat = 0
    /// Whether the thumb is glass.
    @State private var isLifted = false
    @State private var widestName: CGFloat = 0
    @GestureState private var isDragging = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private static let maximumWidth: CGFloat = 214
    private var count: CGFloat { CGFloat(max(picker.choices.count, 1)) }
    private var segment: CGFloat { min(max(widestName + 22, 56), Self.maximumWidth / count) }
    private var selected: Int { picker.choices.firstIndex { $0.id == picker.selection } ?? 0 }

    private func center(of index: Int) -> CGFloat { (CGFloat(index) + 0.5) * segment }

    var body: some View {
        GlassTrack(cells: picker.choices.map { .init(name: $0.name) }, segment: segment, isChoice: true,
                   thumb: held ?? center(of: selected), lift: isLifted ? 1 : 0, stretch: stretch)
            .contentShape(Capsule())
            .gesture(drag)
            .onChange(of: isDragging) { if !isDragging, held != nil { choose(selected) } }
            .task(id: stretch) {
                // The pointer rests: no more changes come.
                guard stretch != 0, (try? await Task.sleep(for: .milliseconds(60))) != nil else { return }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.5)) { stretch = 0 }
            }
            .background {
                ZStack { ForEach(picker.choices) { Text($0.name).fixedSize() } }
                    .font(.system(size: 13, weight: .medium))
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widestName = $0 }
            }
            .focusable(interactions: .activate)
            .onMoveCommand { direction in
                if direction == .left { choose(selected - 1) }
                if direction == .right { choose(selected + 1) }
            }
            .accessibilityRepresentation { picker.menu }
    }

    /// The choice changes when the thumb is let go, so that those it passes are not saved.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { value in
                let begins = held == nil
                if begins {
                    let offset = value.startLocation.x - center(of: selected)
                    grip = abs(offset) < segment / 2 ? offset : 0
                    if !reducesMotion { withAnimation(GlassTrack.lift) { isLifted = true } }
                }
                withAnimation(.interactiveSpring(response: begins ? 0.3 : 0.14, dampingFraction: 0.78)) {
                    held = limited(value.location.x - grip)
                    stretch = reducesMotion ? 0 : min(abs(value.velocity.width) / 4500, 0.2)
                }
            }
            .onEnded { value in choose(Int((limited(value.location.x - grip) / segment).rounded(.down))) }
    }

    /// The thumb gives a little at the ends.
    private func limited(_ x: CGFloat) -> CGFloat {
        let inside = min(max(x, center(of: 0)), center(of: picker.choices.count - 1))
        return inside + 8 * tanh((x - inside) / 40)
    }

    private func choose(_ index: Int) {
        guard !picker.choices.isEmpty else { return }
        let index = min(max(index, 0), picker.choices.count - 1), choice = picker.choices[index].id
        withAnimation(reducesMotion ? .easeOut(duration: 0.15) : .spring(response: 0.38, dampingFraction: 0.76)) {
            if choice != picker.selection { picker.selection = choice }
            held = nil
        }
        // It is still glass when it arrives.
        withAnimation(GlassTrack.settle.delay(0.16)) { isLifted = false }
    }
}

/// Less and more. A drop of glass grows under a press, leans to the pointer and goes with it to the other
/// side. A press that lasts repeats, faster and faster.
@available(macOS 26.0, *)
private struct GlassStepper: View {
    let counter: CountStepper
    /// 0 is less, 1 is more.
    @State private var pressed: Int?
    @State private var lens: CGFloat = 0
    @State private var stretch: CGFloat = 0
    /// How far the press pulls the control.
    @State private var pull: CGFloat = 0
    @State private var repeating: Task<Void, Never>?
    @GestureState private var isDragging = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private static let segment: CGFloat = 42

    private func center(of side: Int) -> CGFloat { (CGFloat(side) + 0.5) * Self.segment }

    private func canStep(_ side: Int) -> Bool { counter.range.contains(counter.value + (side == 0 ? -1 : 1)) }

    var body: some View {
        GlassTrack(cells: [.init(symbol: "minus", isAvailable: canStep(0)), .init(symbol: "plus", isAvailable: canStep(1))],
                   segment: Self.segment, isChoice: false, thumb: lens, lift: pressed == nil ? 0 : 1, stretch: stretch)
            .offset(x: pull)
            .contentShape(Capsule())
            .gesture(drag)
            .onChange(of: isDragging) { if !isDragging { release() } }
            .onDisappear { repeating?.cancel() }
            .focusable(interactions: .activate)
            .onMoveCommand { direction in
                if direction == .left || direction == .down { step(0) }
                if direction == .right || direction == .up { step(1) }
            }
            .accessibilityRepresentation { counter.stepper }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { value in
                let area = CGRect(x: 0, y: 0, width: 2 * Self.segment, height: GlassTrack.height)
                guard area.insetBy(dx: -40, dy: -40).contains(value.location) else { return release() }
                let side = value.location.x < Self.segment ? 0 : 1
                let lean = value.location.x - center(of: side)
                if pressed == nil { lens = center(of: side) }
                withAnimation(reducesMotion ? nil : .interactiveSpring(response: 0.26, dampingFraction: 0.7)) {
                    lens = center(of: side) + 6 * tanh(lean / 30)
                    pull = reducesMotion ? 0 : 5 * tanh((value.location.x - Self.segment) / 60)
                }
                guard side != pressed else { return }
                withAnimation(reducesMotion ? nil : GlassTrack.lift) { pressed = side }
                hold(side)
            }
            .onEnded { _ in release() }
    }

    private func hold(_ side: Int) {
        repeating?.cancel()
        guard step(side) else { return }
        repeating = Task {
            var pause = 0.4
            while (try? await Task.sleep(for: .seconds(pause))) != nil, step(side) { pause = max(min(pause, 0.16) * 0.88, 0.045) }
        }
    }

    private func release() {
        repeating?.cancel()
        repeating = nil
        guard pressed != nil else { return }
        withAnimation(reducesMotion ? nil : GlassTrack.settle) { pull = 0 }
        // A quick click shows the drop too.
        withAnimation(reducesMotion ? nil : GlassTrack.settle.delay(0.1)) { pressed = nil }
    }

    /// False at the end of the range, where the control gives a little instead.
    @discardableResult private func step(_ side: Int) -> Bool {
        let steps = canStep(side)
        if steps { counter.value += side == 0 ? -1 : 1 }
        NSHapticFeedbackManager.defaultPerformer.perform(steps ? .levelChange : .generic, performanceTime: .now)
        guard !reducesMotion else { return steps }
        withAnimation(.easeOut(duration: 0.06)) {
            if steps { stretch = 0.12 } else { pull = side == 0 ? -9 : 9 }
        } completion: {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.42)) {
                stretch = 0
                if !steps { pull = 0 }
            }
        }
        return steps
    }
}

/// A track with names or symbols and a piece of glass over it, at one moment.
@available(macOS 26.0, *)
private struct GlassTrack: View, Animatable {
    struct Cell {
        var name: String?
        var symbol: String?
        var isAvailable = true
    }

    static let height: CGFloat = 28
    /// The glass comes quickly and leaves slowly.
    static let lift = Animation.spring(response: 0.27, dampingFraction: 0.625)
    static let settle = Animation.spring(response: 0.5, dampingFraction: 0.7)

    let cells: [Cell]
    let segment: CGFloat
    /// The glass stays on a choice. Otherwise it is a drop that comes and goes.
    let isChoice: Bool
    /// The center of the glass.
    var thumb: CGFloat
    /// 1 is a lens. At 0 a choice has flat glass, and a drop is gone.
    var lift: CGFloat
    var stretch: CGFloat

    /// Nil in a build without Metal's compiler: the lens then bends nothing.
    private static let lens = Bundle.main.url(forResource: "GlassLens", withExtension: "metallib")
        .map { ShaderFunction(library: ShaderLibrary(url: $0), name: "glass_lens") }
    /// Around the track, for the lens.
    private static let room: CGFloat = 16
    @Environment(\.isOverBright) private var isOverBright
    private var tint: Color { isOverBright ? Color(red: 0, green: 0.3, blue: 0.8) : Color(red: 0.36, green: 0.79, blue: 1) }

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(thumb, AnimatablePair(lift, stretch)) }
        set { (thumb, lift, stretch) = (newValue.first, newValue.second.first, newValue.second.second) }
    }

    /// 2 points inside the track at rest, and 4 beyond it when lifted.
    private var size: CGSize {
        let rest = CGSize(width: segment - 4, height: Self.height - 4)
        let lens = isChoice ? CGSize(width: rest.width + 20 * lift, height: rest.height + 12 * lift)
            : CGSize(width: (segment + 6) * max(lift, 0), height: (Self.height + 8) * max(lift, 0))
        return CGSize(width: lens.width * (1 + stretch), height: lens.height * (1 - stretch * 0.55))
    }

    /// How much of a lens the glass is.
    private var strength: CGFloat { min(max(isChoice ? lift : lift * 4, 0), 1) }

    var body: some View {
        ZStack {
            Capsule().fill(.white.opacity(0.13))
            if !isChoice {
                Rectangle().fill(.white.opacity(0.2 * (1 - strength))).frame(width: 1, height: 16)
            }
            row.foregroundStyle(.white).mask {
                Rectangle().overlay { if isChoice { glass.blendMode(.destinationOut) } }.compositingGroup()
            }
            if isChoice {
                row.foregroundStyle(Color.white.mix(with: tint, by: strength)).mask { glass }
                glass.hidden().overlay {
                    GlassEdge(shape: Capsule()).opacity(0.8 * (1 - strength)).frame(width: size.width, height: size.height)
                        .position(x: thumb, y: Self.height / 2)
                }
            }
        }
        .frame(width: segment * CGFloat(cells.count), height: Self.height)
        .padding(Self.room)
        .modifier(Refraction(function: Self.lens, center: center, size: size, strength: strength))
        .background {
            GlassShadow(shape: Capsule(), radius: 6, opacity: 0.4 * strength)
                .frame(width: size.width, height: size.height)
                .position(center)
        }
        .padding(-Self.room)
    }

    /// In the padded track.
    private var center: CGPoint { CGPoint(x: thumb + Self.room, y: Self.height / 2 + Self.room) }

    private var glass: some View {
        Capsule().frame(width: size.width, height: size.height).position(x: thumb, y: Self.height / 2)
    }

    private var row: some View {
        HStack(spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                Group {
                    if let name = cell.name { Text(name).lineLimit(1) }
                    if let symbol = cell.symbol { Image(systemName: symbol).fontWeight(.semibold) }
                }
                .opacity(cell.isAvailable ? 1 : 0.3)
                .frame(width: segment, height: Self.height)
            }
        }
        .font(.system(size: 13, weight: .medium))
    }

    private struct Refraction: ViewModifier {
        let function: ShaderFunction?
        let center: CGPoint
        let size: CGSize
        let strength: CGFloat

        func body(content: Content) -> some View {
            if let function {
                content.layerEffect(Shader(function: function, arguments: [
                    .float2(center), .float2(size.width / 2, size.height / 2), .float(strength),
                ]), maxSampleOffset: CGSize(width: 24, height: 24), isEnabled: strength > 0)
            } else {
                content.overlay {
                    GlassEdge(shape: Capsule())
                        .background(Capsule().fill(.white.opacity(0.08)))
                        .opacity(strength)
                        .frame(width: size.width, height: size.height)
                        .position(center)
                }
            }
        }
    }
}

/// The fields that open a list, and where they are.
private struct ListFields: PreferenceKey {
    struct Field: Identifiable {
        let picker: ChoicePicker
        let bounds: Anchor<CGRect>
        var id: String { picker.title }
    }

    static let defaultValue: [Field] = []
    static func reduce(value: inout [Field], nextValue: () -> [Field]) { value += nextValue() }
}

/// A choice, or the place to add one.
private struct ListLabel: View {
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
}

/// The current choice. Pressed, it grows into the list of choices. A drag goes on in the list, and a
/// click leaves it open.
@available(macOS 26.0, *)
private struct ListField: View {
    let model: SidebarModel
    let picker: ChoicePicker

    var body: some View {
        let current = picker.choices.first { $0.id == picker.selection }
        ListLabel(title: current?.name ?? picker.selection, symbol: picker.symbol ?? "")
            .foregroundStyle(.white)
            .background(.white.opacity(0.1), in: Capsule())
            .contentShape(Capsule())
            .help(picker.selection)
            .anchorPreference(key: ListFields.self, value: .bounds) { [.init(picker: picker, bounds: $0)] }
            .gesture(FieldList.drag(model, field: picker.title))
            .accessibilityRepresentation {
                Menu(current?.name ?? picker.selection) {
                    ForEach(picker.choices) { choice in Button(choice.name) { picker.selection = choice.id } }
                    if let add = picker.add { Button(add.name, action: add.perform) }
                }
            }
    }
}

/// The choices of a field, over the other settings. The list grows out of the field around the current
/// choice, which stays in its place if there is room.
@available(macOS 26.0, *)
private struct FieldList: View {
    private static let inset: CGFloat = 5
    /// Between the choices and the place to add one.
    private static let gap: CGFloat = 9

    @ObservedObject var model: SidebarModel
    let picker: ChoicePicker
    let size: CGSize
    /// Where the field is.
    let control: CGRect
    @State private var isPresented = false
    @State private var isGrown = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    static func drag(_ model: SidebarModel, field: String) -> some Gesture {
        func follow(_ value: DragGesture.Value, isOver: Bool) {
            model.listDrag = .init(field: field, start: value.startLocation, location: value.location, isOver: isOver)
        }
        return DragGesture(minimumDistance: 0, coordinateSpace: .settings)
            .onChanged { follow($0, isOver: false) }
            .onEnded { follow($0, isOver: true) }
    }

    private var isOpen: Bool { model.openList == picker.title }
    private var count: Int { picker.choices.count }
    private var current: Int { picker.choices.firstIndex { $0.id == picker.selection } ?? 0 }
    private var rowCount: CGFloat { CGFloat(count + (picker.add == nil ? 0 : 1)) }
    private var gap: CGFloat { picker.add == nil ? 0 : Self.gap }

    private var rowHeight: CGFloat {
        min(32, (size.height - 2 * SidebarLayout.margin - 2 * Self.inset - gap) / rowCount)
    }

    private var frame: CGRect {
        let height = rowHeight * rowCount + gap + 2 * Self.inset
        // As wide as the field, but with room for the place to add a choice.
        let width = min(max(control.width, 134), size.width - 2 * SidebarLayout.cardInset)
        let top = control.midY - Self.inset - (CGFloat(current) + 0.5) * rowHeight
        return CGRect(x: max(control.maxX - width, SidebarLayout.cardInset),
                      y: max(min(top, size.height - SidebarLayout.margin - height), SidebarLayout.margin),
                      width: width, height: height)
    }

    /// The row at POINT. The one after the choices adds a choice.
    private func row(at point: CGPoint) -> Int? {
        guard frame.contains(point) else { return nil }
        let y = point.y - frame.minY - Self.inset
        let choice = Int((y / rowHeight).rounded(.down))
        if (0..<count).contains(choice) { return choice }
        return picker.add != nil && y >= CGFloat(count) * rowHeight + gap ? count : nil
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
        .gesture(Self.drag(model, field: picker.title))
        .onContinuousHover(coordinateSpace: .settings) { phase in
            if case .active(let point) = phase, isOpen, model.listDrag == nil { model.highlightedRow = row(at: point) }
        }
        .allowsHitTesting(isPresented)
        .onChange(of: model.listDrag) { _, drag in if let drag, drag.field == picker.title { follow(drag) } }
        .onChange(of: isOpen) { _, isOpen in isOpen ? open() : close() }
        .onChange(of: model.expanded) { if !model.expanded { model.openList = nil } }
    }

    private var list: some View {
        let shape = RoundedRectangle(cornerRadius: isGrown ? 17 : ListLabel.height / 2)
        let list = frame
        let shown = isGrown ? list : control
        // The current row is on the control until the list grows.
        let content = CGFloat(current) * rowHeight + Self.inset + (rowHeight - control.height) / 2
        return rows
            .frame(width: list.width, height: list.height)
            .offset(x: isGrown ? 0 : -Self.inset, y: isGrown ? 0 : -content)
            .frame(width: shown.width, height: shown.height, alignment: .topLeading)
            .clipShape(shape)
            .modifier(PanelGlass(shape: shape, shadow: 14, shadowOpacity: isGrown ? 0.45 : 0))
            .offset(x: shown.minX, y: shown.minY)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(picker.choices.enumerated()), id: \.element.id) { index, choice in
                // The text stays where it is in the field.
                ListLabel(title: choice.name,
                          symbol: index == current && isGrown ? "checkmark" : picker.symbol ?? "")
                    .contentTransition(.symbolEffect(.replace))
                    .padding(.horizontal, -Self.inset)
                    .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
            }
            if let add = picker.add {
                ListLabel(title: add.name, symbol: "plus")
                    .padding(.horizontal, -Self.inset)
                    .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
                    .padding(.top, gap)
                    .overlay(alignment: .top) { Divider().padding(.horizontal, 11).padding(.top, gap / 2) }
            }
        }
        .foregroundStyle(.white)
        .background(alignment: .top) {
            if isOpen, let row = model.highlightedRow {
                Capsule()
                    .fill(.white.opacity(0.22))
                    .frame(height: rowHeight - 2)
                    .offset(y: CGFloat(row) * rowHeight + 1 + (row == count ? gap : 0))
                    .animation(.spring(duration: 0.22, bounce: 0.25), value: row)
            }
        }
        .padding(Self.inset)
    }

    private func follow(_ drag: SidebarModel.ListDrag) {
        if !isOpen {
            guard !drag.isOver else { return model.listDrag = nil }
            model.listDragOpened = true
            model.openList = picker.title
        }
        // The list can open with another choice under the pointer.
        let moved = !model.listDragOpened
            || hypot(drag.location.x - drag.start.x, drag.location.y - drag.start.y) > 4
        let row = moved ? row(at: drag.location) : nil
        if row != model.highlightedRow { model.highlightedRow = row }
        guard drag.isOver else { return }
        model.listDrag = nil
        model.listDragOpened = false
        // The click that opened the list leaves it open.
        guard moved else { return }
        model.openList = nil
        guard let row else { return }
        if row < count {
            picker.selection = picker.choices[row].id
        } else {
            picker.add?.perform()
        }
    }

    private func open() {
        isPresented = true
        withAnimation(reducesMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.38, bounce: 0.28)) { isGrown = true }
    }

    private func close() {
        model.highlightedRow = nil
        withAnimation(reducesMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.1)) {
            isGrown = false
        } completion: {
            if !isOpen { isPresented = false }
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

/// Reset and the website, joined in one piece of glass.
@available(macOS 26.0, *)
private struct HeaderTools: View {
    @ObservedObject var model: SidebarModel
    @ObservedObject var draft: SettingsDraft
    @State private var press = LiquidPress()
    @State private var resets = 0

    var body: some View {
        HStack(spacing: 0) {
            Button("Reset", systemImage: "arrow.counterclockwise") {
                resets += 1
                draft.restoreDefaults()
            }
            // The arrow turns once, because the changes can be out of sight.
            .symbolEffect(.rotate.counterClockwise, options: .speed(2.5), value: resets)
            .foregroundStyle(model.backdrop.label.opacity(draft.showsDefaults ? 0.35 : 1))
            .disabled(draft.showsDefaults)
            .help("Reset to this Mac’s recommended settings. The disk keeps its capacity.")
            Button("Website", systemImage: "info", action: model.openWebsite)
                .foregroundStyle(model.backdrop.label)
                .help("Open the website of VRChat for Mac")
        }
        .labelStyle(GlassIconStyle())
        .buttonStyle(LiquidPressReader(mouse: model.mouse, press: $press))
        .modifier(ButtonGlass(press: press, isBright: model.backdrop.isBright))
    }
}

/// The sidebar's Close button, in the place of the button that opened it.
@available(macOS 26.0, *)
private struct CloseButton: View {
    @ObservedObject var model: SidebarModel
    @State private var press = LiquidPress()

    var body: some View {
        // The shortcut works when no view has the keyboard, as after its text field went away.
        Button("Close", systemImage: "xmark", action: model.saveAndClose)
            .foregroundStyle(model.backdrop.label)
            .labelStyle(GlassIconStyle())
            .buttonStyle(LiquidPressReader(mouse: model.mouse, press: $press))
            .modifier(ButtonGlass(press: press, isBright: model.backdrop.isBright))
            .keyboardShortcut(.cancelAction)
            .help("Close")
    }
}

/// The glass of what is on the sidebar. The system's glass would be almost black here, because it cannot
/// show the glass under it.
private struct PanelGlass<Outline: InsettableShape>: ViewModifier {
    let shape: Outline
    var isBright = false
    let shadow: CGFloat
    var shadowOpacity: CGFloat = 0.35

    func body(content: Content) -> some View {
        content
            .background { shape.fill(.ultraThinMaterial).environment(\.colorScheme, isBright ? .light : .dark) }
            .background { shape.fill(.white.opacity(0.1)) }
            .overlay { GlassEdge(shape: shape) }
            .background { GlassShadow(shape: shape, radius: shadow, opacity: shadowOpacity) }
    }
}

/// A round button on the sidebar, or two that are joined.
private struct ButtonGlass: ViewModifier {
    let press: LiquidPress
    let isBright: Bool

    func body(content: Content) -> some View {
        content
            .modifier(PressLight(press: press, shape: Capsule()))
            .modifier(PanelGlass(shape: Capsule(), isBright: isBright, shadow: 6))
            .modifier(PressStretch(press: press))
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
            .overlay { GlassEdge(shape: shape) }
            .background { GlassShadow(shape: shape, radius: shadow, opacity: 0.45) }
            .modifier(PressStretch(press: press))
    }
}

/// A glint at the top left, which the glass also bends to the opposite corner.
private struct GlassEdge<Outline: InsettableShape>: View {
    let shape: Outline

    var body: some View {
        let light = LinearGradient(stops: [.init(color: .white.opacity(0.7), location: 0),
                                           .init(color: .white.opacity(0.12), location: 0.3),
                                           .init(color: .white.opacity(0.08), location: 0.7),
                                           .init(color: .white.opacity(0.5), location: 1)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
        shape.strokeBorder(light, lineWidth: 1).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Only around the glass, which would otherwise show it through.
private struct GlassShadow<Outline: Shape>: View {
    let shape: Outline
    let radius: CGFloat
    let opacity: CGFloat

    var body: some View {
        ZStack {
            shape.fill(.black.opacity(opacity)).blur(radius: radius).offset(y: radius / 3)
            shape.fill(.black).blendMode(.destinationOut)
        }
        .compositingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
