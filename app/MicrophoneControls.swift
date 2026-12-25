// SPDX-License-Identifier: MIT
//
// The microphone's settings (ADR-0050, ADR-0052), in the Settings window, the game window's sidebar and
// its sound panel: a vertical slider for the gain, which the noise gate's level crosses, beside switches.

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

/// One row with all of them.
struct MicrophoneRow: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        HStack(spacing: 14) {
            MicrophoneSlider(audio: $draft.audio)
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

/// The gain's fader is between a meter of what comes in and one of what the game gets. The gate's level is a
/// thin line across them, on the meters' scale, and goes on beside them.
struct MicrophoneSlider: View {
    @Binding var audio: AudioSettings
    /// What the pointer moves.
    @State private var held: Part?
    /// From the center of the thumb, or from the line, to the pointer.
    @State private var grip: CGFloat = 0
    @State private var hovered: Part?
    @GestureState private var isDragging = false
    @Environment(\.usesGlassControls) private var usesGlassControls
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private enum Part { case gain, gate }

    /// Around the fader and the meters, whose names are at its bottom.
    private static let plate = CGSize(width: 82, height: 182)
    private static let track = CGRect(x: 0, y: 11, width: plate.width, height: 148)
    /// How far the line goes on beside the plate.
    private static let overhang: CGFloat = 5
    private static let label = CGSize(width: 48, height: 30)
    private static let width = plate.width + 2 * overhang + label.width
    /// Of the meters, in dBFS. The gate's lowest level is at their lower end.
    private static let scale = Double(AudioSettings.gateRange.lowerBound)...0

    /// How high a level is on the track, from 0 to 1.
    private static func part(_ level: Double, of range: ClosedRange<Double>) -> CGFloat {
        (min(max(level, range.lowerBound), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    private static let gainScale = Double(AudioSettings.gainRange.lowerBound)...Double(AudioSettings.gainRange.upperBound)
    /// The thumb stays on the track.
    private static let travel = track.height - GainTrack.thumb.height

    /// Down from the plate's top.
    private var thumb: CGFloat {
        Self.track.minY + GainTrack.thumb.height / 2 + (1 - Self.part(Double(audio.gain), of: Self.gainScale)) * Self.travel
    }

    private var line: CGFloat { Self.track.minY + (1 - Self.part(Double(audio.gateLevel), of: Self.scale)) * Self.track.height }

    private func gain(at y: CGFloat) -> Int {
        let part = 1 - (y - Self.track.minY - GainTrack.thumb.height / 2) / Self.travel
        return AudioSettings.gainRange.lowerBound + Int((min(max(part, 0), 1) * CGFloat(AudioSettings.gainRange.count - 1)).rounded())
    }

    private func gateLevel(at y: CGFloat) -> Int {
        let part = 1 - (y - Self.track.minY) / Self.track.height
        let level = Self.scale.lowerBound + part * (Self.scale.upperBound - Self.scale.lowerBound)
        return min(max(Int(level.rounded()), AudioSettings.gateRange.lowerBound), AudioSettings.gateRange.upperBound)
    }

    private var movement: Animation? {
        reducesMotion ? nil : .interactiveSpring(response: held == nil ? 0.3 : 0.12, dampingFraction: 0.85)
    }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 5) {
                Text("Gain").foregroundStyle(.secondary)
                Text(AudioSettings.text(audio.gain, isChange: true)).modifier(RollingNumber(value: audio.gain))
            }
            .font(.system(size: 12, weight: .medium))
            .fixedSize()
            // Over the plate, not over the line's label.
            .frame(width: Self.plate.width + 2 * Self.overhang)
            .frame(width: Self.width, alignment: .leading)
            slider
        }
        .accessibilityRepresentation {
            VStack {
                representation("Gain", value: $audio.gain, range: AudioSettings.gainRange, isChange: true)
                representation("Gate level", value: $audio.gateLevel, range: AudioSettings.gateRange, isChange: false)
                    .disabled(!audio.gate)
            }
        }
    }

    private var slider: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.primary.opacity(usesGlassControls ? 0.1 : 0.06))
                .frame(width: Self.plate.width, height: Self.plate.height)
                .offset(x: Self.overhang)
            LevelMeters(height: Self.track.height, scale: Self.scale, gate: audio.gate ? Double(audio.gateLevel) : nil)
                .frame(width: Self.plate.width)
                .offset(x: Self.overhang, y: Self.track.minY)
            GainTrack(thumb: thumb - Self.track.minY, height: Self.track.height, lift: held == .gain && !reducesMotion ? 1 : 0)
                .animation(held == .gain ? .spring(response: 0.27, dampingFraction: 0.625)
                                         : .spring(response: 0.5, dampingFraction: 0.7), value: held)
                .focusable(interactions: .activate)
                .onMoveCommand { step(\.gain, in: AudioSettings.gainRange, direction: $0) }
                .frame(width: Self.plate.width + 2 * Self.overhang)
                .offset(y: Self.track.minY)
            gateLine
                .focusable(audio.gate, interactions: .activate)
                .onMoveCommand { step(\.gateLevel, in: AudioSettings.gateRange, direction: $0) }
        }
        .frame(width: Self.width, height: Self.plate.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(drag)
        .onChange(of: isDragging) { if !isDragging { held = nil } }
        .onContinuousHover { phase in
            if case .active(let point) = phase { hovered = part(at: point) } else { hovered = nil }
        }
        .help(hovered == .gain
            ? "Gain: makes your voice louder or quieter in the game only. The Mac’s input volume and other apps stay as they are."
            : "Gate level: the microphone is silent while In is below the line. Raise the line until people around you are no longer heard. Lower it if your own words are cut off.\n\nIn is your microphone after echo suppression and voice isolation. Out is what the game gets.")
        .animation(movement, value: audio.gain)
        .animation(movement, value: audio.gateLevel)
        .animation(.smooth(duration: 0.2), value: audio.gate)
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    private var gateLine: some View {
        let isActive = held == .gate || (held == nil && hovered == .gate)
        return HStack(spacing: 5) {
            Capsule()
                .fill(audio.gate ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .frame(width: Self.plate.width + 2 * Self.overhang, height: isActive ? 3.5 : 2)
                .shadow(color: .black.opacity(0.3), radius: 1, y: 0.5)
            VStack(alignment: .leading, spacing: 0) {
                Text("Gate").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                Text(audio.gate ? AudioSettings.text(audio.gateLevel, isChange: false) : "Off")
                    .font(.system(size: 12, weight: .medium))
                    .modifier(RollingNumber(value: audio.gateLevel))
            }
            .fixedSize()
        }
        .frame(width: Self.width, height: Self.label.height, alignment: .leading)
        .opacity(audio.gate ? 1 : 0.5)
        .offset(y: line - Self.label.height / 2)
    }

    /// What a press at POINT takes: around the fader the gain, unless the line is closer than the thumb, and
    /// beside it the line.
    private func part(at point: CGPoint) -> Part? {
        let fader = abs(point.x - Self.overhang - Self.plate.width / 2) <= GainTrack.thumb.width / 2 + 3
        guard audio.gate else { return fader ? .gain : nil }
        guard fader else { return .gate }
        let isOnThumb = abs(point.y - thumb) <= GainTrack.thumb.height / 2
        return !isOnThumb && abs(point.y - line) < 6 ? .gate : .gain
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { drag in
                if held == nil {
                    guard let part = part(at: drag.startLocation) else { return }
                    let offset = drag.startLocation.y - (part == .gain ? thumb : line)
                    grip = abs(offset) <= GainTrack.thumb.height / 2 + 2 ? offset : 0
                    held = part
                }
                let y = drag.location.y - grip
                if held == .gain {
                    move(\.gain, to: gain(at: y), mark: 0)
                } else {
                    move(\.gateLevel, to: gateLevel(at: y), mark: AudioSettings().gateLevel)
                }
            }
            .onEnded { _ in held = nil }
    }

    private func move(_ level: WritableKeyPath<AudioSettings, Int>, to value: Int, mark: Int) {
        guard value != audio[keyPath: level] else { return }
        audio[keyPath: level] = value
        if value == mark { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
    }

    private func step(_ level: WritableKeyPath<AudioSettings, Int>, in range: ClosedRange<Int>, direction: MoveCommandDirection) {
        guard direction == .up || direction == .down else { return }
        let value = audio[keyPath: level] + (direction == .up ? 1 : -1)
        audio[keyPath: level] = min(max(value, range.lowerBound), range.upperBound)
    }

    private func representation(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, isChange: Bool) -> some View {
        Slider(value: Binding { Double(value.wrappedValue) } set: { value.wrappedValue = Int($0.rounded()) },
               in: Double(range.lowerBound)...Double(range.upperBound), step: 1) { Text(title) }
            .accessibilityValue(AudioSettings.text(value.wrappedValue, isChange: isChange))
    }
}

/// The fader at one moment. In the sidebar its held thumb is a lens, like that of the other sliders.
private struct GainTrack: View, Animatable {
    static let thumb = CGSize(width: 30, height: 18)
    private static let room: CGFloat = 16

    /// From the track's top to the thumb's center.
    var thumb: CGFloat
    let height: CGFloat
    /// 0 is a solid thumb, 1 is a lens.
    var lift: CGFloat
    @Environment(\.usesGlassControls) private var usesGlassControls
    @Environment(\.sliderLens) private var sliderLens

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(thumb, lift) }
        set { (thumb, lift) = (newValue.first, newValue.second) }
    }

    var body: some View {
        let strength = sliderLens == nil ? 0 : min(max(lift, 0), 1)
        let size = CGSize(width: Self.thumb.width + 16 * strength, height: Self.thumb.height + 10 * strength)
        let track = ZStack(alignment: .bottom) {
            Capsule().fill(.primary.opacity(0.18)).frame(width: 6)
            Capsule().fill(usesGlassControls ? Color.white.mix(with: .accentColor, by: strength) : .accentColor)
                .frame(width: 6, height: max(height - thumb, 6))
            // No change is in the middle.
            HStack(spacing: 12) { ForEach(0..<2) { _ in Capsule().fill(.primary.opacity(0.4)).frame(width: 5, height: 2) } }
                .frame(maxHeight: .infinity)
            Capsule()
                .fill(.white.opacity(1 - strength))
                .shadow(color: .black.opacity(0.25 * (1 - strength)), radius: 3, y: 1)
                .frame(width: size.width, height: size.height)
                .position(x: Self.thumb.width / 2, y: thumb)
        }
        .frame(width: Self.thumb.width, height: height)
        .padding(Self.room)
        Group {
            if let sliderLens {
                sliderLens(AnyView(track), CGPoint(x: Self.thumb.width / 2 + Self.room, y: thumb + Self.room), size, strength)
            } else {
                track
            }
        }
        .padding(-Self.room)
    }
}

/// What comes in, left of the fader, and what the game gets, right of it. Below the gate's level, what comes in
/// is gray, because nothing goes out.
private struct LevelMeters: View {
    let height: CGFloat
    let scale: ClosedRange<Double>
    let gate: Double?
    @Environment(\.audioLevels) private var levels

    var body: some View {
        // Nothing moves in a Settings window without a virtual machine.
        TimelineView(.animation(minimumInterval: 1 / 30, paused: levels == nil)) { _ in
            let current = levels?.current
            HStack {
                meter("In", level: current?.input, isHeard: gate.map { $0 < current?.input ?? 0 } ?? true)
                Spacer()
                meter("Out", level: current?.output, isHeard: true)
            }
            .padding(.horizontal, 7)
            // Dim while the game does not use the microphone.
            .opacity(current == nil ? 0.45 : 1)
        }
        .accessibilityHidden(true)
    }

    private func meter(_ name: String, level: Double?, isHeard: Bool) -> some View {
        let part = level.map { (min(max($0, scale.lowerBound), scale.upperBound) - scale.lowerBound) / (scale.upperBound - scale.lowerBound) }
        return VStack(spacing: 3) {
            Capsule()
                .fill(.primary.opacity(0.14))
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(isHeard ? AnyShapeStyle(.green) : AnyShapeStyle(.primary.opacity(0.45)))
                        .frame(height: height * (part ?? 0))
                }
                .clipShape(Capsule())
                .frame(width: 6, height: height)
            Text(name).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary).fixedSize()
        }
        .frame(width: 18)
    }
}

private struct AudioLevelsKey: EnvironmentKey {
    static let defaultValue: AudioLevels? = nil
}

private struct SliderLensKey: EnvironmentKey {
    static let defaultValue: ((AnyView, CGPoint, CGSize, CGFloat) -> AnyView)? = nil
}

extension EnvironmentValues {
    /// Of the running virtual machine's microphone.
    var audioLevels: AudioLevels? {
        get { self[AudioLevelsKey.self] }
        set { self[AudioLevelsKey.self] = newValue }
    }

    /// Shows a slider's track through a lens with a center, a size and a strength from 0 to 1. Set in the
    /// game window's sidebar.
    var sliderLens: ((AnyView, CGPoint, CGSize, CGFloat) -> AnyView)? {
        get { self[SliderLensKey.self] }
        set { self[SliderLensKey.self] = newValue }
    }
}
