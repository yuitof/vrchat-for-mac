// SPDX-License-Identifier: MIT
//
// The sound's vertical sliders with its levels in them, and the microphone's settings (ADR-0050, ADR-0053).
// The game window has the sliders under its buttons, and Settings has the microphone's beside its switches.

import SwiftUI

/// What the VMM can do to the microphone's sound, in the order of the dots in the game window's sound button.
enum MicrophoneEffect: CaseIterable, Identifiable {
    case echoSuppression, voiceIsolation, noiseGate

    var id: Self { self }

    var setting: WritableKeyPath<AudioSettings, Bool> {
        switch self {
        case .echoSuppression: \.echoSuppression
        case .voiceIsolation: \.isolation
        case .noiseGate: \.gate
        }
    }

    var title: String {
        switch self {
        case .echoSuppression: "Echo suppression"
        case .voiceIsolation: "Voice isolation"
        case .noiseGate: "Noise gate"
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
        }
    }
}

/// Its symbol, from sound in front of a wall or from a voice.
struct MicrophoneEffectSymbol: View {
    let effect: MicrophoneEffect

    var body: some View {
        switch effect {
        case .echoSuppression:
            HStack(spacing: 1.5) {
                Image(systemName: "wave.3.right").font(.system(size: 14, weight: .semibold))
                Capsule().frame(width: 2, height: 16)
            }
        case .voiceIsolation: Image(systemName: "person.wave.2.fill").font(.system(size: 16, weight: .medium))
        case .noiseGate: Image(systemName: "door.left.hand.closed").font(.system(size: 16, weight: .medium))
        }
    }
}

/// One row with all of the microphone's settings.
struct MicrophoneRow: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        HStack(spacing: 20) {
            VStack(spacing: 6) {
                MicrophoneSlider(audio: $draft.audio, showsGateLevel: true)
                    .frame(height: 150)
                    .background(.primary.opacity(0.12), in: Capsule())
                HStack(spacing: 4) {
                    Text("Gain").foregroundStyle(.secondary)
                    Text(AudioSettings.text(draft.audio.gain, isChange: true)).modifier(RollingNumber(value: draft.audio.gain))
                }
                .font(.system(size: 11, weight: .medium))
                .fixedSize()
                .frame(width: SoundSlider.width)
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
    @Environment(\.usesGlassControls) private var usesGlassControls

    var body: some View {
        HStack(spacing: 8) {
            Text(effect.title)
            Spacer(minLength: 0)
            Toggle(effect.title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(usesGlassControls ? .green : nil)
        }
        .frame(maxHeight: .infinity)
        .help(effect.help)
    }
}

/// The gain, crossed by the noise gate's level.
struct MicrophoneSlider: View {
    @Binding var audio: AudioSettings
    /// Always, not only while the pointer is on the line.
    var showsGateLevel = false
    @Environment(\.audioLevels) private var levels

    var body: some View {
        SoundSlider(title: "Gain", symbol: "mic.fill",
                    help: "Microphone gain: makes your voice louder or quieter in the game only.\n\nThe color shows your voice now. It is gray below the line, where the noise gate keeps the microphone silent. Raise the line until people around you are no longer heard. Lower it if your own words are cut off.",
                    value: $audio.gain, gate: .init(level: $audio.gateLevel, isOn: audio.gate, isLabeled: showsGateLevel),
                    isLive: levels != nil) { levels?.microphone }
    }
}

struct VolumeSlider: View {
    @Binding var audio: AudioSettings
    @Environment(\.audioLevels) private var levels

    var body: some View {
        SoundSlider(title: "Game volume", symbol: "speaker.wave.2.fill",
                    help: "Game volume: makes the game louder or quieter on this Mac. The Mac’s output volume and other apps stay as they are.\n\nThe color shows the game’s sound now.",
                    value: $audio.volume, isLive: levels != nil) { levels?.game }
    }
}

/// A vertical slider for a change of level in whole dB, which fills like those in Control Center. In it is how loud
/// the sound is now: a glow up to the level that comes in and another up to the one that goes out, so that it is
/// stronger where both are. A noise gate's level is a thin line across it, on the scale of the glow. Whoever uses it
/// gives it its height and the empty capsule behind it.
struct SoundSlider: View {
    struct Gate {
        @Binding var level: Int
        let isOn: Bool
        let isLabeled: Bool
    }

    static let width: CGFloat = 44
    /// How far the gate's line goes on beside the slider.
    static let overhang: CGFloat = 4

    let title: String
    let symbol: String
    let help: String
    @Binding var value: Int
    var gate: Gate?
    /// Whether there is a sound to ask for.
    let isLive: Bool
    let levels: () -> AudioLevels.Meter?

    private enum Part { case fill, line }

    /// What the pointer moves.
    @State private var held: Part?
    /// From the fill's edge, or from the line, to the pointer.
    @State private var grip: CGFloat = 0
    @State private var hovered: Part?
    @GestureState private var isDragging = false
    /// White on glass, and like the other sliders in the Settings window.
    @Environment(\.usesGlassControls) private var usesGlassControls
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private static let range = AudioSettings.gainRange
    /// Of the glow, in dBFS.
    private static let scale = -80.0...0
    /// At the slider's foot, for the symbol.
    private static let foot: CGFloat = 40

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            ZStack(alignment: .bottom) {
                Color.clear
                Rectangle().fill(usesGlassControls ? .white.opacity(0.94) : Color.accentColor).frame(height: Self.part(value) * height)
                sound(height: height)
                foot(height: height)
            }
            .clipShape(Capsule())
            .overlay(alignment: .top) {
                if let gate { line(gate).offset(y: y(level: gate.level, height) - 10) }
            }
            .contentShape(Rectangle().inset(by: -Self.overhang))
            .gesture(drag(height))
            .onContinuousHover { phase in
                if case .active(let point) = phase { hovered = part(at: point, height) } else { hovered = nil }
            }
        }
        .frame(width: Self.width)
        .onChange(of: isDragging) { if !isDragging { held = nil } }
        .focusable(interactions: .activate)
        .onMoveCommand { direction in
            if direction == .up { value = min(value + 1, Self.range.upperBound) }
            if direction == .down { value = max(value - 1, Self.range.lowerBound) }
        }
        .help(help)
        .animation(movement, value: value)
        .animation(movement, value: gate?.level)
        .animation(.smooth(duration: 0.2), value: gate?.isOn)
        .animation(.easeOut(duration: 0.15), value: hovered)
        .animation(.easeOut(duration: 0.15), value: held)
        .accessibilityRepresentation {
            VStack {
                representation(title, value: $value, range: Self.range, isChange: true)
                if let gate {
                    representation("Gate level", value: gate.$level, range: AudioSettings.gateRange, isChange: false)
                        .disabled(!gate.isOn)
                }
            }
        }
    }

    private var movement: Animation? {
        reducesMotion ? nil : .interactiveSpring(response: held == nil ? 0.35 : 0.1, dampingFraction: 0.86)
    }

    /// How much of the slider a value or a level fills, from 0 to 1.
    private static func part(_ value: Int) -> CGFloat { CGFloat(value - range.lowerBound) / CGFloat(range.count - 1) }
    private static func part(_ level: Double) -> CGFloat {
        (min(max(level, scale.lowerBound), scale.upperBound) - scale.lowerBound) / (scale.upperBound - scale.lowerBound)
    }

    /// Down from the slider's top.
    private func y(value: Int, _ height: CGFloat) -> CGFloat { (1 - Self.part(value)) * height }
    private func y(level: Int, _ height: CGFloat) -> CGFloat { (1 - Self.part(Double(level))) * height }

    private func sound(height: CGFloat) -> some View {
        // Nothing moves in a Settings window without a virtual machine.
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !isLive)) { _ in
            let now = levels()
            // What the gate holds back is gray.
            let isHeard = gate.map { !$0.isOn || Double($0.level) < now?.input ?? 0 } ?? true
            ZStack(alignment: .bottom) {
                Color.clear
                glow(isHeard ? .green : .gray, height: height * (now.map { Self.part($0.input) } ?? 0))
                glow(.green, height: height * (now.map { Self.part($0.output) } ?? 0))
            }
        }
        .accessibilityHidden(true)
    }

    /// It goes out softly: only the fill has an edge.
    private func glow(_ color: Color, height: CGFloat) -> some View {
        let fade: CGFloat = 22
        return VStack(spacing: 0) {
            LinearGradient(colors: [color.opacity(0), color], startPoint: .top, endPoint: .bottom).frame(height: fade)
            color
        }
        .opacity(0.25)
        .frame(height: height + fade / 2, alignment: .top)
        .opacity(height > 0 ? 1 : 0)
    }

    /// The symbol, or the number while the pointer is on the slider. On the fill it has another color.
    private func foot(height: CGFloat) -> some View {
        let covered = min(Self.part(value) * height, Self.foot)
        let showsNumber = held == .fill || (held == nil && hovered == .fill)
        let content = ZStack {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium)).opacity(showsNumber ? 0 : 1)
            Text(AudioSettings.number(value, isChange: true))
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .opacity(showsNumber ? 1 : 0)
        }
        .frame(width: Self.width, height: Self.foot)
        return content
            .mask(alignment: .top) { Rectangle().frame(height: Self.foot - covered) }
            .overlay {
                content.foregroundStyle(usesGlassControls ? .black.opacity(0.7) : .white)
                    .mask(alignment: .bottom) { Rectangle().frame(height: covered) }
            }
    }

    private func line(_ gate: Gate) -> some View {
        let isUsed = gate.isOn && (held == .line || (held == nil && hovered == .line))
        return Capsule()
            .fill((usesGlassControls ? Color.white : .primary).opacity(!gate.isOn ? 0.25 : isUsed ? 1 : 0.7))
            .frame(width: Self.width + 2 * Self.overhang, height: isUsed ? 2.5 : 1.5)
            // On white, which is as light.
            .shadow(color: .black.opacity(!usesGlassControls ? 0 : gate.isOn ? 0.55 : 0.2), radius: 1)
            .frame(height: 20)
            .overlay(alignment: .leading) {
                label(gate).alignmentGuide(.leading) { $0[.trailing] + 6 }.opacity(gate.isLabeled || isUsed ? 1 : 0)
            }
            // Not wider than the slider, around which it is centered.
            .frame(width: Self.width)
    }

    @ViewBuilder
    private func label(_ gate: Gate) -> some View {
        let level = Text(gate.isOn ? AudioSettings.text(gate.level, isChange: false) : "Off")
            .font(.system(size: 12, weight: .medium))
            .modifier(RollingNumber(value: gate.level))
        if gate.isLabeled {
            VStack(alignment: .trailing, spacing: 0) {
                Text("Gate").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                level
            }
            .fixedSize()
        } else {
            level.fixedSize()
        }
    }

    /// What a press takes: the line if it is there and closer than the fill's edge, or else the fill.
    private func part(at point: CGPoint, _ height: CGFloat) -> Part {
        guard let gate, gate.isOn else { return .fill }
        if point.x < -Self.overhang { return .line }
        let distance = abs(point.y - y(level: gate.level, height))
        return distance < 7 && distance < abs(point.y - y(value: value, height)) ? .line : .fill
    }

    private func drag(_ height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { drag in
                if held == nil {
                    let start = drag.startLocation, part = part(at: start, height)
                    let offset = start.y - (part == .fill ? y(value: value, height) : y(level: gate?.level ?? 0, height))
                    // Elsewhere the fill comes to the pointer, but not to the symbol.
                    grip = abs(offset) <= 9 || start.y > height - Self.foot ? offset : 0
                    held = part
                }
                follow(drag.location.y - grip, height)
            }
            .onEnded { drag in
                follow(drag.location.y - grip, height)
                held = nil
            }
    }

    private func follow(_ y: CGFloat, _ height: CGFloat) {
        let part = 1 - y / height
        switch held {
        case .fill:
            let steps = (min(max(part, 0), 1) * CGFloat(Self.range.count - 1)).rounded()
            move($value, to: Self.range.lowerBound + Int(steps), mark: 0)
        case .line:
            let level = Int((Self.scale.lowerBound + part * (Self.scale.upperBound - Self.scale.lowerBound)).rounded())
            let range = AudioSettings.gateRange
            if let gate { move(gate.$level, to: min(max(level, range.lowerBound), range.upperBound), mark: AudioSettings().gateLevel) }
        case nil:
            break
        }
    }

    private func move(_ setting: Binding<Int>, to new: Int, mark: Int) {
        guard new != setting.wrappedValue else { return }
        setting.wrappedValue = new
        if new == mark { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
    }

    private func representation(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, isChange: Bool) -> some View {
        Slider(value: Binding { Double(value.wrappedValue) } set: { value.wrappedValue = Int($0.rounded()) },
               in: Double(range.lowerBound)...Double(range.upperBound), step: 1) { Text(title) }
            .accessibilityValue(AudioSettings.text(value.wrappedValue, isChange: isChange))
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
