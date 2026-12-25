// SPDX-License-Identifier: MIT

import Darwin

/// The microphone's levels while the game uses it, from a page that the VMM writes (audio/src/levels.rs).
/// The launcher's Settings window and the game window's sidebar read it (ADR-0052).
final class AudioLevels {
    static let byteCount = 16
    private let page: UnsafeMutableRawPointer

    init?(path: String) {
        let file = open(path, O_RDONLY | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var status = stat()
        guard fstat(file, &status) == 0, status.st_size >= Self.byteCount,
              let page = mmap(nil, Self.byteCount, PROT_READ, MAP_SHARED, file, 0), page != MAP_FAILED else { return nil }
        self.page = page
    }

    deinit { munmap(page, Self.byteCount) }

    /// In dBFS: what the noise gate compares with its level, and what the game gets. Nil while the game does
    /// not use the microphone.
    var current: (input: Double, output: Double)? {
        let written = page.load(fromByteOffset: 8, as: UInt64.self), now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard written <= now, now - written < 300_000_000 else { return nil }
        let input = page.load(as: Float.self), output = page.load(fromByteOffset: 4, as: Float.self)
        return input.isFinite && output.isFinite ? (Double(input), Double(output)) : nil
    }
}
