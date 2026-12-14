// SPDX-License-Identifier: MIT
import CommonCrypto
import CoreGraphics
import Foundation
import Network

// The launcher only speaks the RFB 3.8 subset used by its local Xvnc server.
final class SteamDesktopConnection: Sendable {
    private enum Failure: LocalizedError {
        case disconnected, authentication, protocolError, desktopSize

        var errorDescription: String? {
            switch self {
            case .disconnected: "The Steam desktop disconnected."
            case .authentication: "Could not authenticate to the Steam desktop."
            case .protocolError: "Could not read the Steam desktop."
            case .desktopSize: "The Steam desktop is too large to display."
            }
        }
    }

    private let connection = NWConnection(host: "127.0.0.1", port: 5905, using: .tcp)

    func stream(password: String, display: @MainActor (CGImage) -> Void) async throws {
        connection.start(queue: .global(qos: .userInitiated))
        defer { cancel() }

        let version = Data("RFB 003.008\n".utf8)
        guard try await read(version.count) == version else { throw Failure.protocolError }
        try await write(version)
        let securityCount = Int(try await read(1)[0])
        guard securityCount > 0, try await read(securityCount).contains(2) else { throw Failure.authentication }
        try await write(Data([2]))  // VNC Authentication
        let challenge = try await read(16)
        try await write(Self.response(to: challenge, password: password))
        guard try await read(4).uint32(at: 0) == 0 else { throw Failure.authentication }
        try await write(Data([1]))  // Share the session with the guest's display-layout client.

        let server = try await read(24)
        let nameLength = Int(server.uint32(at: 20))
        guard nameLength <= 4096 else { throw Failure.protocolError }
        _ = try await read(nameLength)
        var frame = try Frame(width: Int(server.uint16(at: 0)), height: Int(server.uint16(at: 2)))
        let zrle = try SteamDesktopZRLE()

        // SetPixelFormat: little-endian BGRX, 8 bits per colour. Prefer ZRLE for large desktops.
        try await write(Data([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]))
        var encodings = Data([2, 0, 0, 3])
        for encoding: Int32 in [16, 0, -223] { encodings.appendBigEndian(encoding) }
        try await write(encodings)
        try await request(frame, incremental: false)

        while !Task.isCancelled {
            switch try await read(1)[0] {
            case 0:  // FramebufferUpdate
                let count = Int(try await read(3).uint16(at: 1))
                guard count <= 4096 else { throw Failure.protocolError }
                var resized = false
                var changed = false
                var remainingPixels = frame.width * frame.height * 2
                for index in 0..<count {
                    let rectangle = try await read(12)
                    let x = Int(rectangle.uint16(at: 0)), y = Int(rectangle.uint16(at: 2))
                    let width = Int(rectangle.uint16(at: 4)), height = Int(rectangle.uint16(at: 6))
                    let encoding = Int32(bitPattern: rectangle.uint32(at: 8))
                    switch encoding {
                    case 0, 16:
                        guard width > 0, height > 0, x + width <= frame.width, y + height <= frame.height,
                              width * height <= remainingPixels else { throw Failure.protocolError }
                        remainingPixels -= width * height
                        if encoding == 16 {
                            let length = Int(try await read(4).uint32(at: 0))
                            guard length > 0, length <= min(64 * 1024 * 1024, width * height * 5 + 4096)
                            else { throw Failure.protocolError }
                            let compressed = try await read(length)
                            try zrle.decode(compressed, width: width, height: height) { column, row, columns, rows, pixels in
                                frame.replace(x: x + column, y: y + row, rows: rows, rowBytes: columns * 4, pixels: pixels)
                            }
                        } else {
                            let rowBytes = width * 4
                            let rowsPerRead = max(1, (256 * 1024) / rowBytes)
                            for row in stride(from: 0, to: height, by: rowsPerRead) {
                                let rows = min(rowsPerRead, height - row)
                                let pixels = try await read(rows * rowBytes)
                                pixels.withUnsafeBytes {
                                    frame.replace(x: x, y: y + row, rows: rows, rowBytes: rowBytes, pixels: $0)
                                }
                            }
                        }
                        changed = true
                    case -223:  // DesktopSize comes last and invalidates the old framebuffer.
                        guard index == count - 1 else { throw Failure.protocolError }
                        frame = try Frame(width: width, height: height)
                        resized = true
                    default:
                        throw Failure.protocolError
                    }
                }
                if changed, !resized { await display(try frame.image()) }
                try await request(frame, incremental: !resized)
            case 2:  // Bell
                break
            case 3:  // ServerCutText. Never bridge the guest and Mac clipboards.
                let length = Int(try await read(7).uint32(at: 3))
                guard length <= 1024 * 1024 else { throw Failure.protocolError }
                _ = try await read(length)
            default:
                throw Failure.protocolError
            }
        }
    }

    func cancel() { connection.cancel() }

    func pointer(x: Int, y: Int, buttons: UInt8) {
        var message = Data([5, buttons])
        message.appendBigEndian(UInt16(x))
        message.appendBigEndian(UInt16(y))
        sendInput(message)
    }

    func key(_ symbol: UInt32, down: Bool) {
        var message = Data([4, down ? 1 : 0, 0, 0])
        message.appendBigEndian(symbol)
        sendInput(message)
    }

    private func sendInput(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func request(_ frame: Frame, incremental: Bool) async throws {
        var message = Data([3, incremental ? 1 : 0, 0, 0, 0, 0])
        message.appendBigEndian(UInt16(frame.width))
        message.appendBigEndian(UInt16(frame.height))
        try await write(message)
    }

    private func read(_ size: Int) async throws -> Data {
        var result = Data()
        while result.count < size {
            try Task.checkCancellation()
            let length = min(size - result.count, 256 * 1024)
            let bytes: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: Failure.disconnected)
                    }
                }
            }
            if result.isEmpty, bytes.count == size { return bytes }
            result.append(bytes)
        }
        return result
    }

    private func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private static func response(to challenge: Data, password: String) throws -> Data {
        // VNC's DES challenge reverses the bit order within each password byte.
        let key = password.utf8.map { byte in
            let pairs = (byte & 0x55) << 1 | (byte & 0xaa) >> 1
            let nibbles = (pairs & 0x33) << 2 | (pairs & 0xcc) >> 2
            return nibbles << 4 | nibbles >> 4
        }
        guard key.count == kCCKeySizeDES else { throw Failure.authentication }
        var result = Data(count: challenge.count)
        var written = 0
        let status = challenge.withUnsafeBytes { input in
            result.withUnsafeMutableBytes { output in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode),
                        key, key.count, nil, input.baseAddress, input.count,
                        output.baseAddress, output.count, &written)
            }
        }
        guard status == kCCSuccess, written == challenge.count else { throw Failure.authentication }
        return result
    }

    private struct Frame {
        let width: Int
        let height: Int
        var bytes: Data

        init(width: Int, height: Int) throws {
            guard (1...16384).contains(width), (1...16384).contains(height),
                  width * height <= 48_000_000 else { throw Failure.desktopSize }
            self.width = width
            self.height = height
            bytes = Data(count: width * height * 4)
        }

        mutating func replace(x: Int, y: Int, rows: Int, rowBytes: Int, pixels: UnsafeRawBufferPointer) {
            let stride = width * 4
            bytes.withUnsafeMutableBytes { destination in
                for row in 0..<rows {
                    destination.baseAddress!.advanced(by: (y + row) * stride + x * 4)
                        .copyMemory(from: pixels.baseAddress!.advanced(by: row * rowBytes), byteCount: rowBytes)
                }
            }
        }

        func image() throws -> CGImage {
            let format = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
            guard let provider = CGDataProvider(data: bytes as CFData),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format,
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { throw Failure.protocolError }
            return image
        }
    }
}

private extension Data {
    func uint16(at index: Int) -> UInt16 {
        UInt16(self[index]) << 8 | UInt16(self[index + 1])
    }

    func uint32(at index: Int) -> UInt32 {
        UInt32(uint16(at: index)) << 16 | UInt32(uint16(at: index + 2))
    }

    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
