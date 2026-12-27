// SPDX-License-Identifier: MIT
// vfm-icon: builds the app icon on the user's Mac from the VRChat Press Kit wordmark.
//
//   vfm-icon prepare [--white] "VRChat Logo Black.svg" output.icon   Icon Composer package for actool
//   vfm-icon render input.icon output.icns                           plain icon for Macs without Xcode
//
// --white makes the picture viewer's icon: the same wordmark and gradient, in white instead of blue.
//
// It ships inside VRChat.app so that installing needs no Python or developer tools. The artwork
// never ships with the app (docs/licensing.md §5).
import AppKit
import Foundation

struct IconError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private let svgNamespace = "http://www.w3.org/2000/svg"

private func escaped(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
}

/// Places the wordmark on a square canvas and writes the Icon Composer package.
func prepare(source: URL, package: URL, white: Bool) throws {
    let stops = white ? ["#ffffff", "#eef1f6", "#d3dae6"] : ["#115ec4", "#075192", "#003980"]
    let fill = white ? "0.933333,0.945098,0.964706" : "0.027451,0.317647,0.572549"
    let document = try XMLDocument(contentsOf: source, options: [.nodeLoadExternalEntitiesNever])
    guard let original = document.rootElement(), original.localName == "svg", original.uri == svgNamespace,
          original.attribute(forName: "viewBox")?.stringValue == "0 0 1200 600" else {
        throw IconError("expected the VRChat Logo Black SVG from the Press Kit")
    }
    var shapes: [String] = []
    for case let element as XMLElement in original.children ?? [] {
        let kind = element.localName ?? ""
        if kind == "defs" { continue }
        let style = element.attribute(forName: "class")?.stringValue
        guard kind == "path" || kind == "polygon", style == nil || style == "cls-1" else {
            throw IconError("unsupported artwork in VRChat Logo Black.svg")
        }
        let geometry = kind == "path" ? "d" : "points"
        guard let value = element.attribute(forName: geometry)?.stringValue else {
            throw IconError("a \(kind) in VRChat Logo Black.svg has no \(geometry)")
        }
        let fill = style == "cls-1" ? "#ffffff" : "#000000"
        shapes.append("<\(kind) \(geometry)=\"\(escaped(value))\" fill=\"\(fill)\"/>")
    }
    if shapes.isEmpty { throw IconError("the wordmark SVG is empty") }

    let assets = package.appendingPathComponent("Assets")
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
    let wordmark = """
        <svg xmlns="\(svgNamespace)" width="1024" height="1024" viewBox="0 0 1024 1024">\
        <g transform="translate(512 512) scale(1.2427184466) translate(-512 -512) \
        translate(108.474 338.638) scale(0.673)">\(shapes.joined())</g></svg>

        """
    try wordmark.write(to: assets.appendingPathComponent("Wordmark.svg"), atomically: true, encoding: .utf8)
    let background = """
        <svg xmlns="\(svgNamespace)" width="1024" height="1024" viewBox="0 0 1024 1024">
          <defs>
            <linearGradient id="background" gradientUnits="userSpaceOnUse" x1="381.401" y1="24.599"
                            x2="642.599" y2="999.401" color-interpolation="sRGB">
              <stop offset="0" stop-color="\(stops[0])"/>
              <stop offset=".5" stop-color="\(stops[1])"/>
              <stop offset="1" stop-color="\(stops[2])"/>
            </linearGradient>
          </defs>
          <rect width="1024" height="1024" fill="url(#background)"/>
        </svg>

        """
    try background.write(to: assets.appendingPathComponent("Background.svg"), atomically: true, encoding: .utf8)
    // Icon Composer stores the foreground first and masks the square canvas at display time.
    let icon = """
        {
          "fill-specializations": [{"value": {"solid": "srgb:\(fill),1.000000"}}],
          "groups": [
            {
              "name": "VRChat wordmark",
              "layers": [{"name": "VRChat wordmark", "glass": true, "image-name": "Wordmark.svg"}],
              "shadow": {"kind": "neutral", "opacity": 0.12},
              "translucency": {"enabled": false, "value": 0.5}
            },
            {
              "name": "Background",
              "layers": [{"name": "Background", "glass": false, "image-name": "Background.svg"}],
              "shadow": {"kind": "neutral", "opacity": 0},
              "specular": false,
              "translucency": {"enabled": false, "value": 0.5}
            }
          ],
          "supported-platforms": {"squares": "shared"}
        }

        """
    try icon.write(to: package.appendingPathComponent("icon.json"), atomically: true, encoding: .utf8)
}

/// Draws the package's layers into the rounded square of the macOS icon grid at each size.
func render(package: URL, output: URL) throws {
    let assets = package.appendingPathComponent("Assets")
    guard let background = NSImage(contentsOf: assets.appendingPathComponent("Background.svg")),
          let wordmark = NSImage(contentsOf: assets.appendingPathComponent("Wordmark.svg")) else {
        throw IconError("could not read the icon layers in \(package.path)")
    }
    let iconset = FileManager.default.temporaryDirectory
        .appendingPathComponent("vfm-icon-\(UUID().uuidString).iconset")
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: iconset) }

    for points in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let pixels = points * scale
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0),
                let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
                throw IconError("could not allocate a \(pixels)-pixel bitmap")
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            let unit = CGFloat(pixels) / 1024
            // Shape and margin of the macOS icon grid: an 824-point rounded square in a
            // 1024-point canvas. The design's square canvas fills the shape.
            let shape = NSRect(x: 100 * unit, y: 100 * unit, width: 824 * unit, height: 824 * unit)
            let path = NSBezierPath(roundedRect: shape, xRadius: 185.4 * unit, yRadius: 185.4 * unit)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
            shadow.shadowOffset = NSSize(width: 0, height: -10 * unit)
            shadow.shadowBlurRadius = 20 * unit
            shadow.set()
            // Only its shadow shows. The background covers it.
            NSColor.gray.setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
            path.addClip()
            background.draw(in: shape)
            wordmark.draw(in: shape)
            context.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()

            let suffix = scale == 1 ? "" : "@2x"
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw IconError("could not encode the \(pixels)-pixel icon")
            }
            try png.write(to: iconset.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
        }
    }
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["--convert", "icns", "--output", output.path, iconset.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { throw IconError("iconutil could not write \(output.path)") }
}

let arguments = CommandLine.arguments
do {
    switch (arguments.count, arguments.count > 1 ? arguments[1] : "") {
    case (4, "prepare"):
        try prepare(source: URL(fileURLWithPath: arguments[2]), package: URL(fileURLWithPath: arguments[3]), white: false)
    case (5, "prepare") where arguments[2] == "--white":
        try prepare(source: URL(fileURLWithPath: arguments[3]), package: URL(fileURLWithPath: arguments[4]), white: true)
    case (4, "render"):
        try render(package: URL(fileURLWithPath: arguments[2]), output: URL(fileURLWithPath: arguments[3]))
    default:
        FileHandle.standardError.write(Data("""
            Usage: vfm-icon prepare [--white] wordmark.svg output.icon
                   vfm-icon render input.icon output.icns

            """.utf8))
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("Could not make the app icon: \(error)\n".utf8))
    exit(1)
}
