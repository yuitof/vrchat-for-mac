// M5: render the reference triangle directly with Metal and check it against an
// analytic reference (barycentric colour interpolation, 1 px edge margin), so the
// check holds on every Apple GPU without a device-specific golden image.
//
//   swiftc -O -o build/bin/native-triangle gpu/tests/native-triangle/main.swift
//   build/bin/native-triangle gpu/tests/native-triangle/triangle.metal [--png out.png]
//
// SPDX-License-Identifier: MIT

import AppKit
import Foundation
import Metal

let size = 256
let vertices: [Float] = [
    // x,    y,     r, g, b, a
     0.0,  0.8,    1, 0, 0, 1,
    -0.8, -0.8,    0, 1, 0, 1,
     0.8, -0.8,    0, 0, 1, 1,
]
let clear: [Float] = [0.1, 0.1, 0.1, 1.0]

func die(_ message: String) -> Never {
    FileHandle.standardError.write("native-triangle: \(message)\n".data(using: .utf8)!)
    exit(1)
}

let args = CommandLine.arguments
guard args.count >= 2 else { die("usage: native-triangle triangle.metal [--png out.png]") }
let source = (try? String(contentsOfFile: args[1], encoding: .utf8)) ?? { die("cannot read \(args[1])") }()
let pngPath = args.firstIndex(of: "--png").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }

guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
    die("no Metal device")
}
let library = try { () throws -> MTLLibrary in try device.makeLibrary(source: source, options: nil) }()
let pdesc = MTLRenderPipelineDescriptor()
pdesc.vertexFunction = library.makeFunction(name: "tri_vertex")
pdesc.fragmentFunction = library.makeFunction(name: "tri_fragment")
pdesc.colorAttachments[0].pixelFormat = .bgra8Unorm
let pipeline = try device.makeRenderPipelineState(descriptor: pdesc)

let tdesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false)
tdesc.usage = [.renderTarget, .shaderRead]
tdesc.storageMode = .shared
guard let target = device.makeTexture(descriptor: tdesc) else { die("texture") }

let rp = MTLRenderPassDescriptor()
rp.colorAttachments[0].texture = target
rp.colorAttachments[0].loadAction = .clear
rp.colorAttachments[0].storeAction = .store
rp.colorAttachments[0].clearColor = MTLClearColor(red: Double(clear[0]), green: Double(clear[1]), blue: Double(clear[2]), alpha: Double(clear[3]))

guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: rp) else { die("encoder") }
enc.setRenderPipelineState(pipeline)
vertices.withUnsafeBytes { enc.setVertexBytes($0.baseAddress!, length: $0.count, index: 0) }
enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
enc.endEncoding()
cmd.commit()
cmd.waitUntilCompleted()
if let error = cmd.error { die("GPU error: \(error)") }

var pixels = [UInt8](repeating: 0, count: size * size * 4)
target.getBytes(&pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)

// Analytic reference. NDC -> pixel: x_p = (x+1)/2*W, y_p = (1-y)/2*H.
func toPixel(_ i: Int) -> (Double, Double) {
    (Double(vertices[i * 6] + 1) / 2 * Double(size), Double(1 - vertices[i * 6 + 1]) / 2 * Double(size))
}
let p = (0..<3).map(toPixel)
func edge(_ a: (Double, Double), _ b: (Double, Double), _ x: Double, _ y: Double) -> Double {
    (b.0 - a.0) * (y - a.1) - (b.1 - a.1) * (x - a.0)
}
let area = edge(p[0], p[1], p[2].0, p[2].1)
let edgeLength = [(1, 2), (2, 0), (0, 1)].map { i, j in hypot(p[j].0 - p[i].0, p[j].1 - p[i].1) }
var checkedInside = 0, checkedOutside = 0, mismatches = 0, maxError = 0
for y in 0..<size {
    for x in 0..<size {
        let cx = Double(x) + 0.5, cy = Double(y) + 0.5
        let w = [edge(p[1], p[2], cx, cy) / area, edge(p[2], p[0], cx, cy) / area, edge(p[0], p[1], cx, cy) / area]
        // signed distance (pixels) from each edge; skip pixels within 1 px of an edge
        let dist = (0..<3).map { w[$0] * abs(area) / edgeLength[$0] }
        let inside = dist.allSatisfy { $0 > 1.0 }
        let outside = dist.contains { $0 < -1.0 }
        guard inside || outside else { continue }
        var expected = [Double]()
        if inside {
            for c in 0..<3 { expected.append((0..<3).reduce(0.0) { $0 + w[$1] * Double(vertices[$1 * 6 + 2 + c]) }) }
            checkedInside += 1
        } else {
            expected = clear[0..<3].map(Double.init)
            checkedOutside += 1
        }
        let o = (y * size + x) * 4  // BGRA
        let got = [Int(pixels[o + 2]), Int(pixels[o + 1]), Int(pixels[o])]
        for c in 0..<3 {
            let e = abs(got[c] - Int((expected[c] * 255).rounded()))
            maxError = max(maxError, e)
            if e > 2 { mismatches += 1 }
        }
    }
}

if let pngPath {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: size * 4, bitsPerPixel: 32)!
    for i in 0..<(size * size) {  // BGRA -> RGBA
        rep.bitmapData![i * 4] = pixels[i * 4 + 2]; rep.bitmapData![i * 4 + 1] = pixels[i * 4 + 1]
        rep.bitmapData![i * 4 + 2] = pixels[i * 4]; rep.bitmapData![i * 4 + 3] = pixels[i * 4 + 3]
    }
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: pngPath))
}

print("native-triangle: device=\(device.name) inside=\(checkedInside) outside=\(checkedOutside) max_error=\(maxError) mismatches=\(mismatches)")
if mismatches > 0 || checkedInside < 1000 { die("FAIL") }
print("native-triangle: PASS")
