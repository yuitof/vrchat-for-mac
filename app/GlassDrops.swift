// SPDX-License-Identifier: MIT
//
// The glass in the corner of the game window, which moves like water (ADR-0053). The sound's button is a drop that
// comes off the Settings button. AppKit's glass container joins pieces that are close.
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
        let size = layout.buttonSize * Self.size(grown)
        return Drop(center: layout.center, width: size, height: size)
            .mixed(with: layout.sidebar, by: expanded)
    }

    var sound: Drop {
        guard split > 0 else { return .none }
        let size = layout.buttonSize * Self.size(split)
        return Drop(center: CGPoint(x: layout.center.x - distance, y: layout.center.y), width: size, height: size)
    }

    /// Around both, which makes them one capsule until they are almost apart. Then it gets thin, and is their neck.
    var bridge: Drop {
        let height = min(sound.frame.height, settings.frame.height) * (1 - Flow.ease(split, 0.6, 0.9))
        guard split > 0, expanded == 0, height > 0 else { return .none }
        return Drop(center: CGPoint(x: layout.center.x - distance / 2, y: layout.center.y),
                    width: distance + height, height: height)
    }

    /// How far the pieces join. Nothing is to be rounded off while they are a capsule, which would make it thicker.
    var joins: CGFloat { max(0.01, Self.reach * Flow.ease(split, 0.55, 0.9)) }

    /// Both drops have the same size at every moment. As with the camera of iPhone Duo, their capsule gets its height
    /// before its length: at 72% of the height, it has 40% of the length.
    static func size(_ part: Double) -> Double { 1 - pow(1 - min(max(part, 0), 1), 1.6) }
    private var distance: CGFloat { step * pow(split, 1.6) }

    // MARK: What is in the glass

    /// The icons' size. They have room only when the drops are apart, so they come a little later and go a little earlier.
    static func icon(_ part: Double) -> Double { size(part) * Flow.ease(part, 0.2, 0.8) }
    /// The sidebar grows over the sound's button.
    var uncovered: Double { 1 - Flow.ease(expanded, 0, 0.3) }
    /// The buttons have become the switches. Nothing moves.
    var switches: Double { Flow.ease(opened, 0, 1) }
    /// The sliders do not move either. They only become clear and sharp.
    var sliders: Double { Flow.ease(opened, 0.3, 0.95) }
}

/// The glass of all pieces. SwiftUI's kept a displaced copy of the game in it after it grew quickly, and turned
/// light by itself over a bright game, under light text.
@available(macOS 26.0, *)
struct DropGlass: NSViewRepresentable {
    let drops: [Drop]
    /// It shows more of the game, as in Control Center. Clear pieces join only clear ones.
    let isClear: Bool
    let joins: CGFloat

    func makeNSView(context: Context) -> Host { Host() }

    func updateNSView(_ view: Host, context: Context) { view.show(drops, isClear: isClear, joins: joins) }

    final class Host: NSView {
        private final class Pieces: NSView {
            override var isFlipped: Bool { true }
        }

        private let container = NSGlassEffectContainerView()
        private let pieces = Pieces()
        private var isClear: Bool?

        init() {
            super.init(frame: .zero)
            // It does not turn light over a bright game: what is on it is white.
            container.appearance = NSAppearance(named: .darkAqua)
            container.contentView = pieces
            addSubview(container)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(_ drops: [Drop], isClear: Bool, joins: CGFloat) {
            if container.spacing != joins { container.spacing = joins }
            while pieces.subviews.count < drops.count {
                let glass = NSGlassEffectView()
                glass.style = .regular
                glass.appearance = container.appearance
                pieces.addSubview(glass)
                self.isClear = nil
            }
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
                if self.isClear != isClear {
                    glass.style = isClear ? .clear : .regular
                    // Without a tint, regular dark glass is almost black over a dark game.
                    glass.tintColor = isClear ? nil : NSColor(white: 1, alpha: 0.12)
                }
            }
            self.isClear = isClear
        }
    }
}

/// The edge of the glass, also around the necks between its pieces: light from the top left, which the glass
/// passes to the opposite side, and a fine dark line around that for a bright game.
struct DropRim: View {
    /// Nil in a build without Metal's compiler. Each piece then has an edge of its own.
    private static let function = GlassShader.function("glass_rim")

    let drops: [Drop]
    var joins = CornerDrops.reach
    /// Clear glass makes the game lighter. As much black as this in place of the edge makes what is white on it easy to
    /// see. As a tint of the glass, it would turn small pieces light gray over a dark game.
    var shade = 0.0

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
                        .floatArray(numbers), .float(joins), .float(shade),
                    ]))
                    .frame(width: place.width, height: place.height)
                    .offset(x: place.minX, y: place.minY)
            } else {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, drop in
                    let shape = RoundedRectangle(cornerRadius: drop.radius, style: .circular)
                    ZStack {
                        if shade > 0 { shape.fill(.black.opacity(shade)) } else { shape.strokeBorder(.white.opacity(0.45), lineWidth: 1) }
                    }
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
