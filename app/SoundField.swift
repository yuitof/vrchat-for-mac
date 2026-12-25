// SPDX-License-Identifier: MIT
//
// What is in the game window's sound field (ADR-0054): the microphone's sound of the last seconds as others hear it, in
// bars that grow up and down from the middle, and a dial for the noise gate's level. Two fingers that swipe up or down turn it.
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

/// Of the dial and the bars.
private let soundHeight: CGFloat = 64

/// The title, the SWITCHES in the top right corner, and the sound under them.
@available(macOS 26.0, *)
struct SoundField<Switches: View>: View {
    /// Its size, and the space around the switches.
    static var size: CGSize { CGSize(width: 300, height: 7 + 32 + 8 + soundHeight + 13) }
    static var inset: CGFloat { 7 }

    @Binding var audio: AudioSettings
    /// Of the running virtual machine.
    let levels: AudioLevels?
    let isOpen: Bool
    @ViewBuilder let switches: Switches
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("Microphone").font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                switches
            }
            .padding(.leading, 9)
            .frame(height: 32)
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
                MicrophoneHistory(levels: levels, isRunning: isOpen && levels != nil)
            }
            .frame(height: soundHeight)
            .padding(.horizontal, 9)
            .animation(reducesMotion ? nil : .interactiveSpring(response: 0.18, dampingFraction: 0.9), value: audio.gatePlace)
        }
        .padding(.horizontal, Self.inset)
        .padding(.top, Self.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// A dial for the noise gate's level. The red line stays in the middle, and the marks, one for each dB, turn under it.
@available(macOS 26.0, *)
private struct ThresholdDial: View {
    static let needle = Color(red: 1, green: 0.27, blue: 0.25)
    /// From one mark to the next.
    static let step: CGFloat = 7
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
                    ForEach(-5...5, id: \.self) { index in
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

    /// Of a mark that is DISTANCE marks from the line: less further away, and none under it. Four are left on each side.
    private static func brightness(_ distance: Double) -> Double {
        min(distance, 1) * max(0, 0.95 - 0.22 * max(0, distance - 1)) * min(1, max(0, 5 - distance))
    }

    private func follow(_ distance: CGFloat) {
        let current = move ?? GateMove(audio)
        move = current
        current.move(by: (dragged - distance) / Self.step, in: &audio)
        dragged = distance
    }
}

/// How loud the microphone was in the game, after all that changes it, as bars that move to the left.
@available(macOS 26.0, *)
private struct MicrophoneHistory: View {
    /// The loudest level in each short time.
    @MainActor
    private final class Bars {
        static let interval = 0.08
        private static let count = 128
        private var times = [Int](repeating: .min, count: count)
        private var levels = [Double](repeating: -.infinity, count: count)

        func add(_ level: Double, at time: Int) {
            let slot = time % Self.count
            if times[slot] != time { (times[slot], levels[slot]) = (time, -.infinity) }
            levels[slot] = max(levels[slot], level)
        }

        func level(at time: Int) -> Double? { times[time % Self.count] == time ? levels[time % Self.count] : nil }
    }

    private static let width: CGFloat = 3, step: CGFloat = 5

    let levels: AudioLevels?
    let isRunning: Bool
    @State private var bars = Bars()

    /// How far a sound of this LEVEL reaches from the middle, from 0 to 1.
    private func reach(_ level: Double) -> Double { min(max((level + 76) / 66, 0), 1) }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isRunning)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate / Bars.interval, now = Int(time)
            let _ = levels?.microphone.map { bars.add($0.output, at: now) }
            Canvas { context, size in
                // The newest one comes in at the right edge.
                let moved = CGFloat(time - Double(now)) * Self.step
                for age in 0...Int(size.width / Self.step) + 1 {
                    let height = max(Self.width, size.height * reach(bars.level(at: now - age) ?? -200))
                    let bar = CGRect(x: size.width - moved - CGFloat(age) * Self.step, y: (size.height - height) / 2,
                                     width: Self.width, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: Self.width / 2), with: .color(.white.opacity(height > Self.width ? 0.95 : 0.45)))
                }
            }
        }
        .mask { LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12)], startPoint: .leading, endPoint: .trailing) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
