// SPDX-License-Identifier: MIT
//
// Draws the icon of the picture viewer into an .iconset folder, for iconutil.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32) -> CGColor {
    CGColor(colorSpace: space, components: [16, 8, 0].map { CGFloat(hex >> $0 & 0xff) / 255 } + [1])!
}

func icon(_ side: Int) -> CGImage {
    let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
    func fill(_ rect: CGRect, radius: CGFloat, _ top: UInt32, _ bottom: UInt32) {
        context.saveGState()
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        let gradient = CGGradient(colorsSpace: space, colors: [color(top), color(bottom)] as CFArray, locations: nil)!
        context.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.maxY),
                                   end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
        context.restoreGState()
    }
    // A dark window with four pictures, like the app.
    fill(CGRect(x: 100, y: 100, width: 824, height: 824), radius: 185, 0x3a3a40, 0x141417)
    let tiles: [(UInt32, UInt32)] = [(0xff9a5a, 0xe0457b), (0x7ad7ff, 0x2f6fed), (0xb48cff, 0x5b35d5), (0x7fe3a1, 0x1d9a8a)]
    for (index, tile) in tiles.enumerated() {
        let x = 230 + CGFloat(index % 2) * 298, y = 528 - CGFloat(index / 2) * 298
        fill(CGRect(x: x, y: y, width: 266, height: 266), radius: 72, tile.0, tile.1)
    }
    return context.makeImage()!
}

let folder = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let output = CGImageDestinationCreateWithURL(folder.appending(path: name) as CFURL,
                                                     UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, icon(points * scale), nil)
        guard CGImageDestinationFinalize(output) else { fatalError("Could not write \(name)") }
    }
}
