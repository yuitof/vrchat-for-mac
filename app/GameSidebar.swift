// SPDX-License-Identifier: MIT
//
// Settings as a Liquid Glass sidebar over the right side of the game window (ADR-0048). One piece
// of glass is the button in the window's corner and grows into the sidebar.
// scripts/build-app.sh builds this with SettingsForm.swift into libvfm_sidebar.dylib. A build with an
// SDK older than macOS 26 has no sidebar, and the game keeps the Settings window.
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
        model.takesKeyboard = { [weak self] in
            guard let self, isOpen else { return }
            overlay.window?.makeFirstResponder(overlay)
        }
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
            // As the camera under the display of iPhone Duo: a solid drop grows from a point, and its icon
            // comes last. It goes the other way, slower and without a ripple.
            model.buttonComes = newValue
            withAnimation(animation(newValue ? .timingCurve(0.33, 1, 0.68, 1, duration: 0.3)
                                             : .timingCurve(0.33, 1, 0.68, 1, duration: 0.4).delay(0.08))) {
                model.showsButton = newValue
            } completion: { [self] in hideUnusedOverlay() }
            if newValue, !isOpen, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { startRipple() }
        }
    }

    private func startRipple() {
        guard RippleView.function != nil else { return }
        let ripple = Ripple()
        model.ripple = ripple
        DispatchQueue.main.asyncAfter(deadline: .now() + Ripple.delay + Ripple.duration + 0.05) { [model] in
            if model.ripple === ripple { model.ripple = nil }
        }
    }

    var rippleFrame: NSRect {
        guard model.ripple != nil else { return .zero }
        let button = SidebarLayout.buttonFrame(in: overlay.bounds)
        let place = button.insetBy(dx: -Ripple.reach * button.width / 2, dy: -Ripple.reach * button.width / 2)
        return overlay.convert(place.intersection(overlay.bounds), to: nil)
    }

    func updateRipple(with image: CGImage, frame: NSRect) {
        var place = overlay.convert(frame, from: nil)
        if !overlay.isFlipped { place.origin.y = overlay.bounds.height - place.maxY }
        model.ripple?.picture = Ripple.Picture(image: image, frame: place)
    }

    var buttonFrame: NSRect {
        model.showsButton && !isOpen ? overlay.convert(SidebarLayout.buttonFrame(in: overlay.bounds), to: nil) : .zero
    }

    var backdropFrame: NSRect {
        overlay.convert(isOpen ? SidebarLayout.frame(in: overlay.bounds, settingsHeight: model.settingsHeight)
                            : SidebarLayout.buttonFrame(in: overlay.bounds), to: nil)
    }

    func updateBackdrop(withRed red: CGFloat, green: CGFloat, blue: CGFloat) {
        if isOpen { return model.tone.follow(red: red, green: green, blue: blue) }
        let new = Backdrop(red: red, green: green, blue: blue, after: model.backdrop)
        guard new.differs(from: model.backdrop) else { return }
        withAnimation(.easeInOut(duration: 0.35)) { model.backdrop = new }
    }

    private func show() {
        model.load()
        model.tone.start(with: model.backdrop)
        model.presentsSettings = true
        overlay.isHidden = false
        // Lay the settings out in the button's glass first, so that they grow with it.
        overlay.layoutSubtreeIfNeeded()
        overlay.window?.makeFirstResponder(overlay)
        DispatchQueue.main.async { [self] in
            guard isOpen else { return }
            model.buttonComes = false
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
            model.draft?.newDisk = nil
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

/// The color that the open sidebar takes from the game behind it. It stays between a darkest and a
/// lightest one, so that white text is readable on it and never has to turn black.
@MainActor
private final class PanelTone: ObservableObject {
    /// How much of it is on the glass, which by itself is from 44 to 113 of 255 over black and white.
    static let share = 0.35
    /// Together with the glass, from 36 to 122.
    private static let darkest = 21.0 / 255, lightest = 140.0 / 255

    /// The game's average color, which follows it slowly.
    @Published private var game = SIMD3<Double>(repeating: 0.3)

    var color: Color {
        let tone = SIMD3<Double>(repeating: Self.darkest) + game * (Self.lightest - Self.darkest)
        return Color(.sRGB, red: tone.x, green: tone.y, blue: tone.z)
    }

    private static func color(_ value: SIMD3<Double>) -> Color {
        let value = value.clamped(lowerBound: SIMD3(repeating: 0), upperBound: SIMD3(repeating: 1))
        return Color(.sRGB, red: value.x, green: value.y, blue: value.z)
    }

    private func vivid(_ factor: Double) -> SIMD3<Double> {
        let gray = SIMD3<Double>(repeating: luminance)
        return gray + (game - gray) * factor
    }

    private var lighter: SIMD3<Double> { vivid(2) * 0.34 + 0.18 }

    /// Of a list on the sidebar: one step lighter, with more of the game's color.
    var raised: Color { Self.color(lighter) }

    /// 0 up to a medium game, 1 over a bright one.
    private var glare: Double { min(max((luminance - 0.3) / 0.4, 0), 1) }

    /// Of a round button: over a bright game as light as a list would be with the light of a press.
    var button: Color { Self.color(lighter + (1 - lighter) * 0.44 * glare) }

    var icon: Color { Self.color(game * 0.14 + 0.86) }

    /// Behind the icon, which stays white on that light glass.
    var iconShadow: Color { .black.opacity(0.45 * glare) }

    /// How strong the light under the pointer is. A white icon needs it weaker on lighter glass.
    var light: CGFloat { 1 - 0.6 * luminance }

    /// In steps, because the text is laid out again when it changes.
    var brightness: Double { (luminance * 8).rounded() / 8 }

    var luminance: Double { 0.2126 * game.x + 0.7152 * game.y + 0.0722 * game.z }

    func start(with backdrop: Backdrop) {
        game = SIMD3(backdrop.red, backdrop.green, backdrop.blue)
    }

    func follow(red: Double, green: Double, blue: Double) {
        let step = (SIMD3(red, green, blue) - game) * 0.5
        guard max(abs(step.x), abs(step.y), abs(step.z)) > 0.01 else { return }
        withAnimation(.easeInOut(duration: 0.5)) {
            game += step
        }
    }
}

/// The tone on the sidebar's glass. The button has only the glass.
private struct ToneFill: View {
    @ObservedObject var tone: PanelTone
    let isOn: Bool

    var body: some View {
        tone.color.opacity(isOn ? PanelTone.share : 0).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// White text, of which the dim one is less dim on light glass.
private struct ToneText: ViewModifier {
    @ObservedObject var tone: PanelTone

    func body(content: Content) -> some View {
        let bright = tone.brightness
        content
            .foregroundStyle(.white.opacity(0.9 + 0.1 * bright), .white.opacity(0.58 + 0.24 * bright),
                             .white.opacity(0.3 + 0.15 * bright))
            .environment(\.dimChoice, 0.5 + 0.2 * bright)
    }
}

private struct DimChoiceKey: EnvironmentKey {
    static let defaultValue = 0.5
}

private extension EnvironmentValues {
    /// The opacity of the choices beside the current one.
    var dimChoice: Double {
        get { self[DimChoiceKey.self] }
        set { self[DimChoiceKey.self] = newValue }
    }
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
    /// Also while it shrinks into its field.
    @Published var presentedList: String?
    @Published var highlightedRow: Int?
    /// The pointer is on that row's Delete button.
    @Published var highlightsRemoval = false
    @Published var listDrag: ListDrag?
    /// Whether the drag that is under way opened the list.
    var listDragOpened = false

    /// A press or drag in a field or its list.
    struct ListDrag: Equatable {
        var field: String
        /// It began in the field, not in the open list.
        var opens: Bool
        var start: CGPoint
        var location: CGPoint
        var isOver: Bool
    }

    @Published var showsButton = true
    /// The button grows from a point, not from the sidebar.
    var buttonComes = false
    @Published var ripple: Ripple?
    @Published var backdrop = Backdrop()
    let tone = PanelTone()
    /// What is in the capacity's text field while it is open.
    @Published var typedCapacity: String? {
        didSet {
            if typedCapacity == nil, oldValue != nil { takesKeyboard() }
        }
    }
    @Published var presentsSettings = false
    /// What the settings need at the sidebar's width, without scrolling.
    @Published private(set) var headerHeight: CGFloat = 66
    @Published private(set) var rowsHeight: CGFloat = 160
    var settingsHeight: CGFloat { headerHeight + rowsHeight }
    let mouse = MousePress()
    var open: () -> Void = {}
    var close: () -> Void = {}
    /// Returns the keyboard from a text field to the sidebar, which closes with the Escape key.
    var takesKeyboard: () -> Void = {}
    private let socketPath: String
    private let activateLauncher: () -> Void
    private var saving: Task<Bool, Never>?
    private var nextSave: Task<Void, Never>?

    init(socketPath: String, activateLauncher: @escaping () -> Void) {
        self.socketPath = socketPath
        self.activateLauncher = activateLauncher
    }

    @discardableResult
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

    func apply(_ configuration: VMConfiguration, cameraQuality: String, audio: AudioSettings) async -> String? {
        guard let reply = await send(SettingsRequest(action: .apply, configuration: configuration,
                                                     cameraQuality: cameraQuality, audio: audio)) else {
            return Self.unavailable
        }
        return reply.error
    }

    func chooseScreenshotsFolder(from current: String) async -> String? {
        // The sandbox keeps this process out of the user's folders, so the launcher shows the panel.
        activateLauncher()
        return await send(SettingsRequest(action: .chooseScreenshotsFolder))?.screenshotsFolder
    }

    func addGuestDisk(_ disk: NewGuestDisk) async -> String? {
        guard let reply = await send(SettingsRequest(action: .addGuestDisk, newDisk: disk)) else { return Self.unavailable }
        return reply.error
    }

    func cancelGuestDisk() async { await send(SettingsRequest(action: .cancelGuestDisk)) }

    func chooseComingDisk(_ isChosen: Bool) async {
        await send(SettingsRequest(action: .chooseComingDisk, isChosen: isChosen))
    }

    func showGuestDiskLog() async {
        activateLauncher()
        await send(SettingsRequest(action: .showGuestDiskLog))
    }

    func deleteGuestDisk(_ name: String) async -> String? {
        // A change that is not saved yet, such as the choice of another disk, comes first.
        await save(withCapacity: false)
        activateLauncher()
        guard let reply = await send(SettingsRequest(action: .deleteGuestDisk, disk: name)) else { return Self.unavailable }
        return reply.error
    }

    /// The launcher only answers, so the panel asks while a disk is being added.
    func followDiskAddition() async {
        while draft?.snapshot.diskAddition?.isRunning == true {
            guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            await send(SettingsRequest(action: .load))
        }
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

    /// When a typed capacity was corrected. The click that took the keyboard from it may be on Close.
    private var correctedTyping: ContinuousClock.Instant?

    /// Closes the text field with the typed capacity. Returns whether that was possible.
    @discardableResult
    func finishTyping() -> Bool {
        guard let typedCapacity, let draft else { return true }
        self.typedCapacity = nil
        guard let value = Int(typedCapacity) else { return true }
        draft.shownCapacityText = String(value)
        guard chooseCapacity() else {
            correctedTyping = .now
            return false
        }
        return true
    }

    /// Saves the capacity, or the closest one that is possible. A new disk's is only shown until the disk
    /// is created. Returns whether it was possible.
    @discardableResult
    func chooseCapacity() -> Bool {
        let corrected = withAnimation(GlassTrack.settle) { draft?.correctCapacity() ?? false }
        if draft?.newDisk == nil { Task { await save(withCapacity: true) } }
        return !corrected
    }

    /// Leaves what is open in the sidebar, or the sidebar.
    func escape() {
        guard openList == nil, let draft, draft.newDisk != nil else { return saveAndClose() }
        withAnimation(.smooth(duration: 0.25)) { draft.newDisk = nil }
    }

    /// Closing saves. It stays open when that changes a typed capacity, to say why.
    func saveAndClose() {
        guard openList == nil else { return openList = nil }
        finishTyping()
        if let corrected = correctedTyping, corrected.duration(to: .now) < .milliseconds(500) { return }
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
                .background {
                    if let ripple = model.ripple {
                        let button = SidebarLayout.buttonFrame(in: CGRect(origin: .zero, size: geometry.size))
                        RippleView(ripple: ripple, center: CGPoint(x: button.midX, y: geometry.size.height - button.midY),
                                   radius: button.width / 2)
                            .id(ObjectIdentifier(ripple))
                    }
                }
        }
        .ignoresSafeArea()
        // The text is light in light mode too, so the glass is dark.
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
                    .modifier(ToneText(tone: model.tone))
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
                .modifier(PointerLight(shape: Circle(), isShade: model.backdrop.isBright))
                .help("Settings (⌘,)")
                .blur(radius: expanded ? 8 : 0)
                .animation(expanded ? .easeOut(duration: 0.08)
                                    : !isShown ? .easeIn(duration: 0.1)
                                    : .easeOut(duration: 0.12).delay(model.buttonComes ? 0.24 : 0.16)) {
                    $0.opacity(expanded || !isShown ? 0 : 1)
                }
                .offset(x: expanded ? -shift : 0, y: expanded ? shift : 0)
                .allowsHitTesting(!expanded)
                .accessibilityHidden(expanded)
        }
        .frame(width: expanded ? size.width : button, height: expanded ? size.height : button,
               alignment: .topTrailing)
        .frame(width: expanded ? size.width : drop, height: expanded ? size.height : drop)
        .background { ToneFill(tone: model.tone, isOn: expanded) }
        .modifier(LiquidGlass(radius: expanded ? SidebarLayout.cornerRadius : drop / 2,
                              press: expanded ? LiquidPress() : press,
                              isBright: model.backdrop.isBright && !expanded))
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

/// The wave that the button sends through the game when it appears.
private final class Ripple: ObservableObject {
    static let delay = 0.1
    static let duration = 0.42
    /// How far it goes from the button, in the button's radius.
    static let reach: CGFloat = 4.5

    /// The game around the button, from the top left of the sidebar's view.
    struct Picture {
        let image: CGImage
        let frame: CGRect
    }

    @Published var picture: Picture?
}

@available(macOS 26.0, *)
private struct RippleView: View {
    /// Nil in a build without Metal's compiler: there is then no ripple.
    static let function = Bundle.main.url(forResource: "GlassLens", withExtension: "metallib")
        .map { ShaderFunction(library: ShaderLibrary(url: $0), name: "glass_ripple") }

    @ObservedObject var ripple: Ripple
    let center: CGPoint
    let radius: CGFloat
    @State private var progress = 0.0

    var body: some View {
        Wave(picture: ripple.picture, center: center, radius: radius, progress: progress)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                withAnimation(.linear(duration: Ripple.duration).delay(Ripple.delay)) { progress = 1 }
            }
    }

    /// It is there before the first picture, so that the picture joins a wave under way.
    private struct Wave: View, Animatable {
        let picture: Ripple.Picture?
        let center: CGPoint
        let radius: CGFloat
        var progress: Double

        var animatableData: Double {
            get { progress }
            set { progress = newValue }
        }

        var body: some View {
            ZStack(alignment: .topLeading) {
                Color.clear
                if let picture, let function = RippleView.function, progress > 0, progress < 1 {
                    let frame = picture.frame
                    Image(decorative: picture.image, scale: 1)
                        .resizable()
                        .frame(width: frame.width, height: frame.height)
                        .layerEffect(Shader(function: function, arguments: [
                            .float2(frame.size), .float2(center.x - frame.minX, center.y - frame.minY),
                            .float(radius), .float(progress),
                        ]), maxSampleOffset: CGSize(width: radius, height: radius))
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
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
                GlassCard(title: "Guest disk", appliesNextLaunch: draft.guestDiskChangePending) {
                    GuestDiskRows(draft: draft)
                }
                GlassCard(title: "Virtual machine", appliesNextLaunch: draft.virtualMachineChangesPending) {
                    VirtualMachineRows(draft: draft)
                }
                GlassCard(title: "Screenshots", appliesNextLaunch: draft.screenshotChangesPending) {
                    ScreenshotRows(draft: draft)
                }
                GlassCard(title: "Sound") { SoundRows(draft: draft) }
                GlassCard(title: "Microphone") { MicrophoneRows(draft: draft) }
                GlassCard(title: "Webcam") { WebcamRows(draft: draft) }
            }
            .buttonStyle(RowButtonStyle(mouse: model.mouse))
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
        .buttonBorderShape(.capsule)
        .environment(\.usesGlassControls, true)
        .environment(\.capacityControl) { draft in
            AnyView(CapacityRow(model: model, draft: draft))
        }
        .environment(\.memoryControl) { AnyView(MemoryRow(draft: $0)) }
        .environment(\.levelControl) { AnyView(LevelRow(level: $0)) }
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
        .onChange(of: draft.newDisk == nil) { _, isNil in if isNil { model.takesKeyboard() } }
        .onChange(of: draft.configuration) { model.saveSoon() }
        .onChange(of: draft.cameraQuality) { model.saveSoon() }
        .onChange(of: draft.audio) { model.saveSoon() }
        .task(id: draft.snapshot.diskAddition?.isRunning) { await model.followDiskAddition() }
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
                HeaderTools(model: model, draft: draft, tone: model.tone)
                Spacer()
                CloseButton(model: model, draft: draft, tone: model.tone)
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
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    // Beside the title, so that it moves nothing.
                    if appliesNextLaunch {
                        Text("Applies next launch").font(.system(size: 11)).transition(.blurReplace)
                    }
                }
                .foregroundStyle(.secondary)
                .animation(.smooth(duration: 0.25), value: appliesNextLaunch)
                .padding(.horizontal, SidebarLayout.rowInset)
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
                        if row.id != rows.last?.id { Separator().padding(.horizontal, SidebarLayout.rowInset) }
                    }
                }
            }
            .background(.white.opacity(0.1), in: .rect(cornerRadius: SidebarLayout.cardCornerRadius))
        }
    }
}

private struct Separator: View {
    var body: some View { Rectangle().fill(.white.opacity(0.12)).frame(height: 1).accessibilityHidden(true) }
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

/// Choices side by side. The others are dim. A press lifts a lens from the current one, which is larger than
/// the track and bends and tints the names under it, and which is gone when it has arrived.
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
    /// The glass comes from the current choice. Otherwise it is a drop that grows under the press.
    let isChoice: Bool
    /// The center of the glass.
    var thumb: CGFloat
    /// 1 is a lens, 0 is no glass.
    var lift: CGFloat
    var stretch: CGFloat

    @Environment(\.dimChoice) private var dimChoice

    /// Around the track, for the lens.
    private static let room: CGFloat = 16
    /// The accent color in System Settings.
    static let tint = Color(nsColor: .controlAccentColor)

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(thumb, AnimatablePair(lift, stretch)) }
        set { (thumb, lift, stretch) = (newValue.first, newValue.second.first, newValue.second.second) }
    }

    /// 4 points beyond the track when lifted.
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
            row.foregroundStyle(.white.opacity(isChoice ? dimChoice : 1)).mask {
                Rectangle().overlay { if isChoice { glass.blendMode(.destinationOut) } }.compositingGroup()
            }
            if isChoice {
                row.foregroundStyle(Color.white.mix(with: Self.tint, by: strength)).mask { glass }
            }
        }
        .frame(width: segment * CGFloat(cells.count), height: Self.height)
        .padding(Self.room)
        .modifier(GlassLens(center: CGPoint(x: thumb + Self.room, y: Self.height / 2 + Self.room), size: size,
                            strength: strength))
        .padding(-Self.room)
    }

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
}

/// Shows what is under a capsule through a lens, which SwiftUI's own glass cannot do on the sidebar.
@available(macOS 26.0, *)
private struct GlassLens: ViewModifier {
    /// Nil in a build without Metal's compiler: the lens then bends nothing.
    private static let function = Bundle.main.url(forResource: "GlassLens", withExtension: "metallib")
        .map { ShaderFunction(library: ShaderLibrary(url: $0), name: "glass_lens") }

    let center: CGPoint
    let size: CGSize
    let strength: CGFloat

    func body(content: Content) -> some View {
        Group {
            if let function = Self.function {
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
        .background {
            GlassShadow(shape: Capsule(), radius: 6, opacity: 0.4 * strength)
                .frame(width: size.width, height: size.height)
                .position(center)
        }
    }
}

/// The disk's capacity, as a number to type and with a slider. It is saved when the slider is let go.
@available(macOS 26.0, *)
private struct CapacityRow: View {
    @ObservedObject var model: SidebarModel
    @ObservedObject var draft: SettingsDraft

    private var value: Int { Int(draft.shownCapacityText) ?? SettingsSnapshot.GuestDisk.minimumCapacityGiB }

    var body: some View {
        SliderRow(title: "Maximum data capacity", warning: draft.capacityWarning ?? draft.shownCapacityCorrection) {
            CapacityNumber(model: model, value: value, isEditable: draft.shownDisk != nil && draft.comingDisk == nil)
        } slider: {
            if let disk = draft.shownDisk {
                GlassSlider(title: "Maximum data capacity", unit: "GiB",
                            value: Binding { value } set: { draft.shownCapacityText = String($0) },
                            scale: MarkedScale(marks: disk.marks)) {
                    model.chooseCapacity()
                }
                .disabled(draft.comingDisk != nil)
                .opacity(draft.comingDisk != nil ? 0.4 : 1)
            }
        }
        .task(id: draft.shownCapacityCorrection) {
            guard draft.shownCapacityCorrection != nil, (try? await Task.sleep(for: .seconds(6))) != nil else { return }
            draft.shownCapacityCorrection = nil
        }
    }
}

/// The guest's memory, in steps of 4 GiB. The marks go up to the Mac's memory, but macOS needs some of it.
@available(macOS 26.0, *)
private struct MemoryRow: View {
    @ObservedObject var draft: SettingsDraft
    /// While the slider is held. The draft is saved as soon as it changes.
    @State private var dragged: Int?
    @State private var correction: String?

    private var host: HostResources { draft.snapshot.host }
    private var value: Int { dragged ?? draft.configuration.memoryGiB }
    private var warning: String? {
        value > host.memoryRange.upperBound ? "macOS needs at least \(HostResources.hostReserveGiB) GB" : nil
    }

    var body: some View {
        SliderRow(title: "Guest memory", warning: warning ?? correction) {
            Counter(value: value, unit: "of \(host.memoryGiB) GB").frame(height: ListLabel.height)
        } slider: {
            // A Mac with 8 GB has no choice.
            if host.memoryMarks.count > 1 {
                GlassSlider(title: "Guest memory", unit: "GB", value: Binding { value } set: { dragged = $0 },
                            scale: MarkedScale(marks: host.memoryMarks, fixedStep: HostResources.memoryStepGiB)) {
                    correction = warning
                    withAnimation(GlassTrack.settle) {
                        draft.configuration.memoryGiB = host.allowedMemory(value)
                        dragged = nil
                    }
                }
            }
        }
        .task(id: correction) {
            guard correction != nil, (try? await Task.sleep(for: .seconds(6))) != nil else { return }
            correction = nil
        }
    }
}

/// A sound level. It is saved whenever the pointer rests, also while the slider is held, so that it can be
/// set by ear.
@available(macOS 26.0, *)
private struct LevelRow: View {
    let level: LevelSlider
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        SliderRow(title: level.title, warning: nil) {
            Counter(value: level.value, unit: "dB", showsPlus: level.isGain).frame(height: ListLabel.height)
        } slider: {
            GlassSlider(title: level.title, unit: "dB", value: level.$value,
                        scale: MarkedScale(marks: level.marks, fixedStep: 1)) {}
        }
        .opacity(isEnabled ? 1 : 0.4)
        .animation(.smooth(duration: 0.2), value: isEnabled)
    }
}

/// A title and a number over a slider. A warning takes the title's place, so that nothing moves.
@available(macOS 26.0, *)
private struct SliderRow<Number: View, Slider: View>: View {
    let title: LocalizedStringKey
    let warning: String?
    @ViewBuilder let number: Number
    @ViewBuilder let slider: Slider

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                ZStack(alignment: .leading) {
                    if let warning {
                        WarningLabel(warning).transition(.blurReplace)
                    } else {
                        Text(title).transition(.blurReplace)
                    }
                }
                .animation(.smooth(duration: 0.25), value: warning)
                Spacer()
                number
            }
            slider
        }
        .padding(.vertical, 8)
    }
}

/// The number of a slider. It counts to VALUE like a mechanical counter, so all numbers in between go by.
/// They flow down while it increases and up while it decreases.
@available(macOS 26.0, *)
private struct Counter: View {
    let value: Int
    let unit: String
    var showsPlus = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        CounterWheels(shown: Double(value), unit: unit, showsPlus: showsPlus)
            // Without a bounce, which would count too far and back.
            .animation(reducesMotion ? nil : .smooth(duration: 0.4), value: value)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(showsPlus && value > 0 ? "+" : "")\(value) \(unit)")
    }
}

@available(macOS 26.0, *)
private struct CounterWheels: View, Animatable {
    /// Between two numbers while it counts.
    var shown: Double
    let unit: String
    let showsPlus: Bool

    var animatableData: Double {
        get { shown }
        set { shown = newValue }
    }

    /// Where each wheel stands, from the ones up. A wheel turns while the one below it goes from 9 to 0.
    private var wheels: [Double] {
        let size = abs(shown)
        var wheels = [size], unit = 10.0
        while size > unit - 1 {
            wheels.append((size / unit).rounded(.down) + max(size.truncatingRemainder(dividingBy: unit) - (unit - 1), 0))
            unit *= 10
        }
        return wheels
    }

    private var sign: String {
        let number = shown.rounded()
        return number < 0 ? "-" : number > 0 && showsPlus ? "+" : ""
    }

    var body: some View {
        let wheels = wheels
        HStack(spacing: 0) {
            Text(sign)
            ForEach(wheels.indices.reversed(), id: \.self) { place in
                CounterWheel(position: wheels[place], isOnes: place == 0, isNegative: shown < 0)
            }
            Text(" \(unit)")
        }
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        // SHOWN moves these already.
        .transaction { $0.animation = nil }
    }
}

@available(macOS 26.0, *)
private struct CounterWheel: View {
    private static let digitDistance: CGFloat = 15

    let position: Double
    let isOnes: Bool
    /// The digits of a negative number get smaller while it increases.
    let isNegative: Bool

    /// There are no zeros in front of a number.
    private func digit(_ number: Double) -> some View {
        Text(number < 1 && !isOnes ? "" : "\(Int(number.truncatingRemainder(dividingBy: 10)))")
    }

    var body: some View {
        let number = position.rounded(.down), turned = position - number
        let distance = isNegative ? -Self.digitDistance : Self.digitDistance
        // The place of a new first digit opens while that digit comes.
        PartOfWidth(part: isOnes ? 1 : min(position, 1)) {
            Text("0").hidden().overlay {
                ZStack {
                    digit(number).offset(y: turned * distance)
                    digit(number + 1).offset(y: (turned - 1) * distance)
                }
                .fixedSize()
                .frame(height: 20)
                .mask {
                    LinearGradient(stops: [.init(color: .clear, location: 0.06), .init(color: .black, location: 0.24),
                                           .init(color: .black, location: 0.76), .init(color: .clear, location: 0.94)],
                                   startPoint: .top, endPoint: .bottom)
                }
            }
        }
    }
}

/// Takes only a part of its view's width, from the right.
private struct PartOfWidth: Layout {
    let part: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        return CGSize(width: size.width * part, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

/// The capacity's number. A click turns it into a text field.
@available(macOS 26.0, *)
private struct CapacityNumber: View {
    @ObservedObject var model: SidebarModel
    let value: Int
    let isEditable: Bool
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    private var isTyping: Bool { model.typedCapacity != nil }

    var body: some View {
        HStack(spacing: 4) {
            if isTyping {
                TextField("Maximum data capacity in GiB", text: Binding { model.typedCapacity ?? "" } set: {
                    // SwiftUI also sets the text while it takes the field away.
                    if model.typedCapacity != nil { model.typedCapacity = String($0.filter(\.isWholeNumber).prefix(6)) }
                })
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .fixedSize()
                    .frame(minWidth: 30, alignment: .trailing)
                    .focused($isFocused)
                    .onAppear { isFocused = true }
                    .onSubmit { model.finishTyping() }
                    .onExitCommand { model.typedCapacity = nil }
                    .onChange(of: isFocused) { if !isFocused { model.finishTyping() } }
                Text("GiB")
            } else {
                Counter(value: value, unit: "GiB")
            }
        }
        .padding(.horizontal, 11)
        .frame(height: ListLabel.height)
        .background(.white.opacity(isTyping ? 0.2 : isHovered && isEditable ? 0.16 : isEditable ? 0.1 : 0), in: Capsule())
        .overlay {
            Capsule().strokeBorder(GlassTrack.tint, lineWidth: 1.5)
                .opacity(isTyping ? 1 : 0)
        }
        .contentShape(Capsule())
        .onTapGesture { if isEditable, !isTyping { model.typedCapacity = String(value) } }
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.15), value: isHovered)
        .animation(.smooth(duration: 0.2), value: isTyping)
        .help(isEditable ? "Click to type a capacity." : "")
        .accessibilityAddTraits(isEditable && !isTyping ? .isButton : [])
        .accessibilityLabel("Maximum data capacity")
        .accessibilityAction { if isEditable, !isTyping { model.typedCapacity = String(value) } }
    }
}

/// Sizes on a track with its marks at equal distances. Between two marks they change evenly.
private struct MarkedScale {
    /// Ascending, at least two.
    let marks: [Int]
    var fixedStep: Int?

    private func clamp(_ value: Int) -> Int { min(max(value, marks[0]), marks[marks.count - 1]) }

    /// 0 at the first mark, 1 at the last one.
    func part(of value: Int) -> CGFloat {
        let value = clamp(value)
        let next = max(marks.firstIndex { $0 >= value } ?? 1, 1)
        let (from, to) = (marks[next - 1], marks[next])
        return (CGFloat(next - 1) + CGFloat(value - from) / CGFloat(to - from)) / CGFloat(marks.count - 1)
    }

    /// Without a fixed one: 1 GiB up to 32 GiB, 4 GiB from 64 GiB, 16 GiB from 256 GiB.
    func step(at value: Int) -> Int { fixedStep ?? max(1, 1 << (Int(log2(Double(max(value, 1)))) - 4)) }

    func value(at part: CGFloat) -> Int {
        let place = min(max(part, 0), 1) * CGFloat(marks.count - 1)
        let index = min(Int(place), marks.count - 2)
        let (from, to) = (marks[index], marks[index + 1])
        let exact = CGFloat(from) + (place - CGFloat(index)) * CGFloat(to - from)
        let step = step(at: Int(exact))
        return min(max(Int((exact / CGFloat(step)).rounded()) * step, from), to)
    }

    /// The next step from VALUE, up or down.
    func next(from value: Int, up: Bool) -> Int {
        let step = step(at: up ? value : value - 1)
        return clamp(up ? (value / step + 1) * step : (value - 1) / step * step)
    }
}

/// A slider like the one in iOS, with marks. Held, its thumb is a lens over the track.
@available(macOS 26.0, *)
private struct GlassSlider: View {
    let title: LocalizedStringKey
    let unit: String
    @Binding var value: Int
    let scale: MarkedScale
    let commit: () -> Void
    @State private var width: CGFloat = 0
    /// The center of the thumb while it is held.
    @State private var held: CGFloat?
    /// From the center of the thumb to the pointer.
    @State private var grip: CGFloat = 0
    @State private var isLifted = false
    @State private var stretch: CGFloat = 0
    @GestureState private var isDragging = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private var ends: ClosedRange<CGFloat> {
        let inset = GlassSliderTrack.thumb.width / 2
        return inset...max(width - inset, inset + 1)
    }

    private func position(of value: Int) -> CGFloat {
        ends.lowerBound + scale.part(of: value) * (ends.upperBound - ends.lowerBound)
    }

    private func value(at x: CGFloat) -> Int {
        // The marks attract the thumb.
        if let mark = scale.marks.first(where: { abs(position(of: $0) - x) < 5 }) { return mark }
        return scale.value(at: (x - ends.lowerBound) / (ends.upperBound - ends.lowerBound))
    }

    var body: some View {
        GlassSliderTrack(marks: scale.marks.map { position(of: $0) }, thumb: held ?? position(of: value),
                         lift: isLifted ? 1 : 0, stretch: stretch)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .contentShape(Rectangle())
        .gesture(drag)
        .onChange(of: isDragging) { if !isDragging, held != nil { release() } }
        .task(id: stretch) {
            // The pointer rests: no more changes come.
            guard stretch != 0, (try? await Task.sleep(for: .milliseconds(60))) != nil else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.5)) { stretch = 0 }
        }
        .focusable(interactions: .activate)
        .onMoveCommand { direction in
            guard direction == .left || direction == .right else { return }
            move(up: direction == .right)
        }
        .accessibilityElement()
        .accessibilityLabel(Text(title))
        .accessibilityValue("\(value) \(unit)")
        .accessibilityAdjustableAction { move(up: $0 == .increment) }
    }

    private func move(up: Bool) {
        withAnimation(GlassTrack.settle) { value = scale.next(from: value, up: up) }
        commit()
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { drag in
                let begins = held == nil
                if begins {
                    let offset = drag.startLocation.x - position(of: value)
                    grip = abs(offset) < GlassSliderTrack.thumb.width / 2 + 4 ? offset : 0
                    if !reducesMotion { withAnimation(GlassTrack.lift) { isLifted = true } }
                }
                let x = drag.location.x - grip
                let inside = min(max(x, ends.lowerBound), ends.upperBound)
                withAnimation(.interactiveSpring(response: begins ? 0.3 : 0.12, dampingFraction: 0.8)) {
                    // The thumb gives a little at the ends.
                    held = inside + 6 * tanh((x - inside) / 40)
                    stretch = reducesMotion ? 0 : min(abs(drag.velocity.width) / 5000, 0.2)
                }
                let new = value(at: inside)
                guard new != value else { return }
                if scale.marks.contains(new) {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
                value = new
            }
            .onEnded { _ in release() }
    }

    private func release() {
        withAnimation(reducesMotion ? nil : .spring(response: 0.35, dampingFraction: 0.75)) { held = nil }
        withAnimation(reducesMotion ? nil : GlassTrack.settle.delay(0.06)) { isLifted = false }
        commit()
    }
}

/// The track, the marks and the thumb of a slider at one moment.
@available(macOS 26.0, *)
private struct GlassSliderTrack: View, Animatable {
    static let height: CGFloat = 26
    static let thumb = CGSize(width: 30, height: 18)
    private static let room: CGFloat = 16

    /// Where the marks are.
    let marks: [CGFloat]
    /// The center of the thumb.
    var thumb: CGFloat
    /// 0 is a solid thumb, 1 is a lens.
    var lift: CGFloat
    var stretch: CGFloat

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(thumb, AnimatablePair(lift, stretch)) }
        set { (thumb, lift, stretch) = (newValue.first, newValue.second.first, newValue.second.second) }
    }

    var body: some View {
        let strength = min(max(lift, 0), 1)
        let size = CGSize(width: (Self.thumb.width + 16 * lift) * (1 + stretch),
                          height: (Self.thumb.height + 10 * lift) * (1 - stretch * 0.55))
        // An overlay, because a thumb that springs past the end must not make the track wider: the end
        // would move with it, without end.
        Color.clear.frame(height: Self.height).overlay(alignment: .leading) {
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.18)).frame(height: 6)
                Capsule().fill(Color.white.mix(with: GlassTrack.tint, by: strength)).frame(width: max(thumb, 6), height: 6)
                ForEach(marks, id: \.self) { mark in
                    Capsule()
                        .fill(.white.opacity(mark <= thumb + 0.5 ? 0.9 : 0.4))
                        .frame(width: 2, height: 5)
                        .position(x: mark, y: Self.height / 2 + 10)
                }
                Capsule()
                    .fill(.white.opacity(1 - strength))
                    .shadow(color: .black.opacity(0.25 * (1 - strength)), radius: 3, y: 1)
                    .frame(width: size.width, height: size.height)
                    .position(x: thumb, y: Self.height / 2)
            }
        }
        .padding(Self.room)
        .modifier(GlassLens(center: CGPoint(x: thumb + Self.room, y: Self.height / 2 + Self.room), size: size,
                            strength: strength))
        .padding(-Self.room)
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
    enum Removal { case possible, highlighted }

    static let height: CGFloat = 28
    static let removalWidth: CGFloat = 16
    let title: String
    let symbol: String
    /// At the other end of the row.
    var detail: String?
    /// The Delete button, in the place of the detail.
    var removal: Removal?
    /// Shows a check mark in place of the symbol.
    var isChecked = false
    /// Shows a spinner in place of both.
    var isComing = false
    /// Never shortens the title.
    var isWhole = false

    var body: some View {
        HStack(spacing: 7) {
            // A symbol effect would not follow the row while it moves.
            ZStack {
                Image(systemName: symbol).opacity(isChecked || isComing ? 0 : 1).scaleEffect(isChecked ? 0.5 : 1)
                Image(systemName: "checkmark").opacity(isChecked && !isComing ? 1 : 0).scaleEffect(isChecked ? 1 : 0.5)
                if isComing { Spinner().transition(.opacity) }
            }
            .animation(.smooth(duration: 0.25), value: isComing)
            .font(.system(size: 12))
            .frame(width: 16)
            ZStack(alignment: .leading) {
                Text(title).lineLimit(1).truncationMode(.middle).fixedSize(horizontal: isWhole, vertical: false)
                    .id(title).transition(.blurReplace)
            }
            if detail != nil || removal != nil {
                Spacer(minLength: 4)
                ZStack(alignment: .trailing) {
                    if let detail { Text(detail).foregroundStyle(.secondary).fixedSize().opacity(removal == nil ? 1 : 0) }
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(removal == .highlighted ? 1 : 0.55))
                        .opacity(removal == nil ? 0 : 1)
                        .frame(width: Self.removalWidth)
                }
                .animation(.easeOut(duration: 0.12), value: removal)
            }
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
    @ObservedObject var model: SidebarModel
    let picker: ChoicePicker
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        let current = picker.choices.first { $0.id == picker.selection }
        ListLabel(title: current?.name ?? picker.selection, symbol: picker.symbol ?? "", isComing: current?.isComing == true)
            .foregroundStyle(.white)
            // The list has the name until it is back in the field.
            .opacity(model.presentedList == picker.title ? 0 : 1)
            .background(.white.opacity(0.1), in: Capsule())
            .clipShape(Capsule())
            .contentShape(Capsule())
            .animation(reducesMotion ? nil : FieldList.resize, value: picker.selection)
            .help(picker.selection)
            .anchorPreference(key: ListFields.self, value: .bounds) { [.init(picker: picker, bounds: $0)] }
            .gesture(FieldList.drag(model, field: picker.title, opens: true))
            .accessibilityRepresentation {
                Menu(current?.name ?? picker.selection) {
                    ForEach(picker.choices) { choice in
                        Button(choice.detail.map { "\(choice.name), \($0)" } ?? choice.name) { picker.selection = choice.id }
                    }
                    if let add = picker.add { Button(add.name, action: add.perform) }
                    if let remove = picker.remove {
                        ForEach(picker.choices.filter(\.isRemovable)) { choice in
                            Button("Delete \(choice.name)…", role: .destructive) { remove(choice.id) }
                        }
                    }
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
    /// From one name's width to another's.
    static let resize = Animation.spring(response: 0.4, dampingFraction: 0.76)

    @ObservedObject var model: SidebarModel
    let picker: ChoicePicker
    let size: CGSize
    /// Where the field is.
    let control: CGRect
    @State private var isPresented = false
    @State private var isGrown = false
    /// The glass comes at once, and goes when the list is almost as small as the field.
    @State private var isGlass = false
    /// Where the list opened. It keeps the width while it closes, so that the names stay whole.
    @State private var opened: CGRect?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    static func drag(_ model: SidebarModel, field: String, opens: Bool) -> some Gesture {
        func follow(_ value: DragGesture.Value, isOver: Bool) {
            model.listDrag = .init(field: field, opens: opens, start: value.startLocation, location: value.location,
                                   isOver: isOver)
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
    private var removes: Bool { picker.remove != nil && picker.choices.contains(where: \.isRemovable) }

    private var rowHeight: CGFloat {
        min(32, (size.height - 2 * SidebarLayout.margin - 2 * Self.inset - gap) / rowCount)
    }

    private var frame: CGRect {
        let height = rowHeight * rowCount + gap + 2 * Self.inset
        // As wide as the field, but with room for the details, the buttons and the place to add a choice.
        let hasDetails = picker.choices.contains { $0.detail != nil }
        let width = min((hasDetails ? max(control.width + 60, 200) : max(control.width, 146)) + (removes ? 26 : 0),
                        size.width - 2 * SidebarLayout.cardInset)
        let top = control.midY - Self.inset - (CGFloat(current) + 0.5) * rowHeight
        return CGRect(x: max(control.maxX - width, SidebarLayout.cardInset),
                      y: max(min(top, size.height - SidebarLayout.margin - height), SidebarLayout.margin),
                      width: width, height: height)
    }

    /// The row at POINT. The one after the choices adds a choice.
    private func row(at point: CGPoint) -> Int? {
        let list = opened ?? frame
        guard list.contains(point) else { return nil }
        let y = point.y - list.minY - Self.inset
        let choice = Int((y / rowHeight).rounded(.down))
        if (0..<count).contains(choice) { return choice }
        return picker.add != nil && y >= CGFloat(count) * rowHeight + gap ? count : nil
    }

    /// Whether POINT, which is in ROW, is on its Delete button.
    private func isRemoval(at point: CGPoint, in row: Int?) -> Bool {
        guard removes, let row, row < count, picker.choices[row].isRemovable else { return false }
        return point.x > (opened ?? frame).maxX - Self.inset - 11 - ListLabel.removalWidth - 5
    }

    private func highlight(_ row: Int?, at point: CGPoint) {
        if row != model.highlightedRow { model.highlightedRow = row }
        let isRemoval = isRemoval(at: point, in: row)
        if isRemoval != model.highlightsRemoval { model.highlightsRemoval = isRemoval }
    }

    private func removal(_ index: Int) -> ListLabel.Removal? {
        guard removes, picker.choices[index].isRemovable, model.highlightedRow == index else { return nil }
        return model.highlightsRemoval ? .highlighted : .possible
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
        .gesture(Self.drag(model, field: picker.title, opens: false))
        .onContinuousHover(coordinateSpace: .settings) { phase in
            if case .active(let point) = phase, isOpen, model.listDrag == nil { highlight(row(at: point), at: point) }
        }
        // Not while it closes: a click then is for what is under it.
        .allowsHitTesting(isOpen)
        .onChange(of: model.listDrag) { _, drag in if let drag, drag.field == picker.title { follow(drag) } }
        .onChange(of: isOpen) { _, isOpen in isOpen ? open() : close() }
        .onChange(of: model.expanded) { if !model.expanded { model.openList = nil } }
        .onDisappear {
            // The field can go while the list closes.
            if model.presentedList == picker.title { model.presentedList = nil }
        }
    }

    private var list: some View {
        let shape = RoundedRectangle(cornerRadius: isGrown ? 17 : ListLabel.height / 2)
        let list = opened ?? frame
        let shown = isGrown ? list : control
        // The current row is on the control until the list grows.
        let content = CGFloat(current) * rowHeight + Self.inset + (rowHeight - control.height) / 2
        return rows
            .frame(width: list.width, height: list.height)
            .offset(x: isGrown ? 0 : -Self.inset, y: isGrown ? 0 : -content)
            .frame(width: shown.width, height: shown.height, alignment: .topLeading)
            .clipShape(shape)
            .modifier(PanelGlass(tone: model.tone, shape: shape, shadow: 14, shadowOpacity: isGrown ? 0.45 : 0,
                                 opacity: isGlass ? 1 : 0))
            .offset(x: shown.minX, y: shown.minY)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(picker.choices.enumerated()), id: \.element.id) { index, choice in
                // The text stays where it is in the field.
                ListLabel(title: choice.name, symbol: picker.symbol ?? "", detail: choice.detail,
                          removal: removal(index), isChecked: index == current && isGrown, isComing: choice.isComing,
                          // On its way into a wider field, unless that has no room for it either.
                          isWhole: index == current && !isOpen && control.width < 270)
                    .padding(.horizontal, -Self.inset)
                    .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
            }
            if let add = picker.add {
                ListLabel(title: add.name, symbol: "plus")
                    .padding(.horizontal, -Self.inset)
                    .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
                    .padding(.top, gap)
                    .overlay(alignment: .top) { Separator().padding(.horizontal, 11).padding(.top, gap / 2) }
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
            guard drag.opens, !drag.isOver else { return model.listDrag = nil }
            model.listDragOpened = true
            model.openList = picker.title
        }
        // The list can open with another choice under the pointer.
        let moved = !model.listDragOpened
            || hypot(drag.location.x - drag.start.x, drag.location.y - drag.start.y) > 4
        let row = moved ? row(at: drag.location) : nil
        highlight(row, at: drag.location)
        guard drag.isOver else { return }
        model.listDrag = nil
        model.listDragOpened = false
        // The click that opened the list leaves it open.
        guard moved else { return }
        if let row, row == count, let add = picker.add {
            if add.changesField { leave(then: add.perform) } else { add.perform() }
        }
        let removes = isRemoval(at: drag.location, in: row)
        if removes, let row { picker.remove?(picker.choices[row].id) }
        // The list shrinks to the new choice, and to the width of its name.
        withAnimation(reducesMotion ? .easeOut(duration: 0.15) : Self.resize) {
            if let row, row < count, !removes { picker.selection = picker.choices[row].id }
            model.openList = nil
        }
    }

    /// The list shrinks into the field, which then has its name again before it changes.
    private func leave(then change: @escaping () -> Void) {
        Task {
            try? await Task.sleep(for: .milliseconds(reducesMotion ? 150 : 200))
            var atOnce = Transaction()
            atOnce.disablesAnimations = true
            withTransaction(atOnce) {
                isPresented = false
                if model.presentedList == picker.title { model.presentedList = nil }
            }
            try? await Task.sleep(for: .milliseconds(20))
            change()
        }
    }

    private func open() {
        isPresented = true
        opened = frame
        model.presentedList = picker.title
        withAnimation(reducesMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.38, bounce: 0.28)) { isGrown = true }
        withAnimation(.easeOut(duration: 0.12)) { isGlass = true }
    }

    private func close() {
        model.highlightedRow = nil
        model.highlightsRemoval = false
        withAnimation(.easeInOut(duration: 0.2).delay(reducesMotion ? 0 : 0.18)) { isGlass = false }
        withAnimation(reducesMotion ? .easeOut(duration: 0.15) : Self.resize, completionCriteria: .removed) {
            isGrown = false
        } completion: {
            guard !isOpen else { return }
            isPresented = false
            opened = nil
            if model.presentedList == picker.title { model.presentedList = nil }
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
    @ObservedObject var tone: PanelTone
    @State private var resetPress = LiquidPress()
    @State private var websitePress = LiquidPress()
    @State private var resets = 0
    /// The center of the glass under a press.
    @State private var drop: CGFloat = 0
    @State private var isLifted = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private var press: LiquidPress { resetPress.isPressed ? resetPress : websitePress }

    /// The light of the pointer becomes a drop of glass, which leans with the drag.
    private func follow() {
        guard press.isPressed else {
            return withAnimation(reducesMotion ? nil : GlassTrack.settle) { isLifted = false }
        }
        let center = SidebarLayout.buttonSize * (resetPress.isPressed ? 0.5 : 1.5) + 1
        if !isLifted { drop = center }
        withAnimation(reducesMotion ? nil : GlassTrack.lift) {
            isLifted = true
            drop = center + 6 * tanh(press.drag.width / 30)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            Button("Reset", systemImage: "arrow.counterclockwise") {
                resets += 1
                withAnimation(reducesMotion ? nil : GlassTrack.settle) { draft.restoreDefaults() }
                Task { await model.save(withCapacity: true) }
            }
            .buttonStyle(LiquidPressReader(mouse: model.mouse, press: $resetPress))
            // The arrow turns once, because the changes can be out of sight.
            .symbolEffect(.rotate.counterClockwise, options: .speed(2.5), value: resets)
            .foregroundStyle(tone.icon.opacity(draft.showsDefaults ? 0.4 : 1))
            .disabled(draft.showsDefaults)
            .help("Reset to this Mac’s recommended settings.")
            Rectangle()
                .fill(tone.icon.opacity(0.3))
                .frame(width: 1, height: 16)
                .accessibilityHidden(true)
            Button("Website", systemImage: "info", action: model.openWebsite)
                .buttonStyle(LiquidPressReader(mouse: model.mouse, press: $websitePress))
                .foregroundStyle(tone.icon)
                .help("Open the website of VRChat for Mac")
        }
        .labelStyle(GlassIconStyle())
        .shadow(color: tone.iconShadow, radius: 1.5, y: 0.5)
        // The drop is over the edge and bends it too.
        .overlay { GlassEdge(shape: Capsule()) }
        .modifier(PressDrop(x: drop, lift: isLifted ? 1 : 0))
        .onChange(of: press) { follow() }
        .modifier(PointerLight(shape: Capsule(), strength: tone.light, isOn: !press.isPressed) { [isReset = draft.showsDefaults] in
            // Reset has nothing to do.
            !isReset || $0.x > SidebarLayout.buttonSize
        })
        .modifier(PanelGlass(tone: tone, shape: Capsule(), shadow: 6, hasEdge: false, isButton: true))
        .modifier(PressStretch(press: press))
    }
}

/// The sidebar's Close button, in the place of the button that opened it.
@available(macOS 26.0, *)
private struct CloseButton: View {
    @ObservedObject var model: SidebarModel
    @ObservedObject var draft: SettingsDraft
    @ObservedObject var tone: PanelTone
    @State private var press = LiquidPress()

    var body: some View {
        // The shortcut works when no view has the keyboard. In the text field, Escape leaves that instead.
        Button("Close", systemImage: "xmark", action: model.saveAndClose)
            .foregroundStyle(tone.icon)
            .labelStyle(GlassIconStyle())
            .shadow(color: tone.iconShadow, radius: 1.5, y: 0.5)
            .buttonStyle(LiquidPressReader(mouse: model.mouse, press: $press))
            .modifier(PointerLight(shape: Circle(), strength: tone.light))
            .modifier(ButtonGlass(tone: tone, press: press))
            .keyboardShortcut(model.typedCapacity == nil && draft.newDisk == nil ? .cancelAction : nil)
            .help("Close")
    }
}

/// The glass of what is on the sidebar. The system's glass would be almost black here, because it cannot
/// show the glass under it.
private struct PanelGlass<Outline: InsettableShape>: ViewModifier {
    @ObservedObject var tone: PanelTone
    let shape: Outline
    let shadow: CGFloat
    var shadowOpacity: CGFloat = 0.35
    /// Of the glass. A list in its field has only the field's own fill.
    var opacity: CGFloat = 1
    var hasEdge = true
    var isButton = false

    func body(content: Content) -> some View {
        content
            .background { shape.fill((isButton ? tone.button : tone.raised).opacity(0.8)).opacity(opacity) }
            .background {
                // It blurs what it covers. A dark one would make the color dull over a bright game.
                shape.fill(.ultraThinMaterial).environment(\.colorScheme, .light).opacity(opacity)
            }
            .overlay { if hasEdge { GlassEdge(shape: shape).opacity(opacity) } }
            .background {
                GlassShadow(shape: shape, radius: shadow, opacity: shadowOpacity * (1 - 0.5 * tone.luminance))
            }
    }
}

/// A round button on the sidebar.
private struct ButtonGlass: ViewModifier {
    let tone: PanelTone
    let press: LiquidPress

    func body(content: Content) -> some View {
        content
            .modifier(PressLight(press: press, shape: Capsule()))
            .modifier(PanelGlass(tone: tone, shape: Capsule(), shadow: 6, isButton: true))
            .modifier(PressStretch(press: press))
    }
}

/// Light in the glass of a button. It is brightest under the pointer and moves with it.
private struct PointerLight<Outline: Shape>: ViewModifier {
    let shape: Outline
    /// Whether it is a soft shade, because nothing can be brighter than the light glass under it.
    var isShade = false
    var strength: CGFloat = 1
    var isOn = true
    /// Whether what is under the pointer reacts to it.
    var reacts: (CGPoint) -> Bool = { _ in true }
    @State private var pointer: CGPoint?
    /// Where the light goes out.
    @State private var last = CGPoint.zero

    func body(content: Content) -> some View {
        let isLit = isOn && pointer.map(reacts) == true
        content
            .background {
                let color = isShade ? Color.black : .white, strength = isShade ? 0.4 : strength
                RadialGradient(stops: [.init(color: color.opacity(0.5 * strength), location: 0),
                                       .init(color: color.opacity(0.22 * strength), location: 0.42),
                                       .init(color: color.opacity(0.06 * strength), location: 0.78),
                                       .init(color: color.opacity(0), location: 1)],
                               center: .center, startRadius: 0, endRadius: 30)
                    .frame(width: 60, height: 60)
                    .position(pointer ?? last)
                    .opacity(isLit ? 1 : 0)
                    .animation(.easeOut(duration: isLit ? 0.12 : 0.25), value: isLit)
                    .clipShape(shape)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): (pointer, last) = (point, point)
                case .ended: pointer = nil
                }
            }
    }
}

/// A round drop of glass that grows under a press and bends what it covers.
@available(macOS 26.0, *)
private struct PressDrop: ViewModifier, Animatable {
    /// Around the buttons, for the drop.
    private static let room: CGFloat = 12
    /// The center of the drop.
    var x: CGFloat
    /// 0 is no glass.
    var lift: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(x, lift) }
        set { (x, lift) = (newValue.first, newValue.second) }
    }

    func body(content: Content) -> some View {
        let button = SidebarLayout.buttonSize
        let diameter = (button + 6) * max(lift, 0)
        content
            .padding(Self.room)
            .modifier(GlassLens(center: CGPoint(x: x + Self.room, y: button / 2 + Self.room),
                                size: CGSize(width: diameter, height: diameter), strength: min(max(lift * 4, 0), 1)))
            .padding(-Self.room)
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

/// A button in a row of the sidebar.
private struct RowButtonStyle: PrimitiveButtonStyle {
    let mouse: MousePress

    func makeBody(configuration: Configuration) -> some View {
        Button(action: configuration.trigger) {
            configuration.label.font(.system(size: 13)).padding(.horizontal, 12).frame(height: ListLabel.height)
        }
        .buttonStyle(FlatButtonStyle(mouse: mouse))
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

/// The button and the sidebar that it becomes: the system's regular glass, with the press that glass has
/// in iOS.
@available(macOS 26.0, *)
private struct LiquidGlass: ViewModifier {
    let radius: CGFloat
    let press: LiquidPress
    /// Whether it is light, for a dark icon.
    let isBright: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .circular)
        content
            .modifier(PressLight(press: press, shape: shape))
            .background { RegularGlass(radius: radius, isBright: isBright).allowsHitTesting(false).accessibilityHidden(true) }
            .overlay { GlassEdge(shape: shape) }
            .modifier(PressStretch(press: press))
    }
}

/// AppKit's glass. SwiftUI's kept a displaced copy of the game in it after it grew quickly, and turned
/// light by itself over a bright game, under light text.
@available(macOS 26.0, *)
private struct RegularGlass: View, Animatable {
    var radius: CGFloat
    let isBright: Bool

    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    var body: some View { Glass(radius: max(radius, 0), isBright: isBright) }

    private struct Glass: NSViewRepresentable {
        let radius: CGFloat
        let isBright: Bool

        func makeNSView(context: Context) -> GlassView { GlassView() }

        /// By itself it would not get smaller than a few points.
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: GlassView, context: Context) -> CGSize? {
            proposal.replacingUnspecifiedDimensions()
        }

        func updateNSView(_ view: GlassView, context: Context) { view.show(radius: radius, isBright: isBright) }
    }

    /// Turns light or dark by fading out over new glass. When the button over a bright game grew into the
    /// sidebar, glass whose appearance changed stayed light about every second time, under white text.
    private final class GlassView: NSView {
        private var glass: NSGlassEffectView?
        private var isBright = false

        func show(radius: CGFloat, isBright: Bool) {
            if glass == nil || isBright != self.isBright {
                let new = NSGlassEffectView(frame: bounds)
                new.style = .regular
                new.appearance = NSAppearance(named: isBright ? .aqua : .darkAqua)
                // Without a tint, dark glass is almost black over a dark game.
                new.tintColor = isBright ? nil : NSColor(white: 1, alpha: 0.12)
                new.autoresizingMask = [.width, .height]
                if let old = glass {
                    addSubview(new, positioned: .below, relativeTo: old)
                    NSAnimationContext.runAnimationGroup {
                        $0.duration = 0.18
                        old.animator().alphaValue = 0
                    } completionHandler: {
                        old.removeFromSuperview()
                    }
                } else {
                    addSubview(new)
                }
                glass = new
                self.isBright = isBright
            }
            if let glass, glass.cornerRadius != radius { glass.cornerRadius = radius }
        }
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
            // A click in the text field goes to that instead.
            rootView.model.finishTyping()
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
    override func cancelOperation(_ sender: Any?) { model.escape() }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\u{1b}" { model.escape() }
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
