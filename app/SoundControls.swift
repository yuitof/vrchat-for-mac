// SPDX-License-Identifier: MIT
//
// The sound's vertical sliders with its levels in them, and the microphone's settings (ADR-0050, ADR-0053).
// The game window has the sliders under its buttons, and Settings has the microphone's beside its switches.

import SwiftUI

/// What the VMM can do to the microphone's sound, in the order of Settings.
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

/// Its symbol, a sound with its fading echo or a voice, as large as the game window's other icons.
struct MicrophoneEffectSymbol: View {
    let effect: MicrophoneEffect

    var body: some View {
        switch effect {
        case .echoSuppression:
            HStack(spacing: 1.6) {
                bars([6, 14, 9])
                bars([4, 9, 5.5]).opacity(0.5)
            }
        case .voiceIsolation: Image(systemName: "person.wave.2.fill").font(.system(size: 14, weight: .semibold))
        case .noiseGate: Image(systemName: "door.left.hand.closed")
        }
    }

    private func bars(_ heights: [CGFloat]) -> some View {
        ForEach(heights, id: \.self) { Capsule().frame(width: 2, height: $0) }
    }
}

/// The line through a symbol for something that is off, from the top left. As in SF Symbols, the symbol is cut away on
/// both sides of it, which leaves a small gap.
struct Slash: ViewModifier {
    /// How much of it is there, from 0 to 1.
    let part: Double

    func body(content: Content) -> some View {
        content
            .overlay { Line().trim(from: 0, to: part).stroke(style: .init(lineWidth: 4.4, lineCap: .butt)).blendMode(.destinationOut) }
            .compositingGroup()
            .overlay { Line().trim(from: 0, to: part).stroke(style: .init(lineWidth: 1.4, lineCap: .round)).opacity(part > 0 ? 1 : 0) }
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path {
                $0.move(to: CGPoint(x: rect.midX - 7.5, y: rect.midY - 7.5))
                $0.addLine(to: CGPoint(x: rect.midX + 7.5, y: rect.midY + 7.5))
            }
        }
    }
}

/// One row with all of the microphone's settings.
struct MicrophoneRow: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        HStack(spacing: 20) {
            VStack(spacing: 6) {
                MicrophoneSlider(audio: $draft.audio, isLabeled: true)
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
    /// With room beside it for the gate's level, and its own text for the gain.
    var isLabeled = false
    @Environment(\.audioLevels) private var levels

    var body: some View {
        SoundSlider(title: "Gain",
                    help: "Microphone gain: makes your voice louder or quieter in the game only.\n\nThe bright part is the gain. The dimmer one is your voice now, and is fainter below the line, where the noise gate keeps the microphone silent. Raise the line until people around you are no longer heard. Lower it if your own words are cut off.",
                    value: $audio.gain, gate: .init(level: $audio.gateLevel, isOn: audio.gate, isLabeled: isLabeled),
                    isLive: levels != nil) { levels?.microphone.map(\.input) }
    }
}

struct VolumeSlider: View {
    @Binding var audio: AudioSettings
    @Environment(\.audioLevels) private var levels

    var body: some View {
        SoundSlider(title: "Game volume",
                    help: "Game volume: makes the game louder or quieter on this Mac. The Mac’s output volume and other apps stay as they are.\n\nThe bright part is the volume. The dimmer one is the game’s sound now.",
                    value: $audio.volume, isLive: levels != nil) { levels?.game.map(\.output) }
    }
}

/// A vertical slider for a change of level in whole dB, which fills like those in Control Center. The sound now fills
/// it too, up to a sharp edge of its own, and is dimmer than the setting. A noise gate's level is a thin line
/// across it, on the scale of the sound. The one that the pointer is close to has a round white thumb, which turns into
/// clear glass while it moves. Whoever uses it gives it its height and the empty capsule behind it.
struct SoundSlider: View {
    struct Gate {
        @Binding var level: Int
        let isOn: Bool
        let isLabeled: Bool
    }

    static let width: CGFloat = 8
    /// How far beside the slider the pointer can take it.
    private static let reach: CGFloat = 12

    let title: String
    let help: String
    @Binding var value: Int
    var gate: Gate?
    /// Whether there is a sound to ask for.
    let isLive: Bool
    /// How loud it is now, in dBFS.
    let level: () -> Double?

    private enum Part { case fill, line }

    /// What the pointer moves.
    @State private var held: Part?
    /// From the fill's edge, or from the line, to the pointer.
    @State private var grip: CGFloat = 0
    /// What a press would take.
    @State private var pointed = Part.fill
    @State private var id = UUID()
    @ObservedObject private var owner = ThumbOwner.shared
    @GestureState private var isDragging = false
    /// White on glass, and like the other sliders in the Settings window.
    @Environment(\.usesGlassControls) private var usesGlassControls
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private static let range = AudioSettings.gainRange
    /// Beside the slider, in dB.
    private static let marks = Array(stride(from: range.lowerBound, through: range.upperBound, by: 10))
    /// Of the sound, in dBFS.
    private static let scale = -80.0...0

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            ZStack(alignment: .bottom) {
                Color.clear
                Rectangle().fill(color.opacity(0.96)).frame(height: Self.part(value) * height)
                sound(height: height)
            }
            .clipShape(Capsule())
            .overlay(alignment: .top) { marks(height: height) }
            .overlay(alignment: .top) {
                if let gate { line(gate).offset(y: y(level: gate.level, height) - 10) }
            }
            .modifier(Thumb(y: min(max(thumb(height), Thumb.inset), height - Thumb.inset), shown: showsThumb ? 1 : 0,
                            lift: held == nil ? 0 : 1))
            .overlay(alignment: .bottom) { number.alignmentGuide(.bottom) { $0[.top] - 10 } }
            .contentShape(Rectangle().inset(by: -Self.reach))
            .gesture(drag(height))
            .onContinuousHover { phase in
                // During a drag, also of the other slider, the thumb stays where it is.
                guard held == nil, NSEvent.pressedMouseButtons == 0 else { return }
                if case .active(let point) = phase { follow(point, height) } else { takeThumb(false) }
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
        .animation(movement, value: pointed)
        .animation(.easeOut(duration: 0.15), value: showsThumb)
        .animation(reducesMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7), value: held)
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

    /// Like those of the other sliders on glass: brighter up to the setting.
    private func marks(height: CGFloat) -> some View {
        ZStack {
            ForEach(Self.marks, id: \.self) { mark in
                Capsule()
                    .fill((usesGlassControls ? Color.white : .primary).opacity(mark <= value ? 0.9 : 0.4))
                    .frame(width: 5, height: 2)
                    // Those at the ends stay beside the slider.
                    .position(x: Self.width / 2 + 10, y: min(max(y(value: mark, height), 1), height - 1))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// White on glass, and like the other sliders in the Settings window.
    private var color: Color { usesGlassControls ? .white : .accentColor }

    private func sound(height: CGFloat) -> some View {
        // Nothing moves in a Settings window without a virtual machine.
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isLive)) { _ in
            let now = level()
            let isHeard = gate.map { !$0.isOn || Double($0.level) < now ?? 0 } ?? true
            let top = height * (now.map(Self.part) ?? 0), covered = min(top, Self.part(value) * height)
            // Dimmer than the setting, whose edge can be seen through it.
            VStack(spacing: 0) {
                Rectangle().fill(color.opacity(isHeard ? 0.3 : 0.15)).frame(height: top - covered)
                Rectangle().fill(.black.opacity(isHeard ? 0.22 : 0.1)).frame(height: covered)
            }
        }
        .accessibilityHidden(true)
    }

    /// Of what the pointer is on. A slider with labels has it there.
    private var number: some View {
        let isLine = (held ?? pointed) == .line
        return Text(isLine ? AudioSettings.text(gate?.level ?? 0, isChange: false) : AudioSettings.text(value, isChange: true))
            .font(.system(size: 11, weight: .semibold))
            .monospacedDigit()
            .shadow(color: .black.opacity(0.5), radius: 2)
            .fixedSize()
            .opacity(showsThumb && gate?.isLabeled != true ? 1 : 0)
    }

    private func line(_ gate: Gate) -> some View {
        Rectangle()
            .fill((usesGlassControls ? Color.white : .primary).opacity(gate.isOn ? 0.8 : 0.25))
            .frame(width: Self.width, height: 2)
            // On white, which is as light.
            .background {
                Rectangle().fill(.black.opacity(!usesGlassControls ? 0 : gate.isOn ? 0.5 : 0.15)).padding(.vertical, -1)
            }
            .frame(height: 20)
            .overlay(alignment: .leading) {
                // In a condition, it would lose its place.
                label(gate).alignmentGuide(.leading) { $0[.trailing] + 6 }.opacity(gate.isLabeled ? 1 : 0)
            }
    }

    private func label(_ gate: Gate) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text("Gate").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            Text(gate.isOn ? AudioSettings.text(gate.level, isChange: false) : "Off")
                .font(.system(size: 12, weight: .medium))
                .modifier(RollingNumber(value: gate.level))
        }
        .fixedSize()
    }

    private var showsThumb: Bool { owner.slider == id }

    private func takeThumb(_ takes: Bool) {
        if takes != showsThumb { owner.slider = takes ? id : nil }
    }

    /// Where the thumb is, also before it shows. There is only one for the setting and the line.
    private func thumb(_ height: CGFloat) -> CGFloat { y(of: held ?? pointed, height) }

    private func y(of part: Part, _ height: CGFloat) -> CGFloat {
        part == .line ? y(level: gate?.level ?? 0, height) : y(value: value, height)
    }

    private func follow(_ point: CGPoint, _ height: CGFloat) {
        pointed = part(at: point, height)
        takeThumb(abs(point.y - y(of: pointed, height)) < Thumb.near && abs(point.x - Self.width / 2) <= Self.width / 2 + Self.reach)
    }

    /// What a press takes: the line if it is there and closer than the fill's edge, or else the fill.
    private func part(at point: CGPoint, _ height: CGFloat) -> Part {
        guard let gate, gate.isOn else { return .fill }
        let distance = abs(point.y - y(level: gate.level, height))
        return distance < Thumb.near && distance < abs(point.y - y(value: value, height)) ? .line : .fill
    }

    private func drag(_ height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { drag in
                if held == nil {
                    let start = drag.startLocation, part = part(at: start, height)
                    let offset = start.y - y(of: part, height)
                    // Elsewhere the fill comes to the pointer.
                    grip = abs(offset) < Thumb.near ? offset : 0
                    pointed = part
                    takeThumb(true)
                    held = part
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
            move($value, to: Self.range.lowerBound + Int(steps), marks: Self.marks)
        case .line:
            let level = Int((Self.scale.lowerBound + part * (Self.scale.upperBound - Self.scale.lowerBound)).rounded())
            let range = AudioSettings.gateRange
            if let gate { move(gate.$level, to: min(max(level, range.lowerBound), range.upperBound), marks: [AudioSettings().gateLevel]) }
        case nil:
            break
        }
    }

    private func move(_ setting: Binding<Int>, to new: Int, marks: [Int]) {
        guard new != setting.wrappedValue else { return }
        setting.wrappedValue = new
        if marks.contains(new) { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
    }

    private func representation(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, isChange: Bool) -> some View {
        Slider(value: Binding { Double(value.wrappedValue) } set: { value.wrappedValue = Int($0.rounded()) },
               in: Double(range.lowerBound)...Double(range.upperBound), step: 1) { Text(title) }
            .accessibilityValue(AudioSettings.text(value.wrappedValue, isChange: isChange))
    }
}

/// Which slider has the thumb: the one with the pointer close to its setting or its line, or none.
@MainActor
private final class ThumbOwner: ObservableObject {
    static let shared = ThumbOwner()
    @Published var slider: UUID?
}

/// The one thumb. LIFT is 0 for a white one, 1 for clear glass, which bends the slider under it.
private struct Thumb: ViewModifier, Animatable {
    static let diameter: CGFloat = 20
    /// From the slider's ends to its center there, as of their round shape.
    static let inset = SoundSlider.width / 2
    /// How close to its center the pointer has to be.
    static let near: CGFloat = 14
    /// Around the slider, for the glass.
    private static let room: CGFloat = 20

    var y: CGFloat
    var shown: CGFloat
    var lift: CGFloat

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(y, AnimatablePair(shown, lift)) }
        set { (y, shown, lift) = (newValue.first, newValue.second.first, newValue.second.second) }
    }

    func body(content: Content) -> some View {
        let strength = min(max(lift, 0), 1) * min(max(shown, 0), 1), center = CGPoint(x: SoundSlider.width / 2, y: y)
        let diameter = max(0, (Self.diameter + 8 * lift) * (0.6 + 0.4 * shown))
        content
            .overlay {
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    .frame(width: diameter, height: diameter)
                    .position(center)
                    .opacity(shown * (1 - strength))
            }
            .padding(Self.room)
            .modifier(GlassLens(center: CGPoint(x: center.x + Self.room, y: center.y + Self.room),
                                size: CGSize(width: diameter, height: diameter), strength: strength))
            .padding(-Self.room)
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
