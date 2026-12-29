// SPDX-License-Identifier: MIT
//
// The microphone's settings (ADR-0050, ADR-0053). The game window has a
// field for them (SoundField.swift).

import SwiftUI

/// What the VMM can do to the microphone's sound, in the order of Settings.
enum MicrophoneEffect: CaseIterable, Identifiable {
    case echoSuppression, voiceIsolation, automaticGain

    var id: Self { self }

    var setting: WritableKeyPath<AudioSettings, Bool> {
        switch self {
        case .echoSuppression: \.echoSuppression
        case .voiceIsolation: \.isolation
        case .automaticGain: \.automaticGain
        }
    }

    var title: String {
        switch self {
        case .echoSuppression: "Echo suppression"
        case .voiceIsolation: "Voice isolation"
        case .automaticGain: "Automatic gain"
        }
    }

    var help: String {
        switch self {
        case .echoSuppression:
            "Removes the game’s sound from the microphone, so that others do not hear themselves through your speakers."
        case .voiceIsolation:
            "Removes background noise such as fans and typing, and makes distant voices quieter. Your voice reaches the game about 0.06 seconds later."
        case .automaticGain:
            "Makes a quiet voice louder and a loud one quieter, so that others always hear you about as loud."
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
