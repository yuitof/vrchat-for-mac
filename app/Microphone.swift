// SPDX-License-Identifier: MIT

import Foundation

/// What the VMM does to the microphone before the game hears it (ADR-0050, audio/src/voice.rs).
struct MicrophoneSettings: Equatable {
    /// The VMM accepts the same ranges.
    static let gateRange = -70.0...(-20.0)
    static let gainRange = -20.0...20.0

    var isolation = true
    var gate = true
    /// The level in dBFS below which the microphone is silent.
    var gateLevel = -50.0
    var gain = 0.0

    private static let keys = (isolation: "voiceIsolation", gate: "noiseGate",
                               gateLevel: "noiseGateLevel", gain: "microphoneGain")

    /// The saved settings. As with the other settings, a default value is stored as no value.
    static func load(from preferences: UserDefaults) -> Self {
        var settings = Self()
        settings.isolation = preferences.object(forKey: keys.isolation) as? Bool ?? settings.isolation
        settings.gate = preferences.object(forKey: keys.gate) as? Bool ?? settings.gate
        settings.gateLevel = level(preferences.object(forKey: keys.gateLevel), in: gateRange) ?? settings.gateLevel
        settings.gain = level(preferences.object(forKey: keys.gain), in: gainRange) ?? settings.gain
        return settings
    }

    func save(to preferences: UserDefaults) {
        let standard = Self()
        func store<Value: Equatable>(_ key: String, _ value: Value, default defaultValue: Value) {
            preferences.set(value == defaultValue ? nil : value, forKey: key)
        }
        store(Self.keys.isolation, isolation, default: standard.isolation)
        store(Self.keys.gate, gate, default: standard.gate)
        store(Self.keys.gateLevel, gateLevel, default: standard.gateLevel)
        store(Self.keys.gain, gain, default: standard.gain)
    }

    private static func level(_ value: Any?, in range: ClosedRange<Double>) -> Double? {
        guard let value = value as? Double, value.isFinite else { return nil }
        return min(max(value.rounded(), range.lowerBound), range.upperBound)
    }

    fileprivate var text: String {
        """
        isolation \(isolation ? "on" : "off")
        gate \(gate ? String(Int(gateLevel)) : "off")
        gain \(Int(gain))

        """
    }
}

/// The file through which a running VMM learns of new microphone settings.
final class MicrophoneSettingsFile {
    private let directory: URL
    private var url: URL { directory.appending(path: "settings") }
    var path: String { url.path }

    init(_ settings: MicrophoneSettings) throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "vfm-microphone-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try write(settings)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func write(_ settings: MicrophoneSettings) throws {
        try Data(settings.text.utf8).write(to: url, options: .atomic)
    }
}
