// SPDX-License-Identifier: MIT
//
// The glass in the corner of the game window, which moves like water (ADR-0053, ADR-0054): a drop with three dots gets
// longer until it is a bar, and another drop comes off its end. What the bar opens comes out of its side. AppKit's glass container joins pieces that are close.
#if compiler(>=6.2)
import AppKit
import IOSurface
import Metal
import QuartzCore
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
        /// Of the dots, which is that of the bar's first icon, from the top left of the game.
        let center: CGPoint
        /// Of the dots, which is that of the circle around an icon.
        let dotsWidth: CGFloat
        /// Of the bar and the button under it.
        let width: CGFloat
        let barLength: CGFloat
        /// From the bar's top to its first icon.
        let top: CGFloat
        /// From the dots' center to the left, to the center of the corner of the settings' field.
        let corner: CGFloat
        /// From one icon in the bar to the next.
        let step: CGFloat
        /// Between the bar and the button under it.
        let gap: CGFloat

        /// From the dots down to the button under the bar.
        var info: CGFloat { barLength - top + gap + width / 2 }
    }

    /// Pieces that are half as far from each other join. More than the gap, so that a neck lasts, but not by so much
    /// that pieces at rest change their shapes.
    static let reach: CGFloat = 15
    private static let dotStep: CGFloat = 6

    let layout: Layout
    /// The open field.
    let field: Drop
    /// The bar with the camera's choices.
    let choices: CGRect
    /// The dots are there.
    let grown: Double
    /// They are the bar.
    let stretched: Double
    /// The button under it has come off.
    let split: Double
    /// The field has come out of the bar.
    let expanded: Double
    /// Out of this icon.
    let source: Int
    /// The camera's choices have come out of its button.
    let popped: Double
    /// How far a swipe has moved the field from its place.
    let swiped: CGFloat
    /// How much the field is the sound's, which is on the bar's glass, and not that of the settings.
    let sounds: Double

    private var size: Double { Self.size(grown) }

    /// How much there is of what only the bar has. It is there as soon as the dots get longer, so that the icons are never
    /// beside the glass.
    var barred: Double { Flow.ease(stretched, 0, 0.35) }
    /// How much the dots or the bar are on the settings' field, and not on clear glass of their own. That is back when the
    /// field is swiped away from them.
    var held: Double { Flow.part(expanded, 0, 1) * (1 - Flow.part(swiped, 0, 60)) * (1 - min(max(sounds, 0), 1)) }
    /// How much the dots are a plain button in that field.
    var plain: Double { held * (1 - barred) }
    /// Of the dots or the bar's first icon.
    var center: CGPoint { CGPoint(x: layout.center.x - layout.corner * plain, y: layout.center.y) }

    // MARK: The glass

    /// The dots' drop, or the bar.
    var bar: Drop {
        let width = (layout.dotsWidth + (layout.width - layout.dotsWidth) * stretched) * size
        let length = width + (layout.barLength - layout.width) * stretched * size
        let top = (layout.dotsWidth / 2 + (layout.top - layout.dotsWidth / 2) * stretched) * size
        return Drop(frame: CGRect(x: center.x - width / 2, y: center.y - top, width: width, height: length),
                    radius: width / 2)
    }

    /// Something on its way out of the bar, from inside of it at an icon.
    private func out(of index: Int, to end: Drop, by part: Double) -> Drop {
        guard part > 0 else { return .none }
        // Not out of the dot that becomes the icon, which is beside the middle.
        return Drop(center: CGPoint(x: center.x, y: icon(index).y), width: layout.dotsWidth, height: layout.dotsWidth).mixed(with: end, by: part)
    }

    var opened: Drop { out(of: source, to: field, by: expanded) }
    var camera: Drop { out(of: 2, to: Drop(frame: choices, radius: layout.width / 2), by: popped) }

    /// Runs ahead of the bar's end.
    var info: Drop {
        guard split > 0 else { return .none }
        let width = bar.frame.width
        return Drop(center: CGPoint(x: layout.center.x, y: layout.center.y + layout.info * split * size), width: width, height: width)
    }

    /// Around the bar's end and the button, which makes them one capsule until they are almost apart. Then it gets thin,
    /// and is their neck.
    var bridge: Drop {
        let width = info.frame.width * (1 - Flow.ease(split, 0.6, 0.92)), end = bar.frame.maxY - bar.frame.width / 2
        guard split > 0, width > 0, info.frame.midY > end else { return .none }
        return Drop(center: CGPoint(x: layout.center.x, y: (end + info.frame.midY) / 2), width: width, height: info.frame.midY - end + width)
    }

    /// How far the pieces join. Nothing is to be rounded off while they are a capsule, which would make it thicker.
    var joins: CGFloat { max(0.01, Self.reach * Flow.ease(split, 0.55, 0.92)) }

    /// How much of its size something has that is a PART of the way there.
    static func size(_ part: Double) -> Double { 1 - pow(1 - min(max(part, 0), 1), 1.6) }

    // MARK: What is on it

    /// The center of an icon in the bar. Each of the dots, which are side by side, goes to one of them.
    func icon(_ index: Int) -> CGPoint {
        CGPoint(x: center.x + CGFloat(index - 1) * Self.dotStep * (1 - stretched) * size,
                y: layout.center.y + CGFloat(index) * layout.step * stretched * size)
    }

    /// Each icon grows out of its dot, which gets small when the icon is larger than it.
    var dots: Double { size * (1 - Flow.ease(stretched, 0.2, 0.6)) }
    var icons: Double { size * Flow.ease(stretched, 0, 0.8) }
    var infoIcon: Double { size * Flow.ease(split, 0.35, 0.95) }
}

/// The glass of all pieces, and their edge. SwiftUI's kept a displaced copy of the game in it after it grew quickly, and turned
/// light by itself over a bright game, under light text.
@available(macOS 26.0, *)
struct DropGlass: NSViewRepresentable {
    let drops: [Drop]
    /// It shows more of the game, as in Control Center. Clear pieces join only clear ones.
    let isClear: Bool
    let joins: CGFloat
    /// Where they move. The picture of their edge is as large as this.
    let area: CGRect
    /// Clear glass makes the game lighter. As much black as this under the edge makes what is white on it easy to see. As
    /// a tint of the glass, it would turn small pieces light gray over a dark game.
    var shade = 0.0
    /// The system makes clear glass lighter and grayer when it is narrow, unless there is a larger piece in the same
    /// container. This one is out of sight, and makes narrow glass look like that of a field as large as it.
    var hidden = Drop.none

    func makeNSView(context: Context) -> Host { Host() }

    func updateNSView(_ view: Host, context: Context) {
        let isShown = drops.contains { !$0.frame.isEmpty }
        view.show(isShown ? drops + [hidden] : drops, isClear: isClear, joins: joins)
        if view.rim.frame != area { view.rim.frame = area }
        view.rim.show(drops.map { Drop(frame: $0.frame.offsetBy(dx: -area.minX, dy: -area.minY), radius: $0.radius) },
                      joins: joins, shade: shade)
    }

    final class Host: NSView {
        private final class Pieces: NSView {
            override var isFlipped: Bool { true }
        }

        let rim = DropRim()
        private let container = NSGlassEffectContainerView()
        private let pieces = Pieces()
        private var isClear: Bool?

        init() {
            super.init(frame: .zero)
            // It does not turn light over a bright game: what is on it is white.
            container.appearance = NSAppearance(named: .darkAqua)
            container.contentView = pieces
            addSubview(container)
            addSubview(rim)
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
            // All of them go, also the one out of sight. The container's place would be the window's top left corner then,
            // where that one showed for a moment.
            guard drops.contains(where: { !$0.frame.isEmpty }) else {
                for glass in pieces.subviews { glass.isHidden = true }
                return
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
/// passes to the opposite side, and a fine dark line around that for a bright game. It is a part of the glass's view
/// and gets on the screen together with it. What SwiftUI draws can be a frame late, beside the glass.
@available(macOS 26.0, *)
final class DropRim: NSView {
    private struct Picture: Equatable {
        var drops: [Drop]
        var joins: CGFloat
        var shade: Double
        var size: CGSize
        var scale: CGFloat
    }

    private struct Page {
        let surface: IOSurface
        let texture: any MTLTexture
    }

    /// Nil in a build without Metal's compiler. Each piece then has an edge of its own.
    private static let metal: (queue: any MTLCommandQueue, pipeline: any MTLRenderPipelineState)? = {
        guard let url = GlassShader.url, let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(URL: url) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "glass_rim_corner")
        descriptor.fragmentFunction = library.makeFunction(name: "glass_rim_pixel")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        return (try? device.makeRenderPipelineState(descriptor: descriptor)).map { (queue, $0) }
    }()

    private var picture: Picture?
    private var pages: [Page] = []

    /// Around all of them, with room for the shapes between them and for the dark line.
    static func place(of drops: [Drop]) -> CGRect {
        let all = drops.reduce(CGRect.null) { $1.frame.isEmpty ? $0 : $0.union($1.frame) }
        return all.isNull ? .zero : all.insetBy(dx: -CornerDrops.reach, dy: -CornerDrops.reach).integral
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let picture { show(picture.drops, joins: picture.joins, shade: picture.shade) }
    }

    /// DROPS are from the top left of this view, which keeps its size while they move.
    func show(_ drops: [Drop], joins: CGFloat, shade: Double) {
        let new = Picture(drops: drops, joins: joins, shade: shade, size: bounds.size, scale: window?.backingScaleFactor ?? 2)
        guard new != picture, !bounds.isEmpty else { return }
        picture = new
        let shown = drops.filter { !$0.frame.isEmpty }
        guard !shown.isEmpty else {
            layer?.contents = nil
            layer?.sublayers = nil
            return
        }
        if let metal = Self.metal { draw(shown, new, metal) } else { outline(shown, shade) }
    }

    /// The GPU is done before the layer gets the picture, which is then as much a part of the next update of the screen as
    /// the glass's frame. A Metal layer has a queue of its own, and shows the picture before while the GPU still draws.
    private func draw(_ drops: [Drop], _ picture: Picture, _ metal: (queue: any MTLCommandQueue, pipeline: any MTLRenderPipelineState)) {
        let width = Int((picture.size.width * picture.scale).rounded()), height = Int((picture.size.height * picture.scale).rounded())
        guard let page = page(width, height, metal.queue.device), let commands = metal.queue.makeCommandBuffer() else { return self.picture = nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = page.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return self.picture = nil }
        let shapes = drops.flatMap { [$0.frame.midX, $0.frame.midY, $0.frame.width / 2, $0.frame.height / 2, $0.radius].map(Float.init) }
        var count = Int32(shapes.count), numbers = SIMD3(Float(picture.scale), Float(picture.joins), Float(picture.shade))
        encoder.setRenderPipelineState(metal.pipeline)
        encoder.setFragmentBytes(shapes, length: shapes.count * MemoryLayout<Float>.stride, index: 0)
        encoder.setFragmentBytes(&count, length: MemoryLayout<Int32>.stride, index: 1)
        encoder.setFragmentBytes(&numbers, length: MemoryLayout<SIMD3<Float>>.stride, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = picture.scale
        layer?.contents = page.surface
        CATransaction.commit()
    }

    /// One that is not on the screen.
    private func page(_ width: Int, _ height: Int, _ device: any MTLDevice) -> Page? {
        if pages.first.map({ $0.texture.width != width || $0.texture.height != height }) ?? false { pages = [] }
        if let free = pages.firstIndex(where: { !$0.surface.isInUse && $0.surface !== layer?.contents as AnyObject? }) { return pages[free] }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        guard let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]),
              let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else { return nil }
        // Without it the numbers would be the screen's.
        IOSurfaceSetValue(surface, kIOSurfaceColorSpace, CGColorSpace.sRGB)
        let page = Page(surface: surface, texture: texture)
        pages.append(page)
        return page
    }

    private func outline(_ drops: [Drop], _ shade: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.sublayers = drops.map { drop in
            let edge = CALayer()
            (edge.frame, edge.cornerRadius) = (drop.frame, drop.radius)
            edge.backgroundColor = CGColor(gray: 0, alpha: shade)
            (edge.borderColor, edge.borderWidth) = (CGColor(gray: 1, alpha: 0.45), 1)
            return edge
        }
        CATransaction.commit()
    }
}
#endif
