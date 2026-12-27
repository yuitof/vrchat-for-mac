// SPDX-License-Identifier: MIT

import Foundation

/// The game's volume on this Mac, and what the VMM does to the microphone before the game hears it
/// (ADR-0050, audio/src/settings.rs).
struct AudioSettings: Codable, Equatable {
    /// In whole dB. The VMM accepts the same ranges.
    static let gainRange = -20...20
    /// Of the gate's level, the automatic gain's target and the sound that the game window shows, in dBFS. Each of the 12 dots
    /// is 8 dB over the one under it.
    static let levelRange = -88.0...0
    /// From one mark of their sliders to the next, in dB. They are always on a mark.
    static let mark = 0.5
    static func atMark(_ level: Double) -> Double { (level / mark).rounded() * mark }

    /// The game's output.
    var volume = 0
    /// The other settings are for the microphone.
    var echoSuppression = true
    var isolation = true
    var gate = true
    /// The level in dBFS below which the microphone is silent.
    var gateLevel = -50.0
    /// Follows how loud the voice is (ADR-0055). GAIN is then not used.
    var automaticGain = true
    var gain = 0
    /// How loud the automatic gain makes the voice, in dBFS.
    var target = -18.0

    var isValid: Bool {
        Self.gainRange ~= volume && Self.levelRange ~= gateLevel && Self.gainRange ~= gain
            && Self.levelRange ~= target
    }

    /// A level or a change of one, such as "−50 dB" and "+6 dB".
    static func text(_ decibels: Int, isChange: Bool) -> String { "\(number(decibels, isChange: isChange)) dB" }

    static func text(_ level: Double) -> String {
        "\(level < 0 ? "−" : "")\(abs(level).formatted(.number.precision(.fractionLength(0...1)))) dB"
    }

    static func number(_ decibels: Int, isChange: Bool) -> String {
        decibels < 0 ? "−\(-decibels)" : isChange && decibels > 0 ? "+\(decibels)" : "\(decibels)"
    }

    private static let keys = (volume: "gameVolume", echoSuppression: "echoSuppression", isolation: "voiceIsolation",
                               gate: "noiseGate", gateLevel: "noiseGateLevel", automaticGain: "automaticGain", gain: "microphoneGain",
                               target: "automaticGainTarget")

    /// The saved settings. As with the other settings, a default value is stored as no value.
    static func load(from preferences: UserDefaults) -> Self {
        var settings = Self()
        settings.volume = level(preferences.object(forKey: keys.volume), in: gainRange) ?? settings.volume
        settings.echoSuppression = preferences.object(forKey: keys.echoSuppression) as? Bool ?? settings.echoSuppression
        settings.isolation = preferences.object(forKey: keys.isolation) as? Bool ?? settings.isolation
        settings.gate = preferences.object(forKey: keys.gate) as? Bool ?? settings.gate
        settings.gateLevel = level(preferences.object(forKey: keys.gateLevel)) ?? settings.gateLevel
        settings.automaticGain = preferences.object(forKey: keys.automaticGain) as? Bool ?? settings.automaticGain
        settings.gain = level(preferences.object(forKey: keys.gain), in: gainRange) ?? settings.gain
        settings.target = level(preferences.object(forKey: keys.target)) ?? settings.target
        return settings
    }

    func save(to preferences: UserDefaults) {
        let standard = Self()
        func store<Value: Equatable>(_ key: String, _ value: Value, default defaultValue: Value) {
            preferences.set(value == defaultValue ? nil : value, forKey: key)
        }
        store(Self.keys.volume, volume, default: standard.volume)
        store(Self.keys.echoSuppression, echoSuppression, default: standard.echoSuppression)
        store(Self.keys.isolation, isolation, default: standard.isolation)
        store(Self.keys.gate, gate, default: standard.gate)
        store(Self.keys.gateLevel, gateLevel, default: standard.gateLevel)
        store(Self.keys.automaticGain, automaticGain, default: standard.automaticGain)
        store(Self.keys.gain, gain, default: standard.gain)
        store(Self.keys.target, target, default: standard.target)
    }

    private static func level(_ value: Any?) -> Double? {
        guard let value = value as? Double, value.isFinite else { return nil }
        return min(max(atMark(value), levelRange.lowerBound), levelRange.upperBound)
    }

    private static func level(_ value: Any?, in range: ClosedRange<Int>) -> Int? {
        guard let value = value as? Double, value.isFinite else { return nil }
        return Int(min(max(value.rounded(), Double(range.lowerBound)), Double(range.upperBound)))
    }

    fileprivate var text: String {
        """
        volume \(volume)
        echo \(echoSuppression ? "on" : "off")
        isolation \(isolation ? "on" : "off")
        gate \(gate ? String(gateLevel) : "off")
        gain \(automaticGain ? "auto" : String(gain))
        target \(target)

        """
    }
}

/// The file through which a running VMM learns of new audio settings, and the one for the microphone's levels.
final class AudioSettingsFile {
    private let directory: URL
    private var url: URL { directory.appending(path: "settings") }
    var path: String { url.path }
    var levelsPath: String { directory.appending(path: "levels").path }
    private(set) var levels: AudioLevels?

    init(_ settings: AudioSettings) throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "vfm-audio-settings-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try write(settings)
            try Data(count: AudioLevels.byteCount).write(to: URL(fileURLWithPath: levelsPath))
            levels = AudioLevels(path: levelsPath)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func write(_ settings: AudioSettings) throws {
        try Data(settings.text.utf8).write(to: url, options: .atomic)
    }
}
