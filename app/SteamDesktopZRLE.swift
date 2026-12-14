// SPDX-License-Identifier: MIT
import Foundation
import zlib

// ZRLE uses one zlib stream per RFB connection and independent 64×64 tiles.
final class SteamDesktopZRLE {
    private enum Failure: Error { case invalidRectangle }

    private var stream = z_stream()

    init() throws {
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Failure.invalidRectangle
        }
    }

    deinit { inflateEnd(&stream) }

    func decode(_ compressed: Data, width: Int, height: Int,
                tile: (Int, Int, Int, Int, UnsafeRawBufferPointer) -> Void) throws {
        // A pixel can use at most three colour bytes and one run byte.
        // Allow one tile header and a palette of up to 127 colours per tile.
        let tileCount = ((width + 63) / 64) * ((height + 63) / 64)
        let bytes = try decompress(compressed, limit: width * height * 4 + tileCount * 382)
        try bytes.withUnsafeBytes { pixels in
            var reader = TileReader(bytes: pixels)
            var output = [UInt32](repeating: 0, count: 64 * 64)
            for y in stride(from: 0, to: height, by: 64) {
                for x in stride(from: 0, to: width, by: 64) {
                    let columns = min(64, width - x), rows = min(64, height - y)
                    try reader.readTile(width: columns, height: rows, into: &output)
                    output.withUnsafeBytes { tile(x, y, columns, rows, $0) }
                }
            }
            guard reader.isAtEnd else { throw Failure.invalidRectangle }
        }
    }

    private func decompress(_ compressed: Data, limit: Int) throws -> Data {
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        try compressed.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = UInt32(input.count)
            defer { stream.next_in = nil }
            repeat {
                let produced = try chunk.withUnsafeMutableBufferPointer { buffer -> Int in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = UInt32(buffer.count)
                    let status = inflate(&stream, Z_SYNC_FLUSH)
                    stream.next_out = nil
                    guard status == Z_OK || (status == Z_BUF_ERROR && stream.avail_in == 0) else {
                        throw Failure.invalidRectangle
                    }
                    return buffer.count - Int(stream.avail_out)
                }
                guard output.count + produced <= limit else { throw Failure.invalidRectangle }
                output.append(contentsOf: chunk.prefix(produced))
            } while stream.avail_in > 0 || stream.avail_out == 0
        }
        return output
    }

    private struct TileReader {
        let bytes: UnsafeRawBufferPointer
        private var offset = 0

        init(bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

        var isAtEnd: Bool { offset == bytes.count }

        mutating func readTile(width: Int, height: Int, into output: inout [UInt32]) throws {
            let count = width * height
            let mode = try Int(byte())
            let paletteSize = mode & 127
            guard mode <= 16 || mode >= 128, mode != 129 else { throw Failure.invalidRectangle }
            let palette = try (0..<paletteSize).map { _ in try color() }

            switch mode {
            case 0:
                for index in 0..<count { output[index] = try color() }
            case 1:
                for index in 0..<count { output[index] = palette[0] }
            case 2...16:
                let bits = mode == 2 ? 1 : (mode <= 4 ? 2 : 4)
                for row in 0..<height {
                    var packed = 0
                    for column in 0..<width {
                        let bit = (column * bits) % 8
                        if bit == 0 { packed = try Int(byte()) }
                        let index = (packed >> (8 - bit - bits)) & ((1 << bits) - 1)
                        guard index < palette.count else { throw Failure.invalidRectangle }
                        output[row * width + column] = palette[index]
                    }
                }
            default:
                var written = 0
                while written < count {
                    let value: UInt32
                    let length: Int
                    if mode == 128 {
                        value = try color()
                        length = try run(maximum: count - written)
                    } else {
                        let code = try Int(byte())
                        let index = code & 127
                        guard index < palette.count else { throw Failure.invalidRectangle }
                        value = palette[index]
                        length = code >= 128 ? try run(maximum: count - written) : 1
                    }
                    for index in written..<(written + length) { output[index] = value }
                    written += length
                }
            }
        }

        private mutating func byte() throws -> UInt8 {
            guard offset < bytes.count else { throw Failure.invalidRectangle }
            defer { offset += 1 }
            return bytes[offset]
        }

        private mutating func color() throws -> UInt32 {
            guard offset + 3 <= bytes.count else { throw Failure.invalidRectangle }
            defer { offset += 3 }
            // The negotiated little-endian 24-bit colour omits the padding byte.
            return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
        }

        private mutating func run(maximum: Int) throws -> Int {
            var length = 1
            while true {
                let part = try Int(byte())
                length += part
                guard length <= maximum else { throw Failure.invalidRectangle }
                if part != 255 { return length }
            }
        }
    }
}
