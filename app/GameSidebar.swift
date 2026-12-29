// SPDX-License-Identifier: MIT
//
// Settings as Liquid Glass over the game window (ADR-0048). One piece of glass in the window's corner has three dots, is
// a bar with buttons while the pointer is close. Beside it comes the field that one of them opens: the settings or the
// sound (SoundField.swift). The camera's button has its choices beside it while it is held (ADR-0054, GlassDrops.swift).
// scripts/build-app.sh builds this with SettingsForm.swift into libvfm_sidebar.dylib.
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
        model.press = { [weak self] part in
            guard let self else { return }
            open = open == part ? nil : part
        }
        model.select = { [weak self] in self?.open = $0 }
        model.close = { [weak self] in self?.open = nil }
        model.takesKeyboard = { [weak self] in
            guard let self, isOpen else { return }
            overlay.window?.makeFirstResponder(overlay)
        }
        overlay.frame = gameView.bounds
        gameView.addSubview(overlay)
        overlay.isHidden = true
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
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { self?.follow(event) == true } ? nil : event
        }
        // The settings are then in the glass from the start when it first grows.
        model.load()
    }

    /// The menu's command opens the settings also over another field.
    var isOpen: Bool {
        get { open != nil }
        set { open = newValue ? .settings : nil }
    }

    private var open: SidebarPart? {
        didSet {
            guard open != oldValue else { return }
            if let open { show(open, after: oldValue) } else { hide() }
            titlebarPassage.coveredWidth = open.map { overlay.bounds.maxX - SidebarLayout.frame(in: overlay.bounds, needs: model.needs(of: $0)).minX }
            if (open == nil) != (oldValue == nil) { openChanged() }
        }
    }

    var showsButton: Bool {
        get { model.showsButton }
        set {
            guard newValue != model.showsButton else { return }
            overlay.isHidden = false
            // The drops have their own animations (DropFlow).
            model.showsButton = newValue
            if newValue, !isOpen, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { startRipple() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in self?.hideUnusedOverlay() }
        }
    }

    var expandsButton: Bool {
        get { model.expandsButton }
        set { if newValue != model.expandsButton { model.expandsButton = newValue } }
    }

    private func startRipple() {
        guard RippleView.function != nil else { return }
        let ripple = Ripple()
        model.ripple = ripple
        DispatchQueue.main.asyncAfter(deadline: .now() + Ripple.end + 0.05) { [model] in
            if model.ripple === ripple { model.ripple = nil }
        }
    }

    var rippleFrame: NSRect {
        guard model.ripple != nil else { return .zero }
        let reach = Ripple.reach * SidebarLayout.buttonSize / 2
        let place = SidebarLayout.dotsFrame(in: overlay.bounds).insetBy(dx: -reach, dy: -reach)
        return overlay.convert(place.intersection(overlay.bounds), to: nil)
    }

    func updateRipple(with image: CGImage, frame: NSRect) {
        var place = overlay.convert(frame, from: nil)
        if !overlay.isFlipped { place.origin.y = overlay.bounds.height - place.maxY }
        model.ripple?.picture = Ripple.Picture(image: image, frame: place)
    }

    var buttonFrame: NSRect { model.showsButton && !isOpen ? backdropFrame : .zero }

    var backdropFrame: NSRect {
        let place = open.map { SidebarLayout.frame(in: overlay.bounds, needs: model.needs(of: $0)) }
            ?? (model.expandsButton ? SidebarLayout.barFrame(in: overlay.bounds) : SidebarLayout.dotsFrame(in: overlay.bounds))
        return overlay.convert(place, to: nil)
    }

    func updateBackdrop(withRed red: CGFloat, green: CGFloat, blue: CGFloat) {
        if isOpen { model.tone.follow(red: red, green: green, blue: blue) }
        let new = Backdrop(red: red, green: green, blue: blue, after: model.backdrop)
        guard new.differs(from: model.backdrop) else { return }
        withAnimation(.easeInOut(duration: 0.35)) { model.backdrop = new }
    }

    var soundGlass: VfmGlassShape { shape(of: model.blurring.sound) }
    var cameraGlass: VfmGlassShape { shape(of: model.blurring.camera) }
    var gateGlass: VfmGlassShape { shape(of: model.gateGlass) }

    var glassMoved: () -> Void {
        get { model.glassMoved }
        set { model.glassMoved = newValue }
    }

    private func shape(of glass: BlurringGlass.Piece) -> VfmGlassShape {
        var place = glass.drop.frame
        if !overlay.isFlipped { place.origin.y = overlay.bounds.height - place.maxY }
        return VfmGlassShape(frame: overlay.convert(place, to: nil), cornerRadius: glass.drop.radius, blur: glass.blur)
    }

    func clickedBeside() { model.dismiss() }

    /// Whether the event is a part of a swipe that closes the field, which nothing else gets.
    private func follow(_ event: NSEvent) -> Bool {
        let field = open.map { SidebarLayout.frame(in: overlay.bounds, needs: model.needs(of: $0)) } ?? .zero
        switch model.swipe.follow(event, in: isOpen ? overlay.window : nil, width: overlay.bounds.maxX - field.minX) {
        case .none:
            return false
        case .middle:
            return true
        case .end(let closes):
            if closes { model.dismiss() }
            if isOpen { withAnimation(animation(.spring(duration: 0.4, bounce: 0.25))) { model.swipe.distance = 0 } }
            return true
        }
    }

    private func show(_ part: SidebarPart, after old: SidebarPart?) {
        model.load()
        if old == nil { model.tone.start(with: model.backdrop) }
        if old == .settings {
            // Escape would close it first, out of sight.
            model.draft?.newDisk = nil
            Task { await model.save(withCapacity: true) }
        }
        if model.barHold == nil { model.moveThumb(to: CGFloat(part.rawValue)) }
        // One field becomes another in the same glass.
        withAnimation(model.expanded ? animation(.spring(duration: 0.42, bounce: 0.16)) : nil) { model.presented = part }
        overlay.openedAt = ProcessInfo.processInfo.systemUptime
        if let window = overlay.window { overlay.followPointer(at: window.mouseLocationOutsideOfEventStream) }
        overlay.isHidden = false
        overlay.window?.makeFirstResponder(overlay)
        Task {
            await waitForDraft()
            // Lay the field out first, so that it grows with its glass.
            overlay.layoutSubtreeIfNeeded()
            DispatchQueue.main.async { [self] in
                guard isOpen else { return }
                withAnimation(animation(.spring(duration: 0.5, bounce: 0.24))) { model.expanded = true }
            }
        }
    }

    /// The first time, the settings come with the launcher's reply. Without them the glass would grow to another
    /// height first.
    private func waitForDraft() async {
        let deadline = ContinuousClock.now + .milliseconds(200)
        while model.draft == nil, model.loadError == nil, .now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func hide() {
        let hasCapacity = model.presented == .settings
        // The window looks for the pointer again, and the dots would be a bar until then.
        if model.holdsBar, !model.hasBar { model.expandsButton = false }
        Task { await model.save(withCapacity: hasCapacity) }
        withAnimation(animation(.spring(duration: 0.36, bounce: 0.1))) {
            model.expanded = false
            model.swipe.distance = 0
        } completion: { [self] in
            guard !isOpen else { return }
            // Their keyboard shortcuts go too: the Escape key is the game's again.
            model.presented = nil
            model.draft?.newDisk = nil
            hideUnusedOverlay()
        }
    }

    /// During play there is nothing over the game to draw or to take clicks.
    private func hideUnusedOverlay() {
        guard !isOpen, model.presented == nil, !model.showsButton else { return }
        overlay.isHidden = true
        // The last step of its animations may not come to a view that is hidden.
        model.blurring = BlurringGlass()
        model.gateGlass = BlurringGlass.Piece()
    }

    private func animation(_ animation: Animation) -> Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .linear(duration: 0) : animation
    }
}

/// What opens from the window's corner.
private enum SidebarPart: Int { case settings, sound }

/// The color of the game under the round buttons, for what comes out of them.
private struct Backdrop: Equatable {
    var red = 1.0, green = 1.0, blue = 1.0
    var isBright = false

    init() {}

    /// Between bright and dark, it stays as it was.
    init(red: CGFloat, green: CGFloat, blue: CGFloat, after old: Backdrop) {
        (self.red, self.green, self.blue) = (red, green, blue)
        isBright = 0.2126 * red + 0.7152 * green + 0.0722 * blue > (old.isBright ? 0.5 : 0.6)
    }

    func differs(from old: Backdrop) -> Bool {
        isBright != old.isBright || max(abs(red - old.red), abs(green - old.green), abs(blue - old.blue)) > 0.04
    }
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

    /// Of a list on the sidebar: one step lighter, with more of the game's color.
    var raised: Color { Self.color(vivid(2) * 0.34 + 0.18) }

    /// How strong the light under the pointer is. A white icon needs it weaker over a bright game.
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
    }
}

/// The corners of the window and of the bar share one center.
private enum SidebarLayout {
    /// Of the cards, the fields in them and the buttons beside the title.
    static let fieldFill = Color.white.opacity(0.1)
    /// The corner radius of a window with a toolbar in macOS 26.
    static let windowCornerRadius: CGFloat = 26
    /// From the window to all glass.
    static let margin: CGFloat = 10
    /// Of round buttons, and of the circle around an icon in the bar.
    static let buttonSize = (windowCornerRadius - margin) * 2
    /// From a field or the bar to the round buttons in it, and between those.
    static let buttonMargin: CGFloat = 7
    /// Of a field.
    static let cornerRadius = buttonSize / 2 + buttonMargin
    /// Its circles have less space beside them than at the ends, where they are level with a field's buttons.
    static let barWidth: CGFloat = 40
    /// From one icon in the bar to the next.
    static let iconStep = buttonSize + buttonMargin
    /// That of the sound's field.
    static let barLength = 2 * cornerRadius + 2 * iconStep
    /// From the bar to the button under it and to what is beside it.
    static let buttonGap = margin

    static let cardInset: CGFloat = 13
    static let cardCornerRadius: CGFloat = 12
    static let rowInset: CGFloat = 16
    static let rowHeight: CGFloat = 46
    /// Above and below a line of text in a row.
    static let textInset: CGFloat = 14
    /// Below the last line of the header.
    static let headerInset: CGFloat = 8
    /// What a field needs, without scrolling, and its distance from the window's right edge.
    struct Needs: Equatable {
        let size: CGSize
        let right: CGFloat
    }

    static let settingsWidth: CGFloat = 400
    /// Of what is beside the bar.
    static let besideBar = margin + barWidth + buttonGap

    /// The settings scroll in a window that is lower.
    static func size(in game: CGSize, needs: Needs) -> CGSize {
        CGSize(width: max(buttonSize, min(needs.size.width, game.width - margin - needs.right)),
               height: max(buttonSize, min(needs.size.height, game.height - margin * 2)))
    }

    static func frame(in game: NSRect, needs: Needs) -> NSRect {
        let size = size(in: game.size, needs: needs)
        return NSRect(x: game.maxX - needs.right - size.width, y: game.maxY - margin - size.height,
                      width: size.width, height: size.height)
    }

    static func dotsFrame(in game: NSRect) -> NSRect {
        NSRect(x: game.maxX - margin - (barWidth + buttonSize) / 2, y: game.maxY - margin - buttonMargin - buttonSize,
               width: buttonSize, height: buttonSize)
    }

    /// With the button under it.
    static func barFrame(in game: NSRect) -> NSRect {
        let length = barLength + buttonGap + barWidth
        return NSRect(x: game.maxX - margin - barWidth, y: game.maxY - margin - length, width: barWidth, height: length)
    }

    /// For the glass, from the top left.
    static func drops(in game: CGRect) -> CornerDrops.Layout {
        .init(center: iconCenter(0, in: game), dotsWidth: buttonSize, width: barWidth, barLength: barLength, top: cornerRadius,
              corner: cornerRadius - barWidth / 2, step: iconStep, gap: buttonGap)
    }

    /// Where the bar and what comes out of it can be, also when they go a little too far.
    static func barArea(in game: CGRect) -> CGRect {
        let left = choices(in: game, current: 0).minX - 40
        return CGRect(x: left, y: 0, width: game.width - left, height: margin + barLength + CGFloat(cameraIcon) * iconStep + 40).integral
    }

    /// The same for both fields.
    static func fieldArea(in game: CGRect) -> CGRect {
        let width = min(margin + settingsWidth + 60, game.width)
        return CGRect(x: game.width - width, y: 0, width: width, height: game.height).integral
    }

    /// In the bar, from the top. The fields' icons are above it.
    static let cameraIcon = 2
    private static let choiceWidth: CGFloat = 90

    static func iconCenter(_ index: Int, in game: CGRect) -> CGPoint {
        CGPoint(x: game.width - margin - barWidth / 2, y: margin + cornerRadius + CGFloat(index) * iconStep)
    }

    /// The bar with the camera's choices. The CURRENT one is beside the camera's icon.
    static func choices(in game: CGRect, current: Int) -> CGRect {
        let width = choiceWidth + 2 * buttonMargin
        return CGRect(x: game.width - besideBar - width, y: margin + CGFloat(cameraIcon - current) * iconStep, width: width, height: barLength)
    }

    /// The one of COUNT choices at the height of POINT, or nil away from them.
    static func choice(at point: CGPoint, of count: Int, current: Int, in game: CGRect) -> Int? {
        let frame = choices(in: game, current: current)
        let reach = CGRect(x: frame.minX - 24, y: frame.minY - margin, width: frame.width + 24, height: frame.height + margin + 40)
        guard reach.contains(point) else { return nil }
        return min(max(Int(((point.y - frame.minY - buttonMargin / 2) / iconStep).rounded(.down)), 0), count - 1)
    }

    static func field(in game: CGRect, needs: Needs) -> Drop {
        let size = size(in: game.size, needs: needs)
        return Drop(frame: CGRect(x: game.width - needs.right - size.width, y: margin, width: size.width, height: size.height),
                    radius: cornerRadius)
    }
}

/// The sidebar's settings, kept by the launcher.
@available(macOS 26.0, *)
@MainActor
private final class SidebarModel: ObservableObject, SettingsActions {
    private static let unavailable = "The launcher did not respond. Try again."

    @Published private(set) var draft: SettingsDraft?
    @Published private(set) var loadError: String?
    /// What is in the field, also while it is on its way out.
    @Published var presented: SidebarPart?
    /// The field is there, beside the bar.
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

    /// The three dots, which are the bar while the pointer is close.
    @Published var showsButton = false
    @Published var expandsButton = false
    @Published var ripple: Ripple?
    @Published var backdrop = Backdrop()
    /// The icon that opened the field, from the top.
    var source: Int { presented?.rawValue ?? 0 }
    /// There is glass in the corner.
    var hasDrop: Bool { expanded || showsButton }
    /// It is the bar, with the button under it.
    var hasBar: Bool { holdsThumb || (holdsBar ? pointsAtBar : expanded || expandsButton) }
    /// The settings' field goes to the window's edge, and the bar is over its corner, as three dots without
    /// glass until the pointer comes.
    var holdsBar: Bool { expanded && presented == .settings }
    /// The pointer is over the bar in that field. Elsewhere there are only the dots.
    @Published private(set) var pointsAtBar = false
    private var leavingBar: Task<Void, Never>?

    /// POINT is from the top left of the GAME, or nil when the pointer has left the field.
    func followPointer(_ point: CGPoint?, in game: CGRect) {
        let width = SidebarLayout.barWidth, height = pointsAtBar ? SidebarLayout.barLength : 2 * SidebarLayout.cornerRadius
        let place = CGRect(x: game.maxX - SidebarLayout.margin - width, y: SidebarLayout.margin, width: width, height: height)
            .insetBy(dx: -4, dy: -4)
        if point.map(place.contains) == true {
            leavingBar?.cancel()
            leavingBar = nil
            if !pointsAtBar { pointsAtBar = true }
        } else if pointsAtBar, leavingBar == nil {
            // Not at once: the pointer can leave it for a moment.
            leavingBar = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                (leavingBar, pointsAtBar) = (nil, false)
            }
        }
    }
    var hasInfo: Bool { hasBar && !holdsBar }

    /// Not published: it follows the glass on the screen, and no view needs it.
    var blurring = BlurringGlass() {
        didSet { if blurring != oldValue { glassMoved() } }
    }
    /// Of the noise gate's slider.
    var gateGlass = BlurringGlass.Piece() {
        didSet { if gateGlass != oldValue { glassMoved() } }
    }
    var glassMoved = {}

    /// A press on the bar, which can go on from one icon to the next.
    struct BarHold: Equatable {
        /// From the icon's center to the pointer.
        let grip: CGFloat
        /// The press was on the icon of the open field, which a click closes.
        let closes: Bool
        var hasMoved = false
    }

    @Published private(set) var barHold: BarHold?
    /// Where the circle around the chosen icon is, in icons from the top.
    @Published private(set) var thumbPlace: CGFloat = 0
    /// It is there only during a press, and is then a drop of glass.
    var holdsThumb: Bool { barHold != nil }
    /// This one is filled.
    var chosenIcon: Int? { expanded || holdsThumb ? Int(thumbPlace.rounded()) : nil }

    /// A new one appears in its place.
    func moveThumb(to place: CGFloat, with animation: Animation = .spring(duration: 0.35, bounce: 0.2)) {
        guard place != thumbPlace else { return }
        withAnimation(holdsThumb && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? animation : nil) { thumbPlace = place }
    }

    /// DRAG is the press in the window. What an icon has shows at once, and changes with the icon that the pointer is on.
    /// Left of the bar the pointer is for the camera's choices, and the icon stays.
    func followBar(_ drag: MousePress.Drag?, in game: CGRect) {
        guard let drag else { return }
        let first = SidebarLayout.iconCenter(0, in: game), last = SidebarLayout.cameraIcon
        if barHold == nil {
            let y = drag.start.y - first.y, icon = Int((y / SidebarLayout.iconStep).rounded())
            let grip = y - CGFloat(icon) * SidebarLayout.iconStep
            guard hasBar, 0...last ~= icon, abs(drag.start.x - first.x) <= SidebarLayout.barWidth / 2 else { return }
            moveThumb(to: CGFloat(icon))
            barHold = BarHold(grip: grip, closes: expanded && presented?.rawValue == icon)
            showIcon(icon)
        }
        guard var hold = barHold, let old = chosenIcon else { return }
        hold.hasMoved = hold.hasMoved || hypot(drag.translation.width, drag.translation.height) > 4
        if hold != barHold { barHold = hold }
        guard hold.hasMoved else { return }
        let point = CGPoint(x: drag.start.x + drag.translation.width, y: drag.start.y + drag.translation.height)
        let isOnBar = point.x > first.x - (SidebarLayout.barWidth + SidebarLayout.buttonGap) / 2
        guard isOnBar else {
            moveThumb(to: CGFloat(old))
            return highlightQuality(at: point, in: game)
        }
        highlightQuality(at: nil, in: game)
        moveThumb(to: min(max((point.y - first.y - hold.grip) / SidebarLayout.iconStep, 0), CGFloat(last)),
                  with: .interactiveSpring(response: 0.14, dampingFraction: 0.8))
        guard let icon = chosenIcon, icon != old else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        showIcon(icon)
    }

    private func showIcon(_ icon: Int) {
        if let part = SidebarPart(rawValue: icon) {
            picksCamera = false
            isOnChoices = false
            return select(part)
        }
        guard let current = Self.cameraQualities.firstIndex(where: { $0.id == draft?.cameraQuality }) else { return }
        cameraPick = (current, current)
        picksCamera = true
        // They take the field's place.
        dismiss()
    }

    func endBarHold() {
        guard let hold = barHold, let icon = chosenIcon else { return }
        moveThumb(to: CGFloat(icon))
        barHold = nil
        if picksCamera {
            picksCamera = false
            isOnChoices = false
            chooseCamera(cameraPick.highlighted)
        } else if hold.closes, !hold.hasMoved {
            dismiss()
        }
    }

    /// While the bar is held at the camera, its choices are beside it.
    @Published private(set) var picksCamera = false
    /// Their places from the top. The second one is chosen when the button is let go. The first one is beside the camera's icon,
    /// and stays the same until the next press, so that the choices do not move while they are there.
    @Published private(set) var cameraPick = (current: 0, highlighted: 0)
    /// The pointer is on the choices, so the drop of glass is there and not in the bar.
    @Published private(set) var isOnChoices = false
    /// The best one is at the top.
    static let cameraQualities = Array(CameraQuality.choices.reversed())
    var cameraQuality: ChoicePicker.Choice? { Self.cameraQualities.first { $0.id == draft?.cameraQuality } }

    /// Away from the choices, and without a POINT, it is the one that is set.
    private func highlightQuality(at point: CGPoint?, in game: CGRect) {
        guard picksCamera else { return }
        let pointed = point.flatMap { SidebarLayout.choice(at: $0, of: Self.cameraQualities.count, current: cameraPick.current, in: game) }
        if isOnChoices != (pointed != nil) { isOnChoices = pointed != nil }
        let new = pointed ?? cameraPick.current
        guard new != cameraPick.highlighted else { return }
        cameraPick.highlighted = new
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    func chooseCamera(_ index: Int) {
        guard let draft, Self.cameraQualities.indices.contains(index), draft.cameraQuality != Self.cameraQualities[index].id else { return }
        draft.cameraQuality = Self.cameraQualities[index].id
        objectWillChange.send()
        saveSoon()
    }
    let tone = PanelTone()
    enum NumberField { case memory, capacity }

    /// The number whose text field is open, and what is in that.
    @Published var typing: (field: NumberField, text: String)? {
        didSet {
            if typing == nil, oldValue != nil { takesKeyboard() }
        }
    }
    /// What the settings need at the sidebar's width, without scrolling.
    @Published private(set) var headerHeight: CGFloat = 66
    @Published private(set) var rowsHeight: CGFloat = 160

    func needs(of part: SidebarPart) -> SidebarLayout.Needs {
        switch part {
        case .settings: .init(size: CGSize(width: SidebarLayout.settingsWidth, height: headerHeight + rowsHeight), right: SidebarLayout.margin)
        case .sound: .init(size: SoundField<EmptyView>.size, right: SidebarLayout.besideBar)
        }
    }
    let mouse = MousePress()
    let swipe = SidebarSwipe()
    /// The files that the VMM and this process share are outside the folders that the sandbox closes.
    let levels = ProcessInfo.processInfo.environment["VFM_AUDIO_LEVELS"].flatMap(AudioLevels.init)
    /// Opens the field, or closes it.
    var press: (SidebarPart) -> Void = { _ in }
    var select: (SidebarPart) -> Void = { _ in }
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

    /// SAVES is what the request saves.
    @discardableResult
    private func send(_ request: SettingsRequest, saves: SettingsDraft.Settings? = nil) async -> SettingsReply? {
        do {
            let reply = try await SettingsClient.send(request, to: socketPath)
            if let draft {
                draft.follow(reply.snapshot, sent: reply.error == nil ? saves : nil)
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
                                                     cameraQuality: cameraQuality, audio: audio),
                                     saves: (configuration, cameraQuality, audio)) else {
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

    func openPictures() { Task { await send(SettingsRequest(action: .openPictures)) } }

    func openWebsite() { Task { await send(SettingsRequest(action: .openWebsite)) } }

    let gateSlider = GateSlider()

    /// Two fingers on the sound's field move the noise gate's level.
    func scrollGate(_ event: NSEvent) {
        guard let draft else { return }
        gateSlider.scroll(event, in: &draft.audio)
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

    /// When a typed number was corrected. The click that took the keyboard from it may be beside the sidebar.
    private var correctedTyping: ContinuousClock.Instant?

    /// Closes the text field, and takes its number or the closest one that is possible.
    func finishTyping() {
        guard let (field, text) = typing, let draft else { return }
        typing = nil
        guard let value = Int(text) else { return }
        let isPossible: Bool
        switch field {
        case .memory:
            isPossible = withAnimation(GlassTrack.settle) { draft.chooseMemory(value) }
        case .capacity:
            draft.shownCapacityText = String(value)
            isPossible = chooseCapacity()
        }
        if !isPossible { correctedTyping = .now }
    }

    /// Saves the capacity, or the closest one that is possible. A new disk's is only shown until the disk
    /// is created. Returns whether it was possible.
    @discardableResult
    func chooseCapacity() -> Bool {
        let corrected = withAnimation(GlassTrack.settle) { draft?.correctCapacity() ?? false }
        if draft?.newDisk == nil { Task { await save(withCapacity: true) } }
        return !corrected
    }

    /// The Escape key closes what is open: a list, the name of a new disk, or the sidebar, which saves.
    func escape() {
        guard openList == nil else { return openList = nil }
        if let draft, draft.newDisk != nil {
            return withAnimation(.smooth(duration: 0.25)) { draft.newDisk = nil }
        }
        guard draft?.capacityEdited == true else { return close() }
        Task { if await save(withCapacity: true) { close() } }
    }

    /// Closes the sidebar, which saves. It stays open when that changes a typed number, to say why.
    func dismiss() {
        finishTyping()
        if let corrected = correctedTyping, corrected.duration(to: .now) < .milliseconds(500) { return takesKeyboard() }
        close()
    }
}

/// The glass in the corner, which is the dots, the bar or a field, and what is in it.
@available(macOS 26.0, *)
private struct SidebarView: View {
    @ObservedObject var model: SidebarModel
    @State private var infoPress = LiquidPress()

    var body: some View {
        GeometryReader { geometry in
            let game = CGRect(origin: .zero, size: geometry.size)
            let needs = model.needs(of: model.presented ?? .settings)
            ZStack(alignment: .topLeading) {
                Color.clear
                if let ripple = model.ripple {
                    RippleView(ripple: ripple, layout: SidebarLayout.drops(in: game))
                        .id(ObjectIdentifier(ripple))
                }
                // Fields come out from under the bar. Their order never changes, or what is on one would be behind the glass
                // of the other from one moment to the next. Text in rows needs the other glass, which is less clear.
                flow(game, needs) { drops, _ in
                    DropGlass(drops: [drops.sounds < 1 ? drops.opened : .none], isClear: false, joins: CornerDrops.reach,
                              area: SidebarLayout.fieldArea(in: game))
                        .accessibilityHidden(true)
                        .opacity(1 - drops.sounds)
                        .offset(x: drops.swiped)
                    ClearGlass(drops: [drops.sounds > 0 ? drops.opened : .none], joins: CornerDrops.reach,
                               area: SidebarLayout.fieldArea(in: game))
                        // It comes and goes under the bar, which would show it there as a dark spot.
                        .opacity(drops.sounds * Flow.part(drops.expanded, 0, 0.06))
                        .offset(x: drops.swiped)
                }
                field(SidebarLayout.size(in: game.size, needs: needs), right: needs.right)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .modifier(SwipeOffset(swipe: model.swipe))
                if model.presented == .sound, let draft = model.draft {
                    GateSliderGlass(model: model, draft: draft, slider: model.gateSlider, field: SidebarLayout.field(in: game, needs: needs).frame)
                }
                flow(game, needs) { drops, pieces in
                    // On the settings' field the dots have no glass, and the bar has that of the lists there.
                    let list = drops.held * drops.barred, bar = drops.bar
                    if list > 0 {
                        Color.clear
                            .frame(width: bar.frame.width, height: bar.frame.height)
                            .modifier(PanelGlass(tone: model.tone, shape: RoundedRectangle(cornerRadius: bar.radius, style: .circular),
                                                 shadow: 14, shadowOpacity: 0.45 * list, opacity: list))
                            .offset(x: bar.frame.minX, y: bar.frame.minY)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    ClearGlass(drops: drops.held < 1 ? pieces : pieces.map { _ in .none }, joins: drops.joins, area: SidebarLayout.barArea(in: game),
                               hidden: Drop(frame: CGRect(origin: CGPoint(x: game.maxX + 20, y: SidebarLayout.margin), size: SoundField<EmptyView>.size),
                                            radius: SidebarLayout.cornerRadius))
                        .opacity(1 - drops.held)
                }
                flow(game, needs) { drops, _ in
                    BlurFollower(model: model, place: \.blurring, glass: BlurringGlass(drops)).frame(width: 0, height: 0).accessibilityHidden(true)
                    if drops.popped > 0 { CameraChoices(model: model, drops: drops) }
                    BarIcons(model: model, drops: drops, infoPress: $infoPress)
                }
            }
        }
        .ignoresSafeArea()
        // The text is light in light mode too, so the glass is dark.
        .environment(\.colorScheme, .dark)
    }

    private func flow(_ game: CGRect, _ needs: SidebarLayout.Needs, @ViewBuilder _ content: @escaping (CornerDrops, [Drop]) -> some View) -> some View {
        DropFlow(model: model, game: game, needs: needs, infoPress: infoPress, swipe: model.swipe, content: content)
    }

    /// What is in the field, which grows from an icon in the bar.
    private func field(_ size: CGSize, right: CGFloat) -> some View {
        let expanded = model.expanded, start = SidebarLayout.buttonSize, inset = SidebarLayout.buttonMargin
        let shape = RoundedRectangle(cornerRadius: expanded ? SidebarLayout.cornerRadius : start / 2, style: .circular)
        return ZStack(alignment: .topTrailing) {
            if let part = model.presented {
                content(part)
                    .modifier(ToneText(tone: model.tone))
                    .frame(width: size.width, height: size.height)
                    .id(part)
                    .transition(.blurReplace)
                    .scaleEffect(expanded ? 1 : 0.6, anchor: .topTrailing)
                    .blur(radius: expanded ? 0 : 16)
                    // The growing glass uncovers it.
                    .animation(expanded ? .easeOut(duration: 0.08) : .easeIn(duration: 0.1).delay(0.16)) {
                        $0.opacity(expanded ? 1 : 0)
                    }
            }
        }
        .frame(width: expanded ? size.width : start, height: expanded ? size.height : start, alignment: .topTrailing)
        .background { ToneFill(tone: model.tone, isOn: expanded && model.presented != .sound) }
        .clipShape(shape)
        .padding(.top, SidebarLayout.margin + (expanded ? 0 : inset + CGFloat(model.source) * SidebarLayout.iconStep))
        .padding(.trailing, expanded ? right : SidebarLayout.margin + (SidebarLayout.barWidth - start) / 2)
        .allowsHitTesting(expanded)
        .accessibilityHidden(!expanded)
    }

    @ViewBuilder
    private func content(_ part: SidebarPart) -> some View {
        if let draft = model.draft {
            switch part {
            case .settings: GlassSettings(model: model, draft: draft)
            case .sound: SoundPanel(model: model, draft: draft)
            }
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

/// The glass that the game is blurred behind, from the top left of the game. The settings' glass blurs the game itself.
private struct BlurringGlass: Equatable {
    struct Piece: Equatable {
        var drop = Drop.none
        /// How much of the blur there is, 0 to 1.
        var blur = 0.0
    }

    var sound = Piece(), camera = Piece()

    init() {}

    init(_ drops: CornerDrops) {
        // The springs go a little too far.
        sound = Piece(drop: drops.opened, blur: Flow.part(drops.expanded, 0, 1) * Flow.part(drops.sounds, 0, 1))
        sound.drop.frame.origin.x += drops.swiped
        camera = Piece(drop: drops.camera, blur: Flow.part(drops.popped, 0, 1))
        // Where the others are does not matter then.
        if sound.blur == 0 { sound = Piece() }
        if camera.blur == 0 { camera = Piece() }
    }
}

/// Gives the model GLASS at each step of its animations, as the glass itself gets them.
@available(macOS 26.0, *)
private struct BlurFollower<Glass>: NSViewRepresentable {
    let model: SidebarModel
    let place: ReferenceWritableKeyPath<SidebarModel, Glass>
    let glass: Glass

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { model[keyPath: place] = glass }
}

/// The glass of the bar and of the sound's field, which look the same. Each has a container, because the glass in one
/// container only fades together.
@available(macOS 26.0, *)
private struct ClearGlass: View {
    /// The black on it. Clear glass makes the game lighter.
    private static let shade = 0.45

    let drops: [Drop]
    let joins: CGFloat
    let area: CGRect
    var hidden = Drop.none

    var body: some View {
        DropGlass(drops: drops, isClear: true, joins: joins, area: area, shade: Self.shade, hidden: hidden)
            .accessibilityHidden(true)
    }
}

/// Gives CONTENT the drops in the corner while they move, and all of their glass with the press that is on it.
@available(macOS 26.0, *)
private struct DropFlow<Content: View>: View {
    @ObservedObject var model: SidebarModel
    let game: CGRect
    let needs: SidebarLayout.Needs
    let infoPress: LiquidPress
    @ObservedObject var swipe: SidebarSwipe
    @ViewBuilder let content: (CornerDrops, [Drop]) -> Content
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        let layout = SidebarLayout.drops(in: game)
        let choices = SidebarLayout.choices(in: game, current: model.cameraPick.current)
        // Each of these changes with an animation of its own.
        Animated(AnimatablePair(needs.size.animatableData, needs.right)) { needs in
            let size = CGSize(width: needs.first.first, height: needs.first.second)
            let field = SidebarLayout.field(in: game, needs: .init(size: size, right: needs.second))
            Animated(AnimatablePair(model.expanded ? 1.0 : 0, AnimatablePair(swipe.distance, model.presented == .sound ? 1.0 : 0))) { opening in
                Animated(model.hasDrop ? 1.0 : 0) { grown in
                    Animated(model.hasBar ? 1.0 : 0) { stretched in
                        Animated(model.hasInfo ? 1.0 : 0) { split in
                            Animated(model.picksCamera ? 1.0 : 0) { popped in
                                let drops = CornerDrops(layout: layout, field: field, choices: choices, grown: grown, stretched: stretched,
                                                        split: split, expanded: opening.first, source: model.source, popped: popped,
                                                        swiped: opening.second.first, sounds: opening.second.second)
                                pressed(infoPress, on: CGSize(width: layout.width, height: layout.width)) { info in
                                    content(drops, [drops.bar, info(drops.info), drops.bridge, drops.camera])
                                }
                            }
                            .animation(reducesMotion ? nil : model.picksCamera ? .spring(duration: 0.34, bounce: 0.18) : .timingCurve(0.6, 0, 0.5, 1, duration: 0.26),
                                       value: model.picksCamera)
                        }
                        .animation(reducesMotion ? nil : .drop(comes: model.hasInfo), value: model.hasInfo)
                    }
                    .animation(reducesMotion ? nil : .drop(comes: model.hasBar), value: model.hasBar)
                }
                .animation(reducesMotion ? nil : .drop(comes: model.hasDrop), value: model.hasDrop)
            }
        }
    }

    private func pressed(_ press: LiquidPress, on size: CGSize,
                         @ViewBuilder _ content: @escaping (@escaping (Drop) -> Drop) -> some View) -> some View {
        let stretch = AnimatablePair(press.scale(size).animatableData, press.offset.animatableData)
        return Animated(stretch) { stretch in
            content { drop in
                drop.scaled(by: CGSize(width: stretch.first.first, height: stretch.first.second),
                            offset: CGSize(width: stretch.second.first, height: stretch.second.second))
            }
        }
        .animation(press.animation, value: press)
    }
}

private extension Animation {
    /// Of the glass in the corner and what is on it.
    static func drop(comes: Bool) -> Animation {
        comes ? .timingCurve(0.25, 0.6, 0.2, 1, duration: Ripple.growDuration) : .timingCurve(0.6, 0, 0.5, 1, duration: 0.42)
    }
}

/// What is on a drop has a PART of its size.
private struct DropSize: ViewModifier {
    let part: Double

    func body(content: Content) -> some View {
        content.scaleEffect(max(part, 0.001)).opacity(part > 0 ? 1 : 0)
    }
}

/// The three dots, the icons in the bar that they become, and the one under it. The icons are on the bar's glass and have
/// none of their own.
@available(macOS 26.0, *)
private struct BarIcons: View {
    @ObservedObject var model: SidebarModel
    let drops: CornerDrops
    @Binding var infoPress: LiquidPress
    /// The icon under the pointer.
    @State private var hovered: Int?
    @State private var hoversInfo = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            target("Settings", help: "Settings (⌘,)", .settings)
            target("Sound", help: model.draft?.audio.summary ?? "Sound", .sound)
            camera
            BarSymbols(model: model, drops: drops, volume: model.draft?.audio.volume ?? 0, hovered: hovered)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            CornerIcon(mouse: model.mouse, press: $infoPress, action: model.openWebsite) {
                Image(systemName: "info").fontWeight(hoversInfo ? .black : .semibold)
            }
                .onHover { hoversInfo = $0 }
                .modifier(PressStretch(press: infoPress))
                .modifier(DropSize(part: drops.infoIcon))
                .allowsHitTesting(model.hasInfo)
                .modifier(Reachable(model: model, title: "Website", help: "Open the website of VRChat for Mac"))
                .position(x: drops.info.frame.midX, y: drops.info.frame.midY)
        }
    }

    /// What the pointer finds. The model follows the press itself, which can go on to another icon.
    private func place(_ index: Int) -> some View {
        Color.clear
            .frame(width: SidebarLayout.barWidth, height: SidebarLayout.iconStep)
            .contentShape(Rectangle())
            .onTapGesture {}
            .onHover { if $0 { hovered = index } else if hovered == index { hovered = nil } }
            .modifier(DropSize(part: drops.icons))
    }

    private func target(_ title: LocalizedStringKey, help: String, _ part: SidebarPart) -> some View {
        place(part.rawValue)
            .modifier(Reachable(model: model, title: title, help: help))
            .accessibilityAddTraits(model.expanded && model.presented == part ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { model.press(part) }
            .position(drops.icon(part.rawValue))
    }

    /// Its choices are beside it while it is held.
    private var camera: some View {
        place(SidebarLayout.cameraIcon)
            .modifier(Reachable(model: model, title: "Camera quality", help: """
                Camera quality: \(model.cameraQuality.map { "\($0.name) (\($0.detail ?? ""))" } ?? "unknown")
                Hold the button and slide to the left for another one.
                """))
            .accessibilityValue(model.cameraQuality?.name ?? "")
            .accessibilityAdjustableAction { direction in
                guard let current = SidebarModel.cameraQualities.firstIndex(where: { $0.id == model.cameraQuality?.id }) else { return }
                model.chooseCamera(current + (direction == .increment ? -1 : 1))
            }
            .position(drops.icon(SidebarLayout.cameraIcon))
    }

    /// Clicks need the bar. Assistive apps can also press the icons while they are dots.
    private struct Reachable: ViewModifier {
        @ObservedObject var model: SidebarModel
        let title: LocalizedStringKey
        let help: String

        func body(content: Content) -> some View {
            content
                .help(help)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .allowsHitTesting(model.hasBar)
                .accessibilityHidden(!model.hasDrop)
        }
    }
}

/// The dots or the icons. The one whose field is open is filled, and so is the one under the pointer. While the bar is held, a
/// drop of clear glass is around the chosen one. It goes with the pointer from icon to icon and bends the icons under it.
@available(macOS 26.0, *)
private struct BarSymbols: View {
    @ObservedObject var model: SidebarModel
    let drops: CornerDrops
    let volume: Int
    let hovered: Int?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    private func isFilled(_ index: Int) -> Bool {
        index == model.chosenIcon || index == hovered && model.hasBar && !model.holdsThumb
    }

    private var holdsDrop: Bool { model.holdsThumb && !model.isOnChoices }

    /// Around the bar, for the glass, which is wider.
    private static let room: CGFloat = 16

    var body: some View {
        let frame = drops.bar.frame.insetBy(dx: -Self.room, dy: -Self.room)
        // The model moves it.
        Animated(model.thumbPlace) { thumb in
            Animated(holdsDrop ? 1.0 : 0) { lift in
                Animated(model.holdsThumb ? 1.0 : 0) { size in
                    let center = CGPoint(x: drops.center.x - frame.minX, y: drops.icon(0).y - frame.minY + thumb * drops.layout.step)
                    let width = (SidebarLayout.buttonSize + 18 * lift) * size, strength = min(max(lift, 0), 1)
                    ZStack(alignment: .topLeading) {
                        // Behind the dots in the settings' field it is like the one of Reset, in the other corner.
                        Circle()
                            .fill(SidebarLayout.fieldFill)
                            .opacity(drops.plain)
                            .frame(width: SidebarLayout.buttonSize, height: SidebarLayout.buttonSize)
                            .position(x: center.x, y: drops.icon(0).y - frame.minY)
                        Circle()
                            .fill(.white.opacity((model.holdsThumb ? 0.34 : 0.22) - 0.22 * strength))
                            .strokeBorder(.white.opacity(0.4 * (1 - strength)), lineWidth: 1)
                            .opacity(drops.barred)
                            .frame(width: max(width, 0), height: max(width, 0))
                            .position(center)
                        ForEach(0..<3) { index in
                            let place = CGPoint(x: drops.icon(index).x - frame.minX, y: drops.icon(index).y - frame.minY)
                            Circle()
                                .frame(width: 3.6, height: 3.6)
                                .modifier(DropSize(part: drops.dots))
                                .position(place)
                            symbol(index)
                                .symbolVariant(isFilled(index) ? .fill : .none)
                                .font(.system(size: GlassIconStyle.size, weight: .semibold))
                                .modifier(DropSize(part: drops.icons))
                                .position(place)
                        }
                        .foregroundStyle(.white)
                    }
                    .frame(width: max(frame.width, 1), height: max(frame.height, 1))
                    .modifier(GlassLens(center: center, size: CGSize(width: width, height: width), strength: strength * size))
                }
                .animation(reducesMotion ? nil : model.holdsThumb ? .spring(duration: 0.3, bounce: 0.25) : .easeIn(duration: 0.18), value: model.holdsThumb)
            }
            .animation(reducesMotion ? nil : holdsDrop ? GlassTrack.lift : GlassTrack.settle, value: holdsDrop)
        }
        .offset(x: frame.minX, y: frame.minY)
    }

    private func symbol(_ index: Int) -> Image {
        switch index {
        case 0: return Image(systemName: "gearshape")
        case 1:
            // As in the menu bar, it has fewer waves when the game is quieter.
            let range = AudioSettings.gainRange, part = Double(volume - range.lowerBound) / Double(range.count - 1)
            return Image(systemName: "speaker.wave.2", variableValue: min(1, 0.05 + 1.3 * part))
        default: return Image(systemName: "video")
        }
    }
}

/// The camera's qualities in a bar of their own. The one that a release would choose has a plain highlight, because glass
/// on the bar's glass is too much. It is a drop only while the pointer is on the choices.
@available(macOS 26.0, *)
private struct CameraChoices: View {
    @ObservedObject var model: SidebarModel
    let drops: CornerDrops
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    /// Around the bar, for the drop, which is wider.
    private static let room: CGFloat = 16

    var body: some View {
        let height = SidebarLayout.buttonSize, inset = SidebarLayout.buttonMargin, shown = Flow.ease(drops.popped, 0.35, 1)
        let frame = drops.choices.insetBy(dx: -Self.room, dy: -Self.room), glass = drops.camera.frame
        let highlighted = model.cameraPick.highlighted
        Animated(CGFloat(highlighted)) { place in
            Animated(model.isOnChoices ? 1.0 : 0) { lift in
                let strength = min(max(lift, 0), 1)
                let center = CGPoint(x: frame.width / 2, y: Self.room + inset + height / 2 + place * SidebarLayout.iconStep)
                let size = CGSize(width: drops.choices.width - 2 * inset + 20 * lift, height: height + 10 * lift)
                ZStack {
                    Capsule().fill(.white.opacity(0.16 - 0.04 * strength))
                        .frame(width: size.width, height: size.height)
                        .position(center)
                    VStack(spacing: inset) {
                        ForEach(Array(SidebarModel.cameraQualities.enumerated()), id: \.element.id) { index, quality in
                            Text(quality.name)
                                .foregroundStyle(.white.opacity(index == highlighted ? 1 : 0.7))
                                .frame(height: height)
                        }
                    }
                    .font(.system(size: 13, weight: .semibold))
                }
                .frame(width: frame.width, height: frame.height)
                .modifier(GlassLens(center: center, size: size, strength: strength))
            }
            .animation(reducesMotion ? nil : model.isOnChoices ? GlassTrack.lift : GlassTrack.settle, value: model.isOnChoices)
        }
        .animation(reducesMotion ? nil : .spring(duration: 0.2, bounce: 0.2), value: highlighted)
        // With the glass, so that the drop does not come out of it on the way.
        .scaleEffect(max(min(glass.width / drops.choices.width, glass.height / drops.choices.height), 0.01))
        .opacity(shown)
        .blur(radius: 6 * (1 - shown))
        .position(x: glass.midX, y: glass.midY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// An icon with glass of its own, which gets the PRESS.
@available(macOS 26.0, *)
private struct CornerIcon<Symbol: View>: View {
    let mouse: MousePress
    @Binding var press: LiquidPress
    let action: () -> Void
    @ViewBuilder let symbol: Symbol

    var body: some View {
        Button(action: action) {
            symbol
                .font(.system(size: GlassIconStyle.size, weight: .semibold))
                .frame(width: SidebarLayout.buttonSize, height: SidebarLayout.buttonSize)
                .contentShape(Circle())
        }
        .buttonStyle(LiquidPressReader(mouse: mouse, press: $press))
        .foregroundStyle(.white)
        .modifier(PressLight(press: press, shape: Circle()))
    }
}

/// The microphone's sound under the noise gate's level and the switches for what else changes it.
@available(macOS 26.0, *)
private struct SoundPanel: View {
    @ObservedObject var model: SidebarModel
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        SoundField(audio: draft.audio, levels: model.levels, isOpen: model.expanded, slider: model.gateSlider) {
            GateButton(slider: model.gateSlider, audio: $draft.audio)
            Spacer(minLength: 0)
            FieldSwitch(model: model, effect: .echoSuppression, isOn: $draft.audio.echoSuppression)
            FieldSwitch(model: model, effect: .voiceIsolation, isOn: $draft.audio.isolation)
            FieldSwitch(model: model, effect: .automaticGain, isOn: $draft.audio.automaticGain)
        }
        .foregroundStyle(.white)
        .onChange(of: draft.audio) { model.saveSoon() }
    }
}

/// The noise gate's level, in the field's top left corner. While it is held, GateSliderGlass is in its place.
@available(macOS 26.0, *)
private struct GateButton: View {
    /// For the longest number.
    static let size = CGSize(width: 70, height: SidebarLayout.buttonSize)

    @ObservedObject var slider: GateSlider
    @Binding var audio: AudioSettings
    @State private var hasBegun = false
    @GestureState private var isPressed = false

    var body: some View {
        let isShown = slider.hold == nil
        // This takes the press and never changes: a view that gets hidden loses its gesture. So a new press can also come while the
        // slider is still on its way back into the button.
        Color.clear
            .frame(width: Self.size.width, height: Self.size.height)
            .contentShape(Capsule())
            .overlay { GateNumber(audio: audio).opacity(isShown ? 1 : 0).allowsHitTesting(false) }
            .modifier(PointerLight(shape: Capsule(), isOn: isShown))
            .background { Capsule().fill(.white.opacity(isShown ? 0.14 : 0)).allowsHitTesting(false) }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($isPressed) { _, isPressed, _ in isPressed = true }
                .onChanged { drag in
                    if !hasBegun { slider.press(at: drag.startLocation.x, audio) }
                    hasBegun = true
                    slider.drag(by: drag.translation.width, in: &audio)
                }
                .onEnded { slider.drag(by: $0.translation.width, in: &audio) })
            .onChange(of: isPressed) {
                guard !isPressed else { return }
                hasBegun = false
                slider.release()
            }
            .focusable(interactions: .activate)
            .onMoveCommand { SliderMove(slider, audio).step(up: $0 == .up || $0 == .right, in: &audio) }
            .help("""
                Threshold of the noise gate. Hold and slide, or swipe up or down with two fingers.

                While you are quieter than this, others do not hear you. Pitches under it are dimmed. Raise it if others hear \
                people around you. Lower it if your own words are cut off. All the way down, the gate is off.
                """)
            .accessibilityRepresentation { VStack { GateRepresentation(audio: $audio) } }
    }
}

@available(macOS 26.0, *)
private struct GateNumber: View {
    let audio: AudioSettings
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        ZStack {
            if audio.gate {
                Counter(value: Int(audio.gateLevel.rounded()), unit: "dB").transition(.blurReplace)
            } else {
                Text("Off").transition(.blurReplace)
            }
        }
        .font(.system(size: 12, weight: .regular))
        .foregroundStyle(.white)
        .animation(reducesMotion ? nil : .smooth(duration: 0.2), value: audio.gate)
        .frame(width: GateButton.size.width, height: GateButton.size.height)
    }
}

/// The noise gate's slider while its button is held, in the system's glass, which blurs what is behind it. It grows out of the
/// button to both sides, at the same height and with the thumb right under the pointer. So where it is depends on the level, and it
/// can go beyond the field, which would cut it off. The number is back when the button is.
@available(macOS 26.0, *)
private struct GateSliderGlass: View {
    private static let track = CGFloat(AudioSettings.levelRange.upperBound - AudioSettings.off) * GateSlider.step + GlassSliderTrack.thumb.width
    /// From the track to the ends of the glass.
    private static let inset: CGFloat = 12

    @ObservedObject var model: SidebarModel
    @ObservedObject var draft: SettingsDraft
    @ObservedObject var slider: GateSlider
    /// The sound's field, from the top left of the game.
    let field: CGRect

    /// From the left end of the track to the thumb's center.
    private func thumb(at place: Double) -> CGFloat {
        GlassSliderTrack.thumb.width / 2 + CGFloat(place - AudioSettings.off) * GateSlider.step
    }

    private var button: CGRect {
        CGRect(origin: CGPoint(x: field.minX + SidebarLayout.buttonMargin, y: field.minY + SidebarLayout.buttonMargin), size: GateButton.size)
    }

    /// All of it. The window's left edge can move it away from the pointer.
    private func frame(for hold: GateSlider.Hold) -> CGRect {
        CGRect(x: max(hold.start - thumb(at: hold.move.start) - Self.inset, SidebarLayout.margin), y: button.minY,
               width: Self.track + 2 * Self.inset, height: button.height)
    }

    var body: some View {
        Animated(slider.isHeld ? 1.0 : 0) { grown in
            let frame = slider.hold.map(frame), part = min(max(grown, 0), 1)
            // On its way out of the button.
            let glass = frame.map {
                Drop(frame: button, radius: button.height / 2).mixed(with: Drop(frame: $0, radius: $0.height / 2), by: grown)
            } ?? .none
            ZStack(alignment: .topLeading) {
                Color.clear
                BlurFollower(model: model, place: \.gateGlass, glass: .init(drop: glass, blur: part)).frame(width: 0, height: 0)
                if frame != nil {
                    GlassShadow(shape: Capsule(), radius: 12, opacity: 0.35 * part)
                        .frame(width: glass.frame.width, height: glass.frame.height)
                        .offset(x: glass.frame.minX, y: glass.frame.minY)
                }
                DropGlass(drops: [glass], isClear: false, joins: 0.01,
                          area: CGRect(x: 0, y: 0, width: field.maxX + 20, height: button.maxY + 20).integral)
                    .opacity(Flow.ease(part, 0, 0.35))
                if let frame {
                    content(frame, on: glass.frame, part)
                        .frame(width: glass.frame.width, height: glass.frame.height, alignment: .topLeading)
                        .clipShape(Capsule())
                        .offset(x: glass.frame.minX, y: glass.frame.minY)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: model.expanded) { if !model.expanded { slider.release() } }
    }

    /// It stays in its place, and the growing glass uncovers it.
    private func content(_ frame: CGRect, on glass: CGRect, _ part: Double) -> some View {
        ZStack(alignment: .topLeading) {
            // As on the button.
            Color.white.opacity(0.14 * (1 - part))
            GateNumber(audio: draft.audio)
                .opacity(1 - Flow.ease(part, 0, 0.4))
                .offset(x: button.minX - glass.minX, y: button.minY - glass.minY)
            GlassSliderTrack(marks: [], thumb: thumb(at: slider.place(in: draft.audio)), lift: part, stretch: 0, presence: 1)
                .frame(width: Self.track, height: button.height)
                .opacity(Flow.ease(part, 0.25, 0.8))
                .offset(x: frame.minX + Self.inset - glass.minX, y: frame.minY - glass.minY)
        }
    }
}

/// A round button on a field that turns something on and off. It is white with a blue icon while it is on. While it is
/// off, there is a line through the icon.
@available(macOS 26.0, *)
private struct FieldSwitch: View {
    let model: SidebarModel
    let effect: MicrophoneEffect
    @Binding var isOn: Bool
    @State private var press = LiquidPress()

    var body: some View {
        Button { isOn.toggle() } label: {
            MicrophoneEffectSymbol(effect: effect)
                .font(.system(size: GlassIconStyle.size, weight: .semibold))
                .modifier(Slash(part: isOn ? 0 : 1))
                .frame(width: SidebarLayout.buttonSize, height: SidebarLayout.buttonSize)
                .contentShape(Circle())
        }
        .buttonStyle(LiquidPressReader(mouse: model.mouse, press: $press))
        .foregroundStyle(isOn ? Color.blue : .white)
        .modifier(PointerLight(shape: Circle(), isShade: isOn))
        .background { Circle().fill(.white.opacity(isOn ? 0.96 : 0.14)) }
        .animation(.easeOut(duration: 0.2), value: isOn)
        .modifier(PressLight(press: press, shape: Circle()))
        .modifier(PressStretch(press: press))
        .help("\(effect.title): \(isOn ? "on" : "off")\n\(effect.help)")
        .accessibilityLabel(effect.title)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

private extension AudioSettings {
    /// For the sound's button.
    var summary: String {
        let effects = MicrophoneEffect.allCases.map { effect in
            let isOn = self[keyPath: effect.setting]
            let level = effect == .noiseGate && isOn ? ", \(Self.text(gateLevel))" : ""
            return "\(effect.title): \(isOn ? "on" : "off")\(level)"
        }
        let fixed = automaticGain ? [] : ["Gain: \(Self.text(gain, isChange: true))"]
        return (["Game volume: \(Self.text(volume, isChange: true))"] + effects + fixed)
            .joined(separator: "\n")
    }
}

/// Two fingers that swipe to the right on the trackpad. The sidebar goes with them.
@MainActor
private final class SidebarSwipe: ObservableObject {
    enum Part {
        /// The event is not for the sidebar, or it scrolls the settings.
        case none
        case middle
        case end(closes: Bool)
    }

    private enum Gesture {
        case other
        /// The fingers have not gone far enough to tell. Its events wait.
        case new([NSEvent])
        /// Also while the scrolling that it leaves behind goes on.
        case swipe
    }

    /// How far the sidebar is from its place.
    @Published var distance: CGFloat = 0
    private var gesture = Gesture.other
    private var travel = CGSize.zero
    private var speed: CGFloat = 0
    private var time = 0.0

    /// WINDOW has the open sidebar, which is WIDTH wide, or is nil.
    func follow(_ event: NSEvent, in window: NSWindow?, width: CGFloat) -> Part {
        // A mouse wheel has no phases.
        guard event.phase != [] || event.momentumPhase != [] else { return .none }
        if event.phase.contains(.mayBegin) { gesture = .other }
        if event.phase.contains(.began) {
            gesture = window != nil && event.window === window ? .new([]) : .other
            (travel, speed, time) = (.zero, 0, event.timestamp)
        }
        let hasEnded = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        var moves = [event]
        switch gesture {
        case .other:
            return .none
        case .new(let waiting):
            travel.width += event.scrollingDeltaX
            travel.height += event.scrollingDeltaY
            guard hasEnded || max(abs(travel.width), abs(travel.height)) >= 4 else {
                gesture = .new(waiting + [event])
                return .middle
            }
            guard abs(travel.width) > abs(travel.height) else {
                gesture = .other
                waiting.forEach { $0.window?.sendEvent($0) }
                return .none
            }
            gesture = .swipe
            moves = waiting + moves
        case .swipe:
            break
        }
        guard window != nil, event.phase != [] else { return .middle }
        for event in moves { move(with: event, to: width) }
        guard hasEnded else { return .middle }
        // It closes if it would come far enough by itself.
        return .end(closes: event.phase.contains(.ended) && distance + 0.2 * speed > 0.4 * width)
    }

    private func move(with event: NSEvent, to end: CGFloat) {
        // To where the fingers go, whichever way the Mac scrolls.
        let step = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        let interval = event.timestamp - time
        if interval > 0.1 { speed = 0 }
        guard step != 0 else { return }
        if interval > 0 { speed = 0.4 * speed + 0.6 * step / interval }
        time = event.timestamp
        distance = min(max(distance + step, 0), end)
    }
}

private struct SwipeOffset: ViewModifier {
    @ObservedObject var swipe: SidebarSwipe

    func body(content: Content) -> some View { content.offset(x: swipe.distance) }
}

/// The wave that the dots' drop sends through the game when it comes, as with the camera of iPhone Duo (ADR-0053).
private final class Ripple: ObservableObject {
    /// Of the glass.
    static let growDuration = 0.56
    private static let start = 0.12, duration = 0.64
    static let end = start + duration
    /// How far the wave can be seen from the drop's center, in the drop's radius.
    static let reach: CGFloat = 5.5

    /// For the shader at TIME.
    static func arguments(_ layout: CornerDrops.Layout, from origin: CGPoint, time: Double) -> [Shader.Argument] {
        let radius = layout.dotsWidth / 2, part = Flow.part(time, start, end)
        // Fast at first, as in water.
        func out(_ time: Double) -> CGFloat {
            let left = 1 - Flow.part(time, start, end)
            return radius * (0.9 + 3 * (1 - pow(left, 1.4)))
        }
        return [.float2(layout.center.x - origin.x, layout.center.y - origin.y), .float(out(time)),
                .float(radius), .float(radius * (0.42 + 0.5 * part)), .float(Flow.ease(part, 0, 0.12) * pow(1 - part, 1.3))]
    }

    /// The game around the buttons, from the top left of the sidebar's view.
    struct Picture {
        let image: CGImage
        let frame: CGRect
    }

    @Published var picture: Picture?
}

@available(macOS 26.0, *)
private struct RippleView: View {
    /// Nil in a build without Metal's compiler: there is then no ripple.
    static let function = GlassShader.function("glass_ripple")

    @ObservedObject var ripple: Ripple
    let layout: CornerDrops.Layout
    @State private var time = 0.0

    var body: some View {
        Wave(picture: ripple.picture, layout: layout, time: time)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                withAnimation(.linear(duration: Ripple.end)) { time = Ripple.end }
            }
    }

    /// It is there before the first picture, so that the picture joins a wave under way.
    private struct Wave: View, Animatable {
        let picture: Ripple.Picture?
        let layout: CornerDrops.Layout
        var time: Double

        var animatableData: Double {
            get { time }
            set { time = newValue }
        }

        var body: some View {
            ZStack(alignment: .topLeading) {
                Color.clear
                if let picture, let function = RippleView.function, time > 0, time < Ripple.end {
                    let frame = picture.frame
                    Image(decorative: picture.image, scale: 1)
                        .resizable()
                        .frame(width: frame.width, height: frame.height)
                        .layerEffect(Shader(function: function, arguments: [
                            .float2(frame.size),
                        ] + Ripple.arguments(layout, from: frame.origin, time: time)), maxSampleOffset: CGSize(width: layout.width, height: layout.width))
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
        .buttonBorderShape(.capsule)
        .environment(\.usesGlassControls, true)
        .environment(\.capacityControl) { draft in
            AnyView(CapacityRow(model: model, draft: draft))
        }
        .environment(\.memoryControl) { AnyView(MemoryRow(model: model, draft: $0)) }
        .environment(\.countControl) { AnyView(GlassStepper(counter: $0)) }
        .environment(\.choiceControl) { AnyView(ListField(model: model, picker: $0)) }
        .overlayPreferenceValue(ListFields.self) { fields in
            GeometryReader { geometry in
                ForEach(fields) {
                    FieldList(model: model, picker: $0.picker, size: geometry.size, control: geometry[$0.bounds])
                }
            }
        }
        .onChange(of: draft.newDisk == nil) { _, isNil in if isNil { model.takesKeyboard() } }
        .onChange(of: draft.configuration) { model.saveSoon() }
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
            HeaderButtons(model: model, draft: draft)
        }
        .padding([.top, .horizontal], SidebarLayout.buttonMargin)
        .padding(.bottom, SidebarLayout.headerInset)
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
    /// The space above and below what the row shows, which stays sharp until the header reaches it.
    var inset: CGFloat = 0
    @Environment(\.headerHeight) private var headerHeight

    func body(content: Content) -> some View {
        content.visualEffect { [headerHeight, inset] effect, geometry in
            let row = geometry.frame(in: .settings).insetBy(dx: 0, dy: inset)
            let covered = headerHeight - row.minY
            return effect.blur(radius: 9 * min(max(covered / max(row.height, 1), 0), 1))
        }
    }
}

/// A light shape behind rows. It is clear under the header, where its edge would cut through the title.
private struct RowFill<Outline: Shape>: View {
    let color: Color
    let outline: Outline
    @Environment(\.headerHeight) private var headerHeight

    var body: some View {
        GeometryReader { geometry in
            let header = headerHeight - geometry.frame(in: .settings).minY
            let height = max(geometry.size.height, 1)
            outline.fill(LinearGradient(
                colors: [color.opacity(0), color],
                startPoint: UnitPoint(x: 0.5, y: (header - SidebarLayout.headerInset) / height),
                endPoint: UnitPoint(x: 0.5, y: (header + SidebarLayout.headerInset) / height)))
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
                            .modifier(BlurUnderBars(inset: SidebarLayout.textInset))
                            .modifier(HoverLight(isFirst: row.id == rows.first?.id, isLast: row.id == rows.last?.id))
                        if row.id != rows.last?.id { Separator().padding(.horizontal, SidebarLayout.rowInset) }
                    }
                }
            }
            .background {
                RowFill(color: SidebarLayout.fieldFill, outline: .rect(cornerRadius: SidebarLayout.cardCornerRadius))
            }
        }
    }
}

private struct Separator: View {
    var body: some View {
        RowFill(color: .white.opacity(0.12), outline: Rectangle()).frame(height: 1).accessibilityHidden(true)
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
            .background {
                RowFill(color: .white.opacity(0.1), outline: row).opacity(isHovered && isEnabled ? 1 : 0)
            }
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
                   segment: Self.segment, thumb: lens, lift: pressed == nil ? 0 : 1, stretch: stretch)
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

/// A track with symbols and a drop of glass that grows under the press, at one moment.
@available(macOS 26.0, *)
private struct GlassTrack: View, Animatable {
    struct Cell {
        let symbol: String
        var isAvailable = true
    }

    static let height: CGFloat = 28
    /// The glass comes quickly and leaves slowly.
    static let lift = Animation.spring(response: 0.27, dampingFraction: 0.625)
    static let settle = Animation.spring(response: 0.5, dampingFraction: 0.7)

    let cells: [Cell]
    let segment: CGFloat
    /// The center of the glass.
    var thumb: CGFloat
    /// 1 is a lens, 0 is no glass.
    var lift: CGFloat
    var stretch: CGFloat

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
        let lens = CGSize(width: (segment + 6) * max(lift, 0), height: (Self.height + 8) * max(lift, 0))
        return CGSize(width: lens.width * (1 + stretch), height: lens.height * (1 - stretch * 0.55))
    }

    /// How much of a lens the glass is.
    private var strength: CGFloat { min(max(lift * 4, 0), 1) }

    var body: some View {
        ZStack {
            Capsule().fill(.white.opacity(0.13))
            Rectangle().fill(.white.opacity(0.2 * (1 - strength))).frame(width: 1, height: 16)
            row.foregroundStyle(.white)
        }
        .frame(width: segment * CGFloat(cells.count), height: Self.height)
        .padding(Self.room)
        .modifier(GlassLens(center: CGPoint(x: thumb + Self.room, y: Self.height / 2 + Self.room), size: size,
                            strength: strength))
        .padding(-Self.room)
    }

    private var row: some View {
        HStack(spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                Image(systemName: cell.symbol).fontWeight(.semibold)
                .opacity(cell.isAvailable ? 1 : 0.3)
                .frame(width: segment, height: Self.height)
            }
        }
        .font(.system(size: 13, weight: .medium))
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
            TypedNumber(model: model, field: .capacity, title: "Maximum data capacity", value: value, unit: "GiB",
                        name: value == draft.shownDisk?.maximumCapacityGiB ? "Max" : nil,
                        isEditable: draft.shownDisk != nil && draft.comingDisk == nil)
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
        .modifier(Expiration(message: $draft.shownCapacityCorrection))
    }
}

/// Takes a message away when there was time to read it.
private struct Expiration: ViewModifier {
    @Binding var message: String?

    func body(content: Content) -> some View {
        content.task(id: message) {
            guard message != nil, (try? await Task.sleep(for: .seconds(6))) != nil else { return }
            message = nil
        }
    }
}

/// The guest's memory. The slider stops only at its marks, and the last one is all of the Mac's memory.
@available(macOS 26.0, *)
private struct MemoryRow: View {
    @ObservedObject var model: SidebarModel
    @ObservedObject var draft: SettingsDraft
    /// While the slider is held. The draft is saved as soon as it changes.
    @State private var dragged: Int?

    private var host: HostResources { draft.snapshot.host }
    private var value: Int { dragged ?? draft.configuration.memoryGiB }

    var body: some View {
        // A Mac with 8 GB has no choice.
        let isEditable = host.memoryMarks.count > 1
        SliderRow(title: "Guest memory", warning: dragged == nil ? draft.memoryCorrection : nil) {
            TypedNumber(model: model, field: .memory, title: "Guest memory", value: value, unit: "GB",
                        isEditable: isEditable)
        } slider: {
            if isEditable {
                GlassSlider(title: "Guest memory", unit: "GB", value: Binding { value } set: { dragged = $0 },
                            scale: MarkedScale(marks: host.memoryMarks, stopsBetweenMarks: false)) {
                    withAnimation(GlassTrack.settle) {
                        draft.chooseMemory(value)
                        dragged = nil
                    }
                }
            }
        }
        .modifier(Expiration(message: $draft.memoryCorrection))
    }
}

/// A title and a number over a slider. A warning takes the title's place as in water, so that nothing moves.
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
                        WarningLabel(warning).changesInWater(true)
                    } else {
                        Text(title).changesInWater(true)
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

/// A slider's number. A click turns it into a text field.
@available(macOS 26.0, *)
private struct TypedNumber: View {
    @ObservedObject var model: SidebarModel
    let field: SidebarModel.NumberField
    let title: String
    let value: Int
    let unit: String
    /// Shown in place of the number.
    var name: String?
    let isEditable: Bool
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    private var isTyping: Bool { model.typing?.field == field }

    private func type() {
        if isEditable, !isTyping { model.typing = (field, String(value)) }
    }

    var body: some View {
        HStack(spacing: 4) {
            if isTyping {
                // Without a prompt, the field shows its title while it goes, because it is empty then.
                TextField(title, text: Binding { isTyping ? model.typing?.text ?? "" : "" } set: {
                    // SwiftUI also sets the text while it takes the field away.
                    if isTyping { model.typing?.text = $0 }
                }, prompt: Text(verbatim: ""))
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .fixedSize()
                    .frame(minWidth: 30, alignment: .trailing)
                    .focused($isFocused)
                    .onAppear { isFocused = true }
                    .onSubmit { model.finishTyping() }
                    .onExitCommand { model.typing = nil }
                    .onChange(of: isFocused) { if !isFocused, isTyping { model.finishTyping() } }
                    // Other keys never reach the field.
                    .onKeyPress(phases: [.down, .repeat]) { press in
                        guard press.modifiers.isDisjoint(with: [.command, .control]) else { return .ignored }
                        let isText = press.characters.contains {
                            $0.isLetter || $0.isPunctuation || $0.isSymbol || $0 == " "
                        }
                        return isText ? .handled : .ignored
                    }
                    // For what is pasted. Not in the binding: the field would go on showing it.
                    .onChange(of: model.typing?.text) { _, typed in
                        guard isTyping, let typed else { return }
                        let digits = String(typed.filter(\.isWholeNumber).prefix(6))
                        if digits != typed { model.typing?.text = digits }
                    }
                Text(unit)
            } else {
                ZStack(alignment: .trailing) {
                    if let name {
                        Text(name).transition(.blurReplace)
                    } else {
                        Counter(value: value, unit: unit).transition(.blurReplace)
                    }
                }
                .animation(.smooth(duration: 0.2), value: name)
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
        .onTapGesture(perform: type)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.15), value: isHovered)
        .animation(.smooth(duration: 0.2), value: isTyping)
        .help(isEditable ? "Click to type a number." : "")
        .accessibilityAddTraits(isEditable && !isTyping ? .isButton : [])
        .accessibilityLabel(title)
        .accessibilityAction { type() }
    }
}

/// Sizes on a track with its marks at equal distances. Between two marks they change evenly, or not at all.
private struct MarkedScale {
    /// Ascending, at least two.
    let marks: [Int]
    var stopsBetweenMarks = true

    private func clamp(_ value: Int) -> Int { min(max(value, marks[0]), marks[marks.count - 1]) }

    /// 0 at the first mark, 1 at the last one.
    func part(of value: Int) -> CGFloat {
        let value = clamp(value)
        let next = max(marks.firstIndex { $0 >= value } ?? 1, 1)
        let (from, to) = (marks[next - 1], marks[next])
        return (CGFloat(next - 1) + CGFloat(value - from) / CGFloat(to - from)) / CGFloat(marks.count - 1)
    }

    /// 1 GiB up to 32 GiB, 4 GiB from 64 GiB, 16 GiB from 256 GiB.
    func step(at value: Int) -> Int { max(1, 1 << (Int(log2(Double(max(value, 1)))) - 4)) }

    func value(at part: CGFloat) -> Int {
        let place = min(max(part, 0), 1) * CGFloat(marks.count - 1)
        guard stopsBetweenMarks else { return marks[Int(place.rounded())] }
        let index = min(Int(place), marks.count - 2)
        let (from, to) = (marks[index], marks[index + 1])
        let exact = CGFloat(from) + (place - CGFloat(index)) * CGFloat(to - from)
        let step = step(at: Int(exact))
        return min(max(Int((exact / CGFloat(step)).rounded()) * step, from), to)
    }

    /// The next step from VALUE, up or down.
    func next(from value: Int, up: Bool) -> Int {
        guard stopsBetweenMarks else {
            return (up ? marks.first { $0 > value } : marks.last { $0 < value }) ?? clamp(value)
        }
        let step = step(at: up ? value : value - 1)
        return clamp(up ? (value / step + 1) * step : (value - 1) / step * step)
    }
}

/// A slider like the one in iOS, with marks. Its thumb grows out of the end of the bar under the pointer.
/// Held, it is a lens over the track.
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
    @State private var isHovered = false
    /// How much of the thumb has grown out of the bar.
    @State private var presence: CGFloat = 0
    @GestureState private var isDragging = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @Environment(\.isEnabled) private var isEnabled

    private var showsThumb: Bool { isEnabled && isHovered || held != nil }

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
                         lift: isLifted ? 1 : 0, stretch: stretch, presence: presence)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onChange(of: showsThumb) {
            withAnimation(reducesMotion ? nil : .spring(response: 0.3, dampingFraction: showsThumb ? 0.7 : 0.9)) {
                presence = showsThumb ? 1 : 0
            }
        }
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
    /// That of macOS 26 in a slider with a bar as high as this one.
    static let thumb = CGSize(width: 20, height: 16)
    /// The height of the bar.
    private static let bar: CGFloat = 6
    private static let room: CGFloat = 16

    /// Where the marks are.
    let marks: [CGFloat]
    /// The center of the thumb.
    var thumb: CGFloat
    /// 0 is a solid thumb, 1 is a lens.
    var lift: CGFloat
    var stretch: CGFloat
    /// 0 is no thumb: it is as large as the round end of the bar, and inside it.
    var presence: CGFloat

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(AnimatablePair(thumb, presence), AnimatablePair(lift, stretch)) }
        set {
            (thumb, presence) = (newValue.first.first, newValue.first.second)
            (lift, stretch) = (newValue.second.first, newValue.second.second)
        }
    }

    /// Without a thumb, the bar fills the track at the last mark.
    private var barWidth: CGFloat {
        let rest = Self.thumb.width / 2 - Self.bar / 2
        let reach = min(max(1 - ((marks.last ?? 0) - thumb) / rest, 0), 1)
        return max(thumb + Self.bar / 2 + rest * reach * (1 - min(max(presence, 0), 1)), Self.bar)
    }

    var body: some View {
        let strength = min(max(lift, 0), 1)
        let grown = max(presence, 0)
        // Held, it is larger in the same shape.
        let size = CGSize(width: (Self.bar + (Self.thumb.width - Self.bar) * grown + 15 * lift) * (1 + stretch),
                          height: (Self.bar + (Self.thumb.height - Self.bar) * grown + 12 * lift)
                              * (1 - stretch * 0.55))
        // An overlay, because a thumb that springs past the end must not make the track wider: the end
        // would move with it, without end.
        Color.clear.frame(height: Self.height).overlay(alignment: .leading) {
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.18)).frame(height: Self.bar)
                Capsule().fill(.white).frame(width: barWidth, height: Self.bar)
                ForEach(marks, id: \.self) { mark in
                    Capsule()
                        .fill(.white.opacity(mark <= thumb + 0.5 ? 0.9 : 0.4))
                        .frame(width: 2, height: 5)
                        .position(x: mark, y: Self.height / 2 + 10)
                }
                Capsule()
                    .fill(.white.opacity(1 - strength))
                    .shadow(color: .black.opacity(0.25 * (1 - strength) * min(grown, 1)), radius: 3, y: 1)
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
            .background(SidebarLayout.fieldFill, in: Capsule())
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
    /// From the sidebar's edge.
    private static let margin: CGFloat = 3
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
        min(32, (size.height - 2 * Self.margin - 2 * Self.inset - gap) / rowCount)
    }

    private var frame: CGRect {
        let height = rowHeight * rowCount + gap + 2 * Self.inset
        // As wide as the field, but with room for the details, the buttons and the place to add a choice.
        let hasDetails = picker.choices.contains { $0.detail != nil }
        let width = min((hasDetails ? max(control.width + 60, 200) : max(control.width, 146)) + (removes ? 26 : 0),
                        size.width - 2 * SidebarLayout.cardInset)
        let top = control.midY - Self.inset - (CGFloat(current) + 0.5) * rowHeight
        return CGRect(x: max(control.maxX - width, SidebarLayout.cardInset),
                      y: max(min(top, size.height - Self.margin - height), Self.margin),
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
    /// As in macOS, there is much room around it.
    static let size: CGFloat = 12.5

    func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .font(.system(size: Self.size, weight: .semibold))
            .offset(offset)
            .frame(width: SidebarLayout.buttonSize, height: SidebarLayout.buttonSize)
            .contentShape(Circle())
            .accessibilityLabel { _ in configuration.title }
    }
}

/// Reset and the pictures, in the sidebar's upper left corner.
@available(macOS 26.0, *)
private struct HeaderButtons: View {
    let model: SidebarModel
    @ObservedObject var draft: SettingsDraft
    @State private var resets = 0
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: SidebarLayout.buttonMargin) {
            Button("Reset", systemImage: "arrow.counterclockwise") {
                resets += 1
                withAnimation(reducesMotion ? nil : GlassTrack.settle) { draft.restoreDefaults(.withoutSound) }
                Task { await model.save(withCapacity: true) }
            }
            // The arrow turns once, because the changes can be out of sight.
            .symbolEffect(.rotate.counterClockwise, options: .speed(2.5), value: resets)
            .disabled(draft.showsDefaults(.withoutSound))
            .help("Reset to this Mac’s recommended settings.")
            // An app of its own (ADR-0062).
            Button("Pictures", systemImage: "photo", action: model.openPictures)
                .help("Open your screenshots in VRChat Pictures.")
            Spacer()
        }
        .labelStyle(GlassIconStyle())
        .buttonStyle(CornerButtonStyle(mouse: model.mouse, tone: model.tone))
    }
}

/// A round button on the sidebar. Under a press it is a drop of glass, not a plain circle with light in it.
@available(macOS 26.0, *)
private struct CornerButtonStyle: ButtonStyle {
    let mouse: MousePress
    let tone: PanelTone

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration: configuration, mouse: mouse, tone: tone)
    }

    private struct Button: View {
        let configuration: Configuration
        let mouse: MousePress
        @ObservedObject var tone: PanelTone
        @State private var press = LiquidPress()
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reducesMotion

        var body: some View {
            LiquidPressReader(mouse: mouse, press: $press).makeBody(configuration: configuration)
                .opacity(isEnabled ? 1 : 0.4)
                .background(SidebarLayout.fieldFill, in: Circle())
                .modifier(PressDrop(lift: press.isPressed ? 1 : 0))
                .animation(reducesMotion ? nil : press.isPressed ? GlassTrack.lift : GlassTrack.settle,
                           value: press.isPressed)
                .modifier(PointerLight(shape: Circle(), strength: tone.light, isOn: isEnabled && !press.isPressed))
                .modifier(PressStretch(press: press))
        }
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

    func body(content: Content) -> some View {
        content
            .background { shape.fill(tone.raised.opacity(0.8)).opacity(opacity) }
            .background {
                // It blurs what it covers. A dark one would make the color dull over a bright game.
                shape.fill(.ultraThinMaterial).environment(\.colorScheme, .light).opacity(opacity)
            }
            .overlay { GlassEdge(shape: shape).opacity(opacity) }
            .background {
                GlassShadow(shape: shape, radius: shadow, opacity: shadowOpacity * (1 - 0.5 * tone.luminance))
            }
    }
}

/// Light in a button. It is brightest under the pointer and moves with it.
private struct PointerLight<Outline: Shape>: ViewModifier {
    let shape: Outline
    /// Whether it is a soft shade, because nothing can be brighter than the light glass under it.
    var isShade = false
    var strength: CGFloat = 1
    var isOn = true
    @State private var pointer: CGPoint?
    /// Where the light goes out.
    @State private var last = CGPoint.zero

    func body(content: Content) -> some View {
        let isLit = isOn && pointer != nil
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

/// Turns a round button into a drop of glass, which bends what is on it.
@available(macOS 26.0, *)
private struct PressDrop: ViewModifier, Animatable {
    /// Around the button, for the drop.
    private static let room: CGFloat = 12
    /// 0 is no glass.
    var lift: CGFloat

    var animatableData: CGFloat {
        get { lift }
        set { lift = newValue }
    }

    func body(content: Content) -> some View {
        let center = SidebarLayout.buttonSize / 2 + Self.room
        let diameter = SidebarLayout.buttonSize + 2 * lift
        content
            .padding(Self.room)
            // The rim of a stronger lens of this size would smear the icon.
            .modifier(GlassLens(center: CGPoint(x: center, y: center),
                                size: CGSize(width: diameter, height: diameter), strength: 0.7 * min(max(lift, 0), 1)))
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

/// The title bar's end, over the corner of the game view, where the title bar would take the clicks
/// to drag the window. The glass under it gets them instead.
@available(macOS 26.0, *)
private final class TitlebarPassage: NSView {
    private let overlay: SidebarOverlay

    /// While a field is open. The rest of the title bar drags the window.
    var coveredWidth: CGFloat? {
        didSet { setFrameSize(NSSize(width: coveredWidth ?? SidebarLayout.barWidth + 2 * SidebarLayout.margin, height: frame.height)) }
    }

    init(to overlay: SidebarOverlay) {
        self.overlay = overlay
        super.init(frame: NSRect(x: 0, y: 0, width: SidebarLayout.barWidth + 2 * SidebarLayout.margin,
                                 height: SidebarLayout.windowCornerRadius * 2))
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
        /// The buttons leave the keyboard to the game.
        override var acceptsFirstResponder: Bool { model.expanded && super.acceptsFirstResponder }

        private var model: SidebarModel { rootView.model }
        /// Whether the press under way ends a double-click on the button that opened a field, which it would close.
        private var endsDoubleClick = false

        override func mouseDown(with event: NSEvent) {
            // A click in the text field goes to that instead.
            model.finishTyping()
            endsDoubleClick = (superview as? SidebarOverlay)?.endsDoubleClick(event) == true
            guard !endsDoubleClick else { return }
            model.mouse.down(at: convert(event.locationInWindow, from: nil))
            model.followBar(model.mouse.drag, in: bounds)
            super.mouseDown(with: event)
        }

        override func mouseDragged(with event: NSEvent) {
            guard !endsDoubleClick else { return }
            model.mouse.dragged(to: convert(event.locationInWindow, from: nil))
            model.followBar(model.mouse.drag, in: bounds)
            super.mouseDragged(with: event)
        }

        override func mouseUp(with event: NSEvent) {
            guard !endsDoubleClick else { return endsDoubleClick = false }
            model.mouse.dragged(to: convert(event.locationInWindow, from: nil))
            model.followBar(model.mouse.drag, in: bounds)
            model.endBarHold()
            model.mouse.up()
            super.mouseUp(with: event)
        }

        override func scrollWheel(with event: NSEvent) {
            if model.expanded, model.presented == .sound { model.scrollGate(event) } else { super.scrollWheel(with: event) }
        }
    }

    /// Gets the pointer's way without being in the way of the events.
    private final class PointerFollower: NSResponder {
        weak var overlay: SidebarOverlay?
        override func mouseEntered(with event: NSEvent) { overlay?.followPointer(at: event.locationInWindow) }
        override func mouseMoved(with event: NSEvent) { overlay?.followPointer(at: event.locationInWindow) }
        override func mouseExited(with event: NSEvent) { overlay?.followPointer(at: nil) }
    }

    private let model: SidebarModel
    private let follower = PointerFollower()
    /// The system's uptime when the sidebar opened.
    var openedAt = -TimeInterval.infinity

    init(model: SidebarModel) {
        self.model = model
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        autoresizingMask = [.width, .height]
        let content = Content(rootView: SidebarView(model: model))
        // The window sets the content's size, not the other way around.
        content.sizingOptions = []
        // The sidebar covers the title bar's place. With that as a safe area, the settings would get an inset
        // that changes while the glass grows, and be left scrolled by a few points.
        content.safeAreaRegions = []
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        follower.overlay = self
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: follower))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Settings")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let place = convert(point, from: superview)
        let bar = model.hasBar ? SidebarLayout.barFrame(in: bounds) : model.showsButton ? SidebarLayout.dotsFrame(in: bounds) : .zero
        let field = model.expanded ? model.presented.map { SidebarLayout.frame(in: bounds, needs: model.needs(of: $0)) } : nil
        let isOnGlass = bar.contains(place) || field?.contains(place) == true
        return isOnGlass ? super.hitTest(point) : nil
    }

    /// PLACE is in the window.
    func followPointer(at place: NSPoint?) {
        let point = place.map { convert($0, from: nil) }.map { CGPoint(x: $0.x, y: bounds.height - $0.y) }
        model.followPointer(point, in: bounds)
    }

    private func endsDoubleClick(_ event: NSEvent) -> Bool {
        event.clickCount > 1 && event.timestamp < openedAt + NSEvent.doubleClickInterval
            && SidebarLayout.barFrame(in: bounds).contains(convert(event.locationInWindow, from: nil))
    }

    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { model.escape() }
    /// There is no button that closes the sidebar.
    override func accessibilityPerformCancel() -> Bool {
        model.escape()
        return true
    }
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
