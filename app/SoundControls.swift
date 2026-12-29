// SPDX-License-Identifier: MIT
//
// The microphone's switches in Settings (ADR-0050, ADR-0069).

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
        case .voiceIsolation: "Voice Isolation"
        case .automaticGain: "Automatically adjust volume"
        }
    }

    /// The line under the title.
    var summary: String {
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
