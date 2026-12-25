// SPDX-License-Identifier: MIT
//
// The glass in the corner of the game window, which moves like water (ADR-0053). The sound's button is a drop that
// comes off the Settings button. When it is pressed, the microphone's drop comes off it and runs into the
// Settings button, and the sliders run down from both. AppKit's glass container joins pieces that are close.
#if compiler(>=6.2)
import AppKit
import SwiftUI

/// Hands CONTENT its value on the way from the old one to the new one. Values that change with different
/// animations need a view each.
struct Animated<Value: VectorArithmetic & Sendable, Content: View>: View, @MainActor Animatable {
    var value: Value
    @ViewBuilder let content: (Value) -> Content

    init(_ value: Value, @ViewBuilder content: @escaping (Value) -> Content) {
        self.value = value
        self.content = content
    }

    var animatableData: Value {
        get { value }
        set { value = newValue }
    }

    var body: some View { content(value) }
}

/// A piece of glass, from the top left of the game. Without a size it is not there.
struct Drop: Equatable {
    static let none = Drop(frame: .zero, radius: 0)

    var frame: CGRect
    var radius: CGFloat
    /// Clear glass, which shows more of the game.
    var isClear = false

    init(frame: CGRect, radius: CGFloat) {
        (self.frame, self.radius) = (frame, radius)
    }

    /// Round, or a capsule.
    init(center: CGPoint, width: CGFloat, height: CGFloat) {
        frame = CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
        radius = min(width, height) / 2
    }

    func mixed(with other: Drop, by part: CGFloat) -> Drop {
        func mix(_ old: CGFloat, _ new: CGFloat) -> CGFloat { old + (new - old) * part }
        return Drop(frame: CGRect(x: mix(frame.minX, other.frame.minX), y: mix(frame.minY, other.frame.minY),
                                  width: max(0, mix(frame.width, other.frame.width)),
                                  height: max(0, mix(frame.height, other.frame.height))),
                    radius: max(0, mix(radius, other.radius)))
    }

    func scaled(by scale: CGSize, offset: CGSize) -> Drop {
        let width = frame.width * scale.width, height = frame.height * scale.height
        return Drop(frame: CGRect(x: frame.midX + offset.width - width / 2, y: frame.midY + offset.height - height / 2,
                                  width: width, height: height),
                    radius: min(radius * min(scale.width, scale.height), min(width, height) / 2))
    }
}

/// How the pieces move. Everything goes from 0 to 1, and back the same way.
enum Flow {
    /// How much of the time from START to END is over at TIME.
    static func part(_ time: Double, _ start: Double, _ end: Double) -> Double {
        min(max((time - start) / (end - start), 0), 1)
    }

    static func ease(_ time: Double, _ start: Double, _ end: Double) -> Double {
        let part = part(time, start, end)
        return part * part * (3 - 2 * part)
    }

    /// Up and down again.
    static func swell(_ time: Double, _ start: Double, _ end: Double) -> Double {
        let wave = sin(.pi * part(time, start, end))
        return wave * wave
    }

    /// When a drop's neck breaks.
    static let breaks = 0.6

    /// A drop on its way out of another: the neck holds it back, and without it the drop goes too far and swings.
    static func tear(_ time: Double) -> Double {
        let before = 0.94
        guard time > breaks else { return before * pow(max(time, 0) / breaks, 1.7) }
        let rest = 1 - breaks, after = min(time - breaks, rest), left = 1 - pow(after / rest, 2)
        return 1 + left * exp(-7 * after) * (0.19 * sin(13 * after) - (1 - before) * cos(13 * after))
    }

    /// The swing of its shape after that.
    static func wobble(_ time: Double, from start: Double, to end: Double) -> Double {
        let part = part(time, start, end)
        return part <= 0 ? 0 : (1 - part) * exp(-2.2 * part) * sin(3.2 * .pi * part)
    }

    /// Fast at first, and a little too far.
    static func drip(_ part: Double) -> Double {
        let rest = part - 1
        return 1 + 1.9 * rest * rest * rest + 0.9 * rest * rest
    }
}

/// All glass in the corner at one moment.
struct CornerDrops {
    struct Layout {
        /// The Settings button's, from the top left of the game.
        let center: CGPoint
        let buttonSize: CGFloat
        let gap: CGFloat
        /// The open sidebar.
        let sidebar: Drop
        let sliderSize: CGSize
    }

    /// Pieces that are half as far from each other join. More than the gap, so that a neck lasts, but not by so much
    /// that pieces at rest change their shapes.
    static let reach: CGFloat = 12

    let layout: Layout
    /// The Settings button has its size.
    let grown: Double
    /// The sound's drop has come off it.
    let split: Double
    /// The sound's controls are out.
    let opened: Double
    /// The Settings button is the sidebar.
    let expanded: Double

    private var radius: CGFloat { layout.buttonSize / 2 }
    private var step: CGFloat { layout.buttonSize + layout.gap }

    // MARK: The buttons

    var settings: Drop {
        // It is larger while it has the sound's water, and swells when the microphone's drop runs into it.
        let size = layout.buttonSize * grown * (1 + 0.1 * (1 - Flow.ease(split, 0.15, 0.7)) * (1 - expanded))
            + 2.6 * Flow.wobble(opened, from: Self.docked - 0.04, to: 1)
        let push = 1.5 * Flow.swell(opened, Self.docked - 0.04, Self.docked + 0.2)
        return Drop(center: CGPoint(x: layout.center.x + push, y: layout.center.y), width: size, height: size)
            .mixed(with: layout.sidebar, by: expanded)
    }

    var sound: Drop {
        guard split > 0 else { return .none }
        let swing = Flow.wobble(split, from: Flow.breaks, to: 1)
        let stretch = 0.16 * Flow.swell(split, 0.1, 0.75) + 0.06 * swing
        // It gives some of its water to the microphone's drop, which pushes it away.
        let given = Flow.swell(opened, 0.02, 0.5)
        let size = layout.buttonSize * (0.3 + 0.7 * Flow.ease(split, 0, Flow.breaks)) - 3 * given
        return Drop(center: CGPoint(x: layout.center.x - step * Flow.tear(split) - 2 * given, y: layout.center.y),
                    width: size * (1 + stretch), height: size * (1 - stretch / 2))
    }

    /// When the microphone's drop has reached the Settings button.
    private static let docked = 0.42

    /// It has the icon for voice isolation in it. At its end it is inside the Settings button and adds nothing.
    var microphone: Drop {
        guard opened > 0, opened < 1 else { return .none }
        let size = (10 + 13 * Flow.ease(opened, 0, 0.2)) * (1 - Flow.ease(opened, Self.docked, 0.7))
        let stretch = 0.2 * Flow.swell(opened, 0.05, Self.docked)
        return Drop(center: microphoneCenter, width: size * (1 + stretch), height: size * (1 - stretch / 2))
    }

    var microphoneCenter: CGPoint {
        CGPoint(x: layout.center.x - step * (1 - Flow.ease(opened, 0.03, Self.docked)), y: layout.center.y)
    }

    // MARK: The sliders

    enum Column { case volume, microphone }

    private func time(_ column: Column) -> Double {
        column == .volume ? Flow.part(opened, 0.16, 0.86) : Flow.part(opened, Self.docked - 0.08, 1)
    }

    /// Its place when it is out.
    func place(_ column: Column) -> CGRect {
        CGRect(origin: CGPoint(x: layout.center.x - (column == .volume ? step : 0) - layout.sliderSize.width / 2,
                               y: layout.center.y + radius + layout.gap), size: layout.sliderSize)
    }

    /// It runs down from the middle of its button, and comes off it last.
    func slider(_ column: Column) -> Drop {
        let time = time(column), place = place(column)
        guard time > 0, place.height > 0 else { return .none }
        let width = place.width * (0.5 + 0.5 * Flow.ease(time, 0, 0.5))
        let start = layout.center.y, top = start + (place.minY - start) * Flow.ease(time, 0.3, 0.85)
        let bottom = max(top + width, start + (place.maxY - start) * Flow.drip(time))
        return Drop(center: CGPoint(x: place.midX, y: (top + bottom) / 2), width: width, height: bottom - top)
    }

    // MARK: What is in the glass

    var soundIcon: Double { Flow.ease(split, 0.5, 0.9) }
    var microphoneIcon: Double { Flow.ease(opened, 0.02, 0.2) }
    var microphoneIconScale: Double { 0.5 + 0.5 * Flow.ease(opened, 0.05, Self.docked + 0.05) }
    /// The Settings icon gives way to the one for voice isolation.
    static func settingsIcon(_ opened: Double) -> Double { 1 - Flow.ease(opened, 0.26, docked + 0.02) }
    /// The sound's icon has become the one for echo suppression.
    var echoIcon: Double { Flow.ease(opened, 0.05, 0.4) }
    var soundTint: Double { Flow.ease(opened, 0, 0.35) }
    var microphoneTint: Double { Flow.ease(opened, Self.docked, 0.75) }
    func content(_ column: Column) -> Double { Flow.ease(time(column), 0.62, 1) }
}

/// The glass of all pieces. SwiftUI's kept a displaced copy of the game in it after it grew quickly, and turned
/// light by itself over a bright game, under light text.
@available(macOS 26.0, *)
struct DropGlass: NSViewRepresentable {
    let drops: [Drop]
    /// Whether it is light, for a dark icon.
    let isBright: Bool

    func makeNSView(context: Context) -> Host { Host() }

    func updateNSView(_ view: Host, context: Context) { view.show(drops, isBright: isBright) }

    final class Host: NSView {
        private final class Pieces: NSView {
            override var isFlipped: Bool { true }
        }

        private let container = NSGlassEffectContainerView()
        private let pieces = Pieces()
        private var isBright: Bool?

        init() {
            super.init(frame: .zero)
            container.spacing = CornerDrops.reach
            container.contentView = pieces
            addSubview(container)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(_ drops: [Drop], isBright: Bool) {
            while pieces.subviews.count < drops.count {
                let glass = NSGlassEffectView()
                glass.style = .regular
                pieces.addSubview(glass)
                self.isBright = nil
            }
            // The container does not follow a change in the appearance of only a piece, nor a hidden piece one of only
            // the container.
            if self.isBright != isBright { container.appearance = NSAppearance(named: isBright ? .aqua : .darkAqua) }
            // Only as large as it has to be, because the game is drawn again behind all of it.
            let place = DropRim.place(of: drops)
            if container.frame != place { container.frame = place }
            if pieces.frame.size != place.size { pieces.frame = CGRect(origin: .zero, size: place.size) }
            for (view, drop) in zip(pieces.subviews, drops) {
                guard let glass = view as? NSGlassEffectView else { continue }
                glass.isHidden = drop.frame.isEmpty
                let frame = drop.frame.offsetBy(dx: -place.minX, dy: -place.minY)
                if glass.frame != frame { glass.frame = frame }
                if glass.cornerRadius != drop.radius { glass.cornerRadius = drop.radius }
                let style = drop.isClear ? NSGlassEffectView.Style.clear : .regular
                if glass.style != style { glass.style = style }
                if self.isBright != isBright {
                    glass.appearance = container.appearance
                    // Without a tint, dark glass is almost black over a dark game.
                    glass.tintColor = isBright ? nil : NSColor(white: 1, alpha: 0.12)
                }
            }
            self.isBright = isBright
        }
    }
}

/// The edge of the glass, also around the necks between its pieces: light from the top left, which the glass
/// passes to the opposite side, and a fine dark line around that for a bright game.
struct DropRim: View {
    /// Nil in a build without Metal's compiler. Each piece then has an edge of its own.
    private static let function = GlassShader.function("glass_rim")

    let drops: [Drop]
    let isBright: Bool

    /// Around all of them, with room for the shapes between them and for the dark line.
    static func place(of drops: [Drop]) -> CGRect {
        let all = drops.reduce(CGRect.null) { $1.frame.isEmpty ? $0 : $0.union($1.frame) }
        return all.isNull ? .zero : all.insetBy(dx: -CornerDrops.reach, dy: -CornerDrops.reach).integral
    }

    var body: some View {
        let place = Self.place(of: drops), shown = drops.filter { !$0.frame.isEmpty }
        ZStack(alignment: .topLeading) {
            Color.clear
            if let function = Self.function, !shown.isEmpty {
                let numbers = shown.flatMap { drop in
                    [drop.frame.midX - place.minX, drop.frame.midY - place.minY, drop.frame.width / 2, drop.frame.height / 2,
                     drop.radius].map(Float.init)
                }
                Rectangle()
                    .fill(.white)
                    .colorEffect(Shader(function: function, arguments: [
                        .floatArray(numbers), .float(CornerDrops.reach), .float(isBright ? 1 : 0),
                    ]))
                    .frame(width: place.width, height: place.height)
                    .offset(x: place.minX, y: place.minY)
            } else {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, drop in
                    RoundedRectangle(cornerRadius: drop.radius, style: .circular)
                        .strokeBorder(.white.opacity(0.45), lineWidth: 1)
                        .frame(width: drop.frame.width, height: drop.frame.height)
                        .offset(x: drop.frame.minX, y: drop.frame.minY)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
