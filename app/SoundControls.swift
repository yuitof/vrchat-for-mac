// SPDX-License-Identifier: MIT
//
// The microphone's settings (ADR-0050, ADR-0053). The game window has a
// field for them (SoundField.swift).

import SwiftUI

/// What the VMM can do to the microphone's sound, in the order of Settings.
enum MicrophoneEffect: CaseIterable, Identifiable {
    case echoSuppression, voiceIsolation, noiseGate, automaticGain

    var id: Self { self }

    var setting: WritableKeyPath<AudioSettings, Bool> {
        switch self {
        case .echoSuppression: \.echoSuppression
        case .voiceIsolation: \.isolation
        case .noiseGate: \.gate
        case .automaticGain: \.automaticGain
        }
    }

    var title: String {
        switch self {
        case .echoSuppression: "Echo suppression"
        case .voiceIsolation: "Voice isolation"
        case .noiseGate: "Noise gate"
        case .automaticGain: "Automatic gain"
        }
    }

    var help: String {
        switch self {
        case .echoSuppression:
            "Removes the game’s sound from the microphone, so that others do not hear themselves through your speakers."
        case .voiceIsolation:
            "Removes background noise such as fans and typing, and makes distant voices quieter. Your voice reaches the game about 0.06 seconds later."
        case .noiseGate:
            "Silences the microphone while it is quieter than the gate level, the red line."
        case .automaticGain:
            "Makes a quiet voice louder and a loud one quieter, so that others always hear you about as loud. The right slider sets how loud."
        }
    }
}

/// Its symbol, such as a sound with its fading echo or a voice, as large as the game window's other icons.
struct MicrophoneEffectSymbol: View {
    let effect: MicrophoneEffect

    var body: some View {
        switch effect {
        case .echoSuppression:
            HStack(spacing: 1.4) {
                bars([5, 12, 7.5])
                bars([3.5, 7.5, 4.5]).opacity(0.5)
            }
        case .voiceIsolation: Image(systemName: "person.wave.2.fill").font(.system(size: 12, weight: .semibold))
        case .noiseGate: Image(systemName: "door.left.hand.closed")
        case .automaticGain: Image(systemName: "waveform")
        }
    }

    private func bars(_ heights: [CGFloat]) -> some View {
        ForEach(heights, id: \.self) { Capsule().frame(width: 1.7, height: $0) }
    }
}

/// The line through a symbol for something that is off, from the top left. As in SF Symbols, the symbol is cut away on
/// both sides of it, which leaves a small gap.
struct Slash: ViewModifier {
    /// How much of it is there, from 0 to 1.
    let part: Double

    func body(content: Content) -> some View {
        content
            .overlay { Line().trim(from: 0, to: part).stroke(style: .init(lineWidth: 4, lineCap: .butt)).blendMode(.destinationOut) }
            .compositingGroup()
            .overlay { Line().trim(from: 0, to: part).stroke(style: .init(lineWidth: 1.3, lineCap: .round)).opacity(part > 0 ? 1 : 0) }
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path {
                $0.move(to: CGPoint(x: rect.midX - 6.5, y: rect.midY - 6.5))
                $0.addLine(to: CGPoint(x: rect.midX + 6.5, y: rect.midY + 6.5))
            }
        }
    }
}

extension AudioSettings {
    /// Below the lowest level is a place where the gate is off. The automatic gain is off there too, and at the gate's level:
    /// a target there would be a voice that the gate silences.
    static let offStep = 6.0, off = levelRange.lowerBound - offStep

    /// Where the gate's line is, in dBFS.
    var gatePlace: Double { gate ? gateLevel : Self.off }
    /// Where the automatic gain's target is, in dBFS.
    var targetPlace: Double { automaticGain ? target : gatePlace }

    /// Moves the line to PLACE. KEPT is the level for when it is off, halfway to the place under all levels.
    mutating func moveGate(to place: Double, keeping kept: Double) {
        gate = place > Self.levelRange.lowerBound - Self.offStep / 2
        gateLevel = gate ? Self.level(place) : kept
    }

    /// Moves the automatic gain's target in the same way.
    mutating func moveTarget(to place: Double, keeping kept: Double) {
        automaticGain = place > (gate ? gateLevel : Self.levelRange.lowerBound - Self.offStep / 2)
        target = automaticGain ? Self.level(place) : kept
    }

    mutating func turnGate(on isOn: Bool) {
        gate = isOn
        if isOn, automaticGain { separate() }
    }

    mutating func turnAutomaticGain(on isOn: Bool) {
        automaticGain = isOn
        if isOn, gate { separate() }
    }

    /// With both on, the target is above the gate's level.
    private mutating func separate() {
        gateLevel = min(gateLevel, Self.levelRange.upperBound - Self.mark)
        target = max(target, gateLevel + Self.mark)
    }

    private static func level(_ place: Double) -> Double { min(max(place, levelRange.lowerBound), levelRange.upperBound) }
}

/// What assistive apps get in place of a drawn control.
struct LevelRepresentation: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        Slider(value: $value, in: AudioSettings.levelRange, step: 1) { Text(title) }
            .accessibilityValue(AudioSettings.text(value))
    }
}

struct GateRepresentation: View {
    @Binding var audio: AudioSettings

    var body: some View {
        LevelRepresentation(title: "Gate level", value: Binding { audio.gateLevel } set: { audio.moveGate(to: $0, keeping: $0) })
            .disabled(!audio.gate)
        Toggle(MicrophoneEffect.noiseGate.title, isOn: Binding { audio.gate } set: { audio.turnGate(on: $0) })
    }
}

struct TargetRepresentation: View {
    @Binding var audio: AudioSettings

    var body: some View {
        LevelRepresentation(title: "Loudness of your voice", value: Binding { audio.target } set: { audio.moveTarget(to: $0, keeping: $0) })
            .disabled(!audio.automaticGain)
        Toggle(MicrophoneEffect.automaticGain.title, isOn: Binding { audio.automaticGain } set: { audio.turnAutomaticGain(on: $0) })
    }
}
