// SPDX-License-Identifier: MIT
//
// Clear glass that bends what is on it, for the thumbs of sliders and the like: SwiftUI's own glass does not show
// other glass. The game window's sidebar and the launcher's Settings window use it.

import SwiftUI

/// What app/GlassLens.metal has. Nil in a build without Metal's compiler.
enum GlassShader {
    static let url = Bundle.main.url(forResource: "GlassLens", withExtension: "metallib")
    private static let library = url.map { ShaderLibrary(url: $0) }

    static func function(_ name: String) -> ShaderFunction? { library.map { ShaderFunction(library: $0, name: name) } }
}

private struct LensShape: InsettableShape {
    let isEllipse: Bool
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: inset, dy: inset)
        return isEllipse ? Path(ellipseIn: rect) : Capsule().path(in: rect)
    }

    func inset(by amount: CGFloat) -> LensShape { LensShape(isEllipse: isEllipse, inset: inset + amount) }
}

/// Shows what is under a capsule or an ellipse through a lens, which SwiftUI's own glass cannot do on the
/// sidebar.
struct GlassLens: ViewModifier {
    /// Nil in a build without Metal's compiler: the lens then bends nothing.
    private static let function = GlassShader.function("glass_lens")

    let center: CGPoint
    let size: CGSize
    let strength: CGFloat
    var isEllipse = false

    func body(content: Content) -> some View {
        let shape = LensShape(isEllipse: isEllipse)
        Group {
            if let function = Self.function {
                content.layerEffect(Shader(function: function, arguments: [
                    .float2(center), .float2(size.width / 2, size.height / 2), .float(strength),
                    .float(isEllipse ? 1 : 0),
                ]), maxSampleOffset: CGSize(width: 24, height: 24), isEnabled: strength > 0)
            } else {
                content.overlay {
                    GlassEdge(shape: shape)
                        .background(shape.fill(.white.opacity(0.08)))
                        .opacity(strength)
                        .frame(width: size.width, height: size.height)
                        .position(center)
                }
            }
        }
        .background {
            GlassShadow(shape: shape, radius: 6, opacity: 0.4 * strength)
                .frame(width: size.width, height: size.height)
                .position(center)
        }
    }
}

/// A glint at the top left, which the glass also bends to the opposite corner.
struct GlassEdge<Outline: InsettableShape>: View {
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
struct GlassShadow<Outline: Shape>: View {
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
