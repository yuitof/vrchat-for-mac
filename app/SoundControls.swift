// SPDX-License-Identifier: MIT
//
// The microphone's settings (ADR-0050, ADR-0053). The Settings window has a vertical slider with the sound in it beside
// the switches. The game window has a field of its own for them (SoundField.swift).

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

/// Its symbol, such as a sound with its fading echo, or an A for automatic that goes up and down, as large as the game window's other icons.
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
        case .automaticGain:
            // Not a microphone: with a line through it, it would say that nobody hears you.
            HStack(spacing: 1.6) {
                Text("A").font(.system(size: 14, weight: .bold, design: .rounded))
                VStack(spacing: 2.6) {
                    Image(systemName: "chevron.up")
                    Image(systemName: "chevron.down")
                }
                .font(.system(size: 6.5, weight: .bold))
            }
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

/// One row with all of the microphone's settings, in the Settings window.
struct MicrophoneRow: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        HStack(spacing: 20) {
            VStack(spacing: 6) {
                MicrophoneSlider(audio: $draft.audio)
                    .frame(height: 150)
                    .background(.primary.opacity(0.12), in: Capsule())
                HStack(spacing: 4) {
                    Text("Gain").foregroundStyle(.secondary)
                    Text(draft.audio.automaticGain ? "Auto" : AudioSettings.text(draft.audio.gain, isChange: true)).modifier(RollingNumber(value: draft.audio.gain))
                }
                .font(.system(size: 11, weight: .medium))
                .fixedSize()
                .frame(width: MicrophoneSlider.width)
                .accessibilityHidden(true)
            }
            // The gate's level is beside it.
            .padding(.leading, 56)
            VStack(spacing: 0) {
                ForEach(MicrophoneEffect.allCases) { effect in
                    if effect != MicrophoneEffect.allCases.first {
                        Rectangle().fill(.primary.opacity(0.12)).frame(height: 1).accessibilityHidden(true)
                    }
                    MicrophoneSwitch(effect: effect, isOn: $draft.audio[dynamicMember: effect.setting])
                }
            }
        }
        .padding(.vertical, 12)
    }
}

private struct MicrophoneSwitch: View {
    let effect: MicrophoneEffect
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(effect.title)
            Spacer(minLength: 0)
            Toggle(effect.title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .frame(maxHeight: .infinity)
        .help(effect.help)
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

/// The gain, as a vertical slider in whole dB. The sound now fills it too, up to a sharp edge of its own, and is
/// dimmer than the setting. The noise gate's level is a thin line across it, on the scale of the sound. The one that
/// the pointer is close to has a round thumb. Whoever uses it gives it its height and the empty capsule behind it.
struct MicrophoneSlider: View {
    /// As thick as in the macOS display for volume and brightness.
    static let width: CGFloat = 4
    /// How far beside the slider the pointer can take it.
    private static let reach: CGFloat = 12
    private static let range = AudioSettings.gainRange
    /// Beside the slider, in dB.
    private static let marks = Array(stride(from: range.lowerBound, through: range.upperBound, by: 10))
    /// Of the sound, in dBFS.
    private static let scale = -80.0...0

    private enum Part { case fill, line }

    @Binding var audio: AudioSettings
    /// What the pointer moves.
    @State private var held: Part?
    /// From the fill's edge, or from the line, to the pointer.
    @State private var grip: CGFloat = 0
    /// The gate's level before that.
    @State private var heldLevel = 0
    /// What a press would take.
    @State private var pointed = Part.fill
    @State private var showsThumb = false
    @GestureState private var isDragging = false
    @Environment(\.audioLevels) private var levels
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            ZStack(alignment: .bottom) {
                Color.clear
                Rectangle().fill(Color.accentColor.opacity(0.96)).frame(height: filled * height)
                sound(height: height)
            }
            .clipShape(Capsule())
            .overlay(alignment: .top) { marks(height: height) }
            .overlay(alignment: .top) { line.offset(y: y(of: .line, height) - 10) }
            .overlay { thumb(.fill, height) }
            .overlay { thumb(.line, height) }
            .contentShape(Rectangle().inset(by: -Self.reach))
            .gesture(drag(height))
            .onContinuousHover { phase in
                // During a drag the thumb stays where it is.
                guard held == nil, NSEvent.pressedMouseButtons == 0 else { return }
                if case .active(let point) = phase { follow(point, height) } else { showsThumb = false }
            }
        }
        .frame(width: Self.width)
        .onChange(of: isDragging) { if !isDragging { held = nil } }
        .focusable(interactions: .activate)
        .onMoveCommand { direction in
            guard !audio.automaticGain else { return }
            if direction == .up { audio.gain = min(audio.gain + 1, Self.range.upperBound) }
            if direction == .down { audio.gain = max(audio.gain - 1, Self.range.lowerBound) }
        }
        .help("Microphone gain: makes your voice louder or quieter in the game only.\n\nThe bright part is the gain. The dimmer one is your voice now, and is fainter below the line, where the noise gate keeps the microphone silent. Raise the line until people around you are no longer heard. Lower it if your own words are cut off. At the bottom, the gate is off.")
        .animation(movement, value: audio.gain)
        .animation(movement, value: audio.gatePlace)
        .accessibilityRepresentation {
            VStack {
                if !audio.automaticGain { LevelRepresentation(title: "Gain", value: $audio.gain, range: Self.range, isChange: true) }
                GateRepresentation(audio: $audio)
            }
        }
    }

    /// By the gain that is set, if it is.
    private var filled: CGFloat { audio.automaticGain ? 0 : Self.part(audio.gain) }

    private var movement: Animation? {
        reducesMotion ? nil : .interactiveSpring(response: held == nil ? 0.35 : 0.1, dampingFraction: 0.86)
    }

    /// How much of the slider a gain or a level fills, from 0 to 1.
    private static func part(_ gain: Int) -> CGFloat { CGFloat(gain - range.lowerBound) / CGFloat(range.count - 1) }
    private static func part(_ level: Double) -> CGFloat {
        (min(max(level, scale.lowerBound), scale.upperBound) - scale.lowerBound) / (scale.upperBound - scale.lowerBound)
    }

    /// Down from the slider's top.
    private func y(of part: Part, _ height: CGFloat) -> CGFloat {
        (1 - (part == .line ? Self.part(Double(audio.gatePlace)) : filled)) * height
    }

    /// Brighter up to the setting.
    private func marks(height: CGFloat) -> some View {
        ZStack {
            ForEach(Self.marks, id: \.self) { mark in
                Capsule()
                    .fill(Color.primary.opacity(!audio.automaticGain && mark <= audio.gain ? 0.9 : 0.4))
                    .frame(width: 5, height: 2)
                    // Those at the ends stay beside the slider.
                    .position(x: Self.width / 2 + 10, y: min(max((1 - Self.part(mark)) * height, 1), height - 1))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func sound(height: CGFloat) -> some View {
        // Nothing moves without a virtual machine.
        TimelineView(.animation(minimumInterval: 1 / 60, paused: levels == nil)) { _ in
            let now = levels?.microphone?.input, isHeard = !audio.gate || Double(audio.gateLevel) < now ?? 0
            let top = height * (now.map(Self.part) ?? 0), covered = min(top, filled * height)
            // Dimmer than the setting, whose edge can be seen through it.
            VStack(spacing: 0) {
                Rectangle().fill(Color.accentColor.opacity(isHeard ? 0.3 : 0.15)).frame(height: top - covered)
                Rectangle().fill(.black.opacity(isHeard ? 0.22 : 0.1)).frame(height: covered)
            }
        }
        .accessibilityHidden(true)
    }

    private var line: some View {
        Rectangle()
            .fill(Color.primary.opacity(audio.gate ? 0.8 : 0.4))
            .frame(width: Self.width, height: 2)
            .frame(height: 20)
            .overlay(alignment: .leading) {
                VStack(alignment: .trailing, spacing: 0) {
                    Text("Gate").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    Text(audio.gateText)
                        .font(.system(size: 12, weight: .medium))
                        .modifier(RollingNumber(value: audio.gateLevel))
                }
                .fixedSize()
                .alignmentGuide(.leading) { $0[.trailing] + 6 }
            }
    }

    /// The setting and the line have one each, of which at most one shows. They come and go where they are.
    private func thumb(_ part: Part, _ height: CGFloat) -> some View {
        let isShown = showsThumb && (held ?? pointed) == part, isHeld = held == part
        return Circle()
            .fill(.white.opacity(isHeld ? 0.25 : 1))
            .overlay { Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1) }
            // For a light window.
            .overlay { Circle().stroke(.black.opacity(isHeld ? 0.3 : 0), lineWidth: 0.5) }
            .shadow(color: .black.opacity(isHeld ? 0 : 0.35), radius: 3, y: 1)
            .frame(width: 20, height: 20)
            .opacity(isShown ? 1 : 0)
            .animation(.easeOut(duration: 0.15), value: isShown)
            .animation(.easeOut(duration: 0.15), value: isHeld)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .position(x: Self.width / 2, y: min(max(y(of: part, height), Self.width / 2), height - Self.width / 2))
            .transaction { $0.animation = nil }
    }

    /// How close to the center of a thumb the pointer has to be.
    private static let near: CGFloat = 14

    private func follow(_ point: CGPoint, _ height: CGFloat) {
        pointed = part(at: point, height)
        showsThumb = abs(point.y - y(of: pointed, height)) < Self.near && abs(point.x - Self.width / 2) <= Self.width / 2 + Self.reach
    }

    /// What a press takes: the line if it is there and closer than the fill's edge, or else the fill.
    private func part(at point: CGPoint, _ height: CGFloat) -> Part {
        guard !audio.automaticGain else { return .line }
        let distance = abs(point.y - y(of: .line, height))
        return distance < Self.near && distance < abs(point.y - y(of: .fill, height)) ? .line : .fill
    }

    private func drag(_ height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { drag in
                if held == nil {
                    let start = drag.startLocation, part = part(at: start, height)
                    let offset = start.y - y(of: part, height)
                    // Elsewhere the fill comes to the pointer.
                    grip = abs(offset) < Self.near ? offset : 0
                    (pointed, held, showsThumb) = (part, part, true)
                    heldLevel = audio.gateLevel
                }
                move(to: drag.location.y - grip, height)
            }
            .onEnded { drag in
                move(to: drag.location.y - grip, height)
                held = nil
                follow(drag.location, height)
            }
    }

    private func move(to y: CGFloat, _ height: CGFloat) {
        let part = 1 - y / height
        switch held {
        case .fill:
            let steps = (min(max(part, 0), 1) * CGFloat(Self.range.count - 1)).rounded()
            let new = Self.range.lowerBound + Int(steps)
            guard new != audio.gain else { return }
            audio.gain = new
            if Self.marks.contains(new) { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        case .line:
            let level = Self.scale.lowerBound + part * (Self.scale.upperBound - Self.scale.lowerBound)
            audio.moveGate(to: Int(level.rounded()), keeping: heldLevel)
        case nil:
            break
        }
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

private struct AudioLevelsKey: EnvironmentKey {
    static let defaultValue: AudioLevels? = nil
}

extension EnvironmentValues {
    /// Of the running virtual machine.
    var audioLevels: AudioLevels? {
        get { self[AudioLevelsKey.self] }
        set { self[AudioLevelsKey.self] = newValue }
    }
}
