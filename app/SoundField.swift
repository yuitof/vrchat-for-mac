// SPDX-License-Identifier: MIT
//
// What is in the game window's sound field (ADR-0054): the microphone's sound now as others hear it (ADR-0056), with
// a dial for the noise gate's level. Two fingers that swipe up or down turn it.
#if compiler(>=6.2)
import SwiftUI

/// The dial on its way, which is finer than the whole dB of the setting.
@available(macOS 26.0, *)
@MainActor
final class GateMove {
    /// On the way, in dBFS.
    private var place: Double
    /// The level for when it is off.
    private let kept: Int
    private var time: TimeInterval

    init(_ audio: AudioSettings, time: TimeInterval = 0) {
        (place, kept, self.time) = (Double(audio.gatePlace), audio.gateLevel, time)
    }

    func move(by change: Double, in audio: inout AudioSettings) {
        place = min(max(place + change, Double(AudioSettings.gateOff)), Double(AudioSettings.gateRange.upperBound))
        audio.moveGate(to: Int(place.rounded()), keeping: kept)
    }

    /// Turns it with two fingers or a mouse wheel. Up is louder, whichever way the Mac scrolls. MOVE is the turn so far.
    /// The scrolling that a swipe leaves behind would make the level hard to set.
    static func scroll(_ event: NSEvent, _ move: GateMove?, in audio: inout AudioSettings) -> GateMove? {
        guard event.momentumPhase == [] else { return move }
        var current = move
        if event.phase.contains(.began) || event.timestamp - (move?.time ?? -.infinity) > 0.5 { current = nil }
        let change = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
        let next = current ?? GateMove(audio)
        next.time = event.timestamp
        next.move(by: event.hasPreciseScrollingDeltas ? change / ThresholdDial.step : change, in: &audio)
        return next
    }
}

/// The SWITCHES in the top right corner over the sound, whose dial and bars have their middle at that of the field.
@available(macOS 26.0, *)
struct SoundField<Switches: View>: View {
    /// Its size, with the height of the bar beside it.
    static var size: CGSize { CGSize(width: 300, height: 124) }
    /// Around the switches and between them, as in the bar.
    private static var inset: CGFloat { 7 }
    /// Around the sound.
    private static var margins: CGSize { CGSize(width: 16, height: 13) }

    @Binding var audio: AudioSettings
    /// Of the running virtual machine.
    let levels: AudioLevels?
    let isOpen: Bool
    @ViewBuilder let switches: Switches
    @State private var switchesSize = CGSize.zero
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                // As wide as the longest one, so that the dial stays in its place.
                Text("−50").hidden()
                    .overlay(alignment: .trailing) {
                        if audio.gate { Counter(value: audio.gateLevel) } else { Text("Off").fixedSize() }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .accessibilityHidden(true)
                ThresholdDial(audio: $audio)
            }
            spectrum
        }
        .padding(.horizontal, Self.margins.width)
        .padding(.vertical, Self.margins.height)
        .animation(reducesMotion ? nil : .interactiveSpring(response: 0.18, dampingFraction: 0.9), value: audio.gatePlace)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: Self.inset) { switches }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { switchesSize = $0 }
                .padding(Self.inset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Microphone")
    }

    /// Blurred and dimmer behind the switches, so that they can be seen well.
    private var spectrum: some View {
        let bars = MicrophoneSpectrum(levels: levels, isRunning: isOpen && levels != nil)
        return ZStack {
            bars.mask {
                Rectangle()
                    .overlay(alignment: .topTrailing) { behindSwitches.blendMode(.destinationOut) }
                    .compositingGroup()
            }
            bars.blur(radius: 4).opacity(0.38).mask(alignment: .topTrailing) { behindSwitches }
        }
    }

    /// A soft shape around them, in the space of the bars.
    private var behindSwitches: some View {
        let room: CGFloat = 5
        return Capsule()
            .frame(width: switchesSize.width + 2 * room, height: switchesSize.height + 2 * room)
            .blur(radius: 4)
            .offset(x: Self.margins.width - Self.inset + room, y: Self.inset - Self.margins.height - room)
    }
}

/// A dial for the noise gate's level. The red line stays in the middle, and the marks, one for each dB, turn under it.
@available(macOS 26.0, *)
private struct ThresholdDial: View {
    static let needle = Color(red: 1, green: 0.27, blue: 0.25)
    /// From one mark to the next.
    static let step: CGFloat = 7
    /// How many marks there are up and down from the line, with one that comes or goes.
    private static let reach = 7
    private static let markWidth: CGFloat = 11, needleWidth: CGFloat = 22

    @Binding var audio: AudioSettings
    @State private var move: GateMove?
    /// How far the drag had gone at the last change.
    @State private var dragged: CGFloat = 0
    @GestureState private var isDragging = false

    var body: some View {
        ZStack(alignment: .leading) {
            Color.clear
            Animated(Double(audio.gatePlace)) { place in
                ZStack(alignment: .leading) {
                    ForEach(-Self.reach...Self.reach, id: \.self) { index in
                        // Up from the line, in marks. They go up with the fingers.
                        let distance = place - place.rounded() + Double(index)
                        Capsule()
                            .fill(.white)
                            .frame(width: Self.markWidth, height: 1.5)
                            .opacity(Self.brightness(abs(distance)))
                            .offset(y: -distance * Self.step)
                    }
                }
            }
            Capsule().fill(audio.gate ? Self.needle : .white.opacity(0.5)).frame(width: Self.needleWidth, height: 2)
        }
        .frame(width: Self.needleWidth)
        .contentShape(Rectangle().inset(by: -8))
        .gesture(DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { follow($0.translation.height) }
            .onEnded { follow($0.translation.height) })
        .onChange(of: isDragging) { if !isDragging { (move, dragged) = (nil, 0) } }
        .focusable(interactions: .activate)
        .onMoveCommand { direction in
            if direction == .up { GateMove(audio).move(by: 1, in: &audio) }
            if direction == .down { GateMove(audio).move(by: -1, in: &audio) }
        }
        .help("Threshold of the noise gate: swipe up or down with two fingers.\n\nWhile you are quieter than this, the microphone is silent, and the sound beside it is flat. Swipe up until it stays flat while only people around you speak. Swipe down if your own words are cut off. All the way down, the gate is off.")
        .accessibilityRepresentation { VStack { GateRepresentation(audio: $audio) } }
    }

    /// Of a mark that is DISTANCE marks from the line: less further away, and none under it.
    private static func brightness(_ distance: Double) -> Double {
        min(distance, 1) * max(0, 0.95 - 0.14 * max(0, distance - 1)) * min(1, max(0, Double(reach) - distance))
    }

    private func follow(_ distance: CGFloat) {
        let current = move ?? GateMove(audio)
        move = current
        current.move(by: (dragged - distance) / Self.step, in: &audio)
        dragged = distance
    }
}

/// The microphone's sound as the game gets it, after all that changes it. Each bar is a pitch, from low at the left to
/// high at the right, and grows up and down from the middle as that pitch gets louder.
@available(macOS 26.0, *)
private struct MicrophoneSpectrum: View {
    private static let width: CGFloat = 3
    /// In dBFS, from no height to all of it.
    private static let scale = -72.0...(-26)
    /// Voices have less of the high pitches, so these are shown louder, by this many dB for each octave from 1 kHz.
    private static let tilt = 3.0

    let levels: AudioLevels?
    let isRunning: Bool

    /// How far a band reaches from the middle, from 0 to 1.
    private static func reach(_ level: Double, band: Int) -> Double {
        let range = AudioLevels.frequencies, place = (Double(band) + 0.5) / Double(AudioLevels.bandCount)
        let octaves = log2(range.lowerBound / 1000 * pow(range.upperBound / range.lowerBound, place))
        return min(max((level + tilt * octaves - scale.lowerBound) / (scale.upperBound - scale.lowerBound), 0), 1)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isRunning)) { _ in
            let spectrum = levels?.spectrum
            Canvas { context, size in
                let count = AudioLevels.bandCount, step = (size.width - Self.width) / CGFloat(count - 1)
                for band in 0..<count {
                    let height = max(Self.width, size.height * (spectrum.map { Self.reach($0[band], band: band) } ?? 0))
                    let bar = CGRect(x: CGFloat(band) * step, y: (size.height - height) / 2, width: Self.width, height: height)
                    // Less for one that is only a dot.
                    let opacity = 0.45 + 0.5 * min((height - Self.width) / 6, 1)
                    context.fill(Path(roundedRect: bar, cornerRadius: Self.width / 2), with: .color(.white.opacity(opacity)))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
