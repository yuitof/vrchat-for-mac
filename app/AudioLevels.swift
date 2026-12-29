// SPDX-License-Identifier: MIT

import Darwin

/// The microphone's and the game's levels while they are used, from a page that the VMM writes
/// (audio/src/levels.rs). The launcher's Settings window and the game window's sidebar read it (ADR-0053).
final class AudioLevels {
    /// In dBFS: before and after what the sliders do to the sound.
    struct Meter {
        let input: Double
        let output: Double
    }

    /// Bands of the same musical width from 80 Hz to 10 kHz, lowest first (audio/src/spectrum.rs).
    static let bandCount = 113
    private static let spectrumOffset = 32
    private static let spectrumSize = bandCount * MemoryLayout<Float>.size
    static let byteCount = spectrumOffset + 2 * spectrumSize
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

    /// Nil while the game does not listen.
    var microphone: Meter? { meter(at: 0) }
    /// Nil while nothing plays.
    var game: Meter? { meter(at: 16) }

    /// How loud each band is in the microphone's sound as the game gets it, in dBFS: in the last 43 ms, and in the last 171 ms.
    /// Nil while the game does not listen.
    var spectra: (short: [Double], long: [Double])? {
        guard microphone != nil else { return nil }
        return (spectrum(at: Self.spectrumOffset), spectrum(at: Self.spectrumOffset + Self.spectrumSize))
    }

    private func spectrum(at offset: Int) -> [Double] {
        (0..<Self.bandCount).map {
            let level = page.load(fromByteOffset: offset + $0 * MemoryLayout<Float>.size, as: Float.self)
            return level.isFinite ? Double(level) : -.greatestFiniteMagnitude
        }
    }

    private func meter(at offset: Int) -> Meter? {
        let written = page.load(fromByteOffset: offset + 8, as: UInt64.self), now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard written <= now, now - written < 300_000_000 else { return nil }
        let input = page.load(fromByteOffset: offset, as: Float.self)
        let output = page.load(fromByteOffset: offset + 4, as: Float.self)
        return input.isFinite && output.isFinite ? Meter(input: Double(input), output: Double(output)) : nil
    }
}
