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

    /// Under its title in Settings.
    var caption: String {
        switch self {
        case .echoSuppression: "Keeps the game’s sound out of your microphone."
        case .voiceIsolation: "Removes the noise around you."
        case .automaticGain: "Keeps your voice at an even volume."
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
