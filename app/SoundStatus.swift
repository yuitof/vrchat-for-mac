// SPDX-License-Identifier: MIT
//
// The icon of the game window's sound button (ADR-0052). Like the status icon of iPhone Duo, it is one
// circle with a different shape for each thing: the ring is the game's volume, the microphone in it fills
// with the gain, and the dots that close the ring are lit for the microphone's effects that are on.

import SwiftUI

struct SoundStatus: View {
    let audio: AudioSettings
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private static let diameter: CGFloat = 24
    private static let line: CGFloat = 2.2
    private static let unlit = 0.3

    /// The same in words.
    static func summary(_ audio: AudioSettings) -> String {
        let effects = MicrophoneEffect.allCases.map { effect in
            let isOn = audio[keyPath: effect.setting]
            let level = effect == .noiseGate && isOn ? ", \(AudioSettings.text(audio.gateLevel, isChange: false))" : ""
            return "\(effect.title): \(isOn ? "on" : "off")\(level)"
        }
        return (["Game volume: \(AudioSettings.text(audio.volume, isChange: true))",
                 "Gain: \(AudioSettings.text(audio.gain, isChange: true))"] + effects).joined(separator: "\n")
    }

    /// 0 at the least, 1 at the most.
    private func part(_ change: Int) -> CGFloat {
        CGFloat(change - AudioSettings.gainRange.lowerBound) / CGFloat(AudioSettings.gainRange.count - 1)
    }

    var body: some View {
        ZStack {
            Ring(part: 1).stroke(style: .init(lineWidth: Self.line, lineCap: .round)).opacity(Self.unlit)
            Ring(part: part(audio.volume)).stroke(style: .init(lineWidth: Self.line, lineCap: .round))
                // A round end would be a dot.
                .opacity(audio.volume == AudioSettings.gainRange.lowerBound ? 0 : 1)
            Microphone(part: part(audio.gain), unlit: Self.unlit).offset(y: -0.75)
            ForEach(Array(MicrophoneEffect.allCases.enumerated()), id: \.offset) { index, effect in
                Circle()
                    .frame(width: 3, height: 3)
                    .opacity(audio[keyPath: effect.setting] ? 1 : Self.unlit)
                    .offset(Self.dot(index))
            }
        }
        .frame(width: Self.diameter, height: Self.diameter)
        .animation(reducesMotion ? nil : .smooth(duration: 0.25), value: audio)
    }

    /// On the ring's circle, around its lowest point.
    private static func dot(_ index: Int) -> CGSize {
        let angle = Angle.degrees(Double(1 - index) * 26).radians, radius = (diameter - line) / 2
        return CGSize(width: -sin(angle) * radius, height: cos(angle) * radius)
    }

    /// From the lower left over the top to the lower right.
    private struct Ring: Shape {
        var part: CGFloat
        var animatableData: CGFloat {
            get { part }
            set { part = newValue }
        }

        func path(in rect: CGRect) -> Path {
            Path {
                $0.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: (rect.width - line) / 2,
                          startAngle: .degrees(141), endAngle: .degrees(141 + 258 * Double(part)), clockwise: false)
            }
        }
    }

    private struct Microphone: View {
        let part: CGFloat
        let unlit: Double

        var body: some View {
            ZStack(alignment: .top) {
                Capsule().fill(.foreground.opacity(unlit))
                    .overlay(alignment: .bottom) { Rectangle().frame(height: 8.5 * part) }
                    .clipShape(Capsule())
                    .frame(width: 5, height: 8.5)
                    .frame(width: 9)
                Stand().stroke(style: .init(lineWidth: 1.3, lineCap: .round)).frame(width: 9, height: 13)
            }
        }
    }

    /// The bow under the microphone's head, and its foot.
    private struct Stand: Shape {
        func path(in rect: CGRect) -> Path {
            Path {
                let radius = rect.width / 2 - 0.4, center = CGPoint(x: rect.midX, y: 6)
                $0.addArc(center: center, radius: radius, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
                $0.move(to: CGPoint(x: rect.midX, y: center.y + radius))
                $0.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - 0.7))
            }
        }
    }
}
