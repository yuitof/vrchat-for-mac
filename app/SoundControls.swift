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
            "Silences the microphone while it is quieter than the gate level, the line across the slider."
        case .automaticGain:
            "Makes a quiet voice louder and a loud one quieter, so that others always hear you about as loud. Turn it off to set the gain yourself."
        }
    }
}

/// Its symbol, a sound with its fading echo or a voice, as large as the game window's other icons.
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
        case .automaticGain: Image(systemName: "wand.and.sparkles")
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
    /// Below the lowest level is a place where the noise gate is off.
    static let gateOff = gateRange.lowerBound - 6

    /// Where the gate's line is, in dBFS.
    var gatePlace: Int { gate ? gateLevel : Self.gateOff }
    var gateText: String { gate ? Self.text(gateLevel, isChange: false) : "Off" }

    /// Moves the line to PLACE. KEPT is the level for when it is off.
    mutating func moveGate(to place: Int, keeping kept: Int) {
        let range = Self.gateRange, turnsOn = place > (Self.gateOff + range.lowerBound) / 2
        let level = turnsOn ? min(max(place, range.lowerBound), range.upperBound) : kept
        guard level != gateLevel || turnsOn != gate else { return }
        if turnsOn != gate || turnsOn && level == AudioSettings().gateLevel {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        (gateLevel, gate) = (level, turnsOn)
    }
}

/// What assistive apps get in place of a drawn control.
struct LevelRepresentation: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let isChange: Bool

    var body: some View {
        Slider(value: Binding { Double(value) } set: { value = Int($0.rounded()) },
               in: Double(range.lowerBound)...Double(range.upperBound), step: 1) { Text(title) }
            .accessibilityValue(AudioSettings.text(value, isChange: isChange))
    }
}

struct GateRepresentation: View {
    @Binding var audio: AudioSettings

    var body: some View {
        LevelRepresentation(title: "Gate level", value: $audio.gateLevel, range: AudioSettings.gateRange, isChange: false)
            .disabled(!audio.gate)
        Toggle(MicrophoneEffect.noiseGate.title, isOn: $audio.gate)
    }
}
