// SPDX-License-Identifier: MIT
//
// The sound's vertical sliders with its levels in them, and the microphone's settings (ADR-0050, ADR-0053).
// The game window has the sliders under its buttons. The Settings window has the microphone's beside its switches.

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
            HStack(spacing: 1.4) {
                bars([5, 12, 7.5])
                bars([3.5, 7.5, 4.5]).opacity(0.5)
            }
        case .voiceIsolation: Image(systemName: "person.wave.2.fill").font(.system(size: 12, weight: .semibold))
        case .noiseGate: Image(systemName: "door.left.hand.closed")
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

/// The gain, crossed by the noise gate's level.
struct MicrophoneSlider: View {
    @Binding var audio: AudioSettings
    /// With room beside it for the gate's level, and its own text for the gain.
    var isLabeled = false
    @Environment(\.audioLevels) private var levels

    var body: some View {
        SoundSlider(title: "Gain",
                    help: "Microphone gain: makes your voice louder or quieter in the game only.\n\nThe bright part is the gain. The dimmer one is your voice now, and is fainter below the line, where the noise gate keeps the microphone silent. Raise the line until people around you are no longer heard. Lower it if your own words are cut off. At the bottom, the gate is off.",
                    value: $audio.gain, gate: .init(level: $audio.gateLevel, isOn: $audio.gate, isLabeled: isLabeled),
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
/// across it, on the scale of the sound. The one that the pointer is close to has a round white thumb, which can be
/// seen through while it is held. Whoever uses it gives it its height and the empty capsule behind it.
struct SoundSlider: View {
    struct Gate {
        @Binding var level: Int
        /// The line at the bottom is off, and the level is kept.
        @Binding var isOn: Bool
        let isLabeled: Bool

        /// Where the line is, in dBFS.
        var place: Int { isOn ? level : Self.off }
        private static let off = AudioSettings.gateRange.lowerBound - 6

        /// Moves the line. KEPT is the level for when it is off.
        func move(to new: Int, keeping kept: Int) {
            let range = AudioSettings.gateRange, turnsOn = new > (Self.off + range.lowerBound) / 2
            let level = turnsOn ? min(max(new, range.lowerBound), range.upperBound) : kept
            guard level != self.level || turnsOn != isOn else { return }
            if turnsOn != isOn || turnsOn && level == AudioSettings().gateLevel {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            (self.level, isOn) = (level, turnsOn)
        }
    }

    /// As thick as in the macOS display for volume and brightness.
    static let width: CGFloat = 4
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
    /// The gate's level before that.
    @State private var heldLevel = 0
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
                if let gate { line(gate).offset(y: y(level: gate.place, height) - 10) }
            }
            .overlay { thumb(.fill, height) }
            .overlay { if gate != nil { thumb(.line, height) } }
            // Under the glass that the game window has around the sliders.
            .overlay(alignment: .bottom) { number.alignmentGuide(.bottom) { $0[.top] - 20 } }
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
        .animation(movement, value: gate?.place)
        .animation(.easeOut(duration: 0.15), value: showsThumb)
        .accessibilityRepresentation {
            VStack {
                representation(title, value: $value, range: Self.range, isChange: true)
                if let gate {
                    representation("Gate level", value: gate.$level, range: AudioSettings.gateRange, isChange: false)
                        .disabled(!gate.isOn)
                    Toggle(MicrophoneEffect.noiseGate.title, isOn: gate.$isOn)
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

    /// In the game window, where there are two sliders, both have them on the side of the other one.
    private var marksOffset: CGFloat { gate?.isLabeled == false ? -10 : 10 }

    /// Like those of the other sliders on glass: brighter up to the setting.
    private func marks(height: CGFloat) -> some View {
        ZStack {
            ForEach(Self.marks, id: \.self) { mark in
                Capsule()
                    .fill((usesGlassControls ? Color.white : .primary).opacity(mark <= value ? 0.9 : 0.4))
                    .frame(width: 5, height: 2)
                    // Those at the ends stay beside the slider.
                    .position(x: Self.width / 2 + marksOffset, y: min(max(y(value: mark, height), 1), height - 1))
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
        return Text(isLine ? gate.map(Self.text) ?? "" : AudioSettings.text(value, isChange: true))
            .font(.system(size: 11, weight: .semibold))
            .monospacedDigit()
            .shadow(color: .black.opacity(0.5), radius: 2)
            .fixedSize()
            .opacity(showsThumb && gate?.isLabeled != true ? 1 : 0)
    }

    private static func text(_ gate: Gate) -> String {
        gate.isOn ? AudioSettings.text(gate.level, isChange: false) : "Off"
    }

    private func line(_ gate: Gate) -> some View {
        Rectangle()
            .fill((usesGlassControls ? Color.white : .primary).opacity(gate.isOn ? 0.8 : 0.4))
            .frame(width: Self.width, height: 2)
            // On white, which is as light.
            .background {
                Rectangle().fill(.black.opacity(!usesGlassControls ? 0 : gate.isOn ? 0.5 : 0.3)).padding(.vertical, -1)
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
            Text(Self.text(gate))
                .font(.system(size: 12, weight: .medium))
                .modifier(RollingNumber(value: gate.level))
        }
        .fixedSize()
    }

    private var showsThumb: Bool { owner.slider == id }

    private func takeThumb(_ takes: Bool) {
        if takes != showsThumb { owner.slider = takes ? id : nil }
    }

    /// The setting and the line have one each, of which at most one shows. They come and go where they are.
    private func thumb(_ part: Part, _ height: CGFloat) -> some View {
        Thumb(isShown: showsThumb && (held ?? pointed) == part, isHeld: held == part)
            .position(x: Self.width / 2, y: min(max(y(of: part, height), Self.width / 2), height - Self.width / 2))
            .transaction { $0.animation = nil }
    }

    private func y(of part: Part, _ height: CGFloat) -> CGFloat {
        part == .line ? y(level: gate?.place ?? 0, height) : y(value: value, height)
    }

    private func follow(_ point: CGPoint, _ height: CGFloat) {
        pointed = part(at: point, height)
        takeThumb(abs(point.y - y(of: pointed, height)) < Thumb.near && abs(point.x - Self.width / 2) <= Self.width / 2 + Self.reach)
    }

    /// What a press takes: the line if it is there and closer than the fill's edge, or else the fill.
    private func part(at point: CGPoint, _ height: CGFloat) -> Part {
        guard let gate else { return .fill }
        let distance = abs(point.y - y(level: gate.place, height))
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
                    heldLevel = gate?.level ?? 0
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
            guard new != value else { return }
            value = new
            if Self.marks.contains(new) { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        case .line:
            let level = Int((Self.scale.lowerBound + part * (Self.scale.upperBound - Self.scale.lowerBound)).rounded())
            gate?.move(to: level, keeping: heldLevel)
        case nil:
            break
        }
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

/// It is not of glass, because it can be on glass. Only its transparency changes.
private struct Thumb: View {
    /// How close to its center the pointer has to be.
    static let near: CGFloat = 14

    let isShown: Bool
    let isHeld: Bool

    var body: some View {
        Circle()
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
