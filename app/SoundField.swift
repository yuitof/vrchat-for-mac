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

/// The SWITCHES in the top right corner over the sound, whose dial and dots have their middle at that of the field.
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
    @State private var switchesHeight: CGFloat = 0
    @State private var motion = DotMotion()
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: 14) {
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
            sound
        }
        .padding(.horizontal, Self.margins.width)
        .padding(.vertical, Self.margins.height)
        .animation(reducesMotion ? nil : .interactiveSpring(response: 0.18, dampingFraction: 0.9), value: audio.gatePlace)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: Self.inset) { switches }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { switchesHeight = $0 }
                .padding(Self.inset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Microphone")
    }

    /// As high as it can be without going under the switches.
    private var sound: some View {
        MicrophoneDots(levels: levels, isRunning: isOpen && levels != nil, motion: motion)
            .frame(height: max(Self.size.height - 2 * (Self.inset + switchesHeight + 3), 0))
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
                            .frame(width: Self.markWidth, height: 1)
                            .opacity(Self.brightness(abs(distance)))
                            .offset(y: -distance * Self.step)
                    }
                }
            }
            Capsule().fill(audio.gate ? Self.needle : .white.opacity(0.5)).frame(width: Self.needleWidth, height: 1.5)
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
        min(distance, 1) * max(0, 0.6 - 0.085 * max(0, distance - 1)) * min(1, max(0, Double(reach) - distance))
    }

    private func follow(_ distance: CGFloat) {
        let current = move ?? GateMove(audio)
        move = current
        current.move(by: (dragged - distance) / Self.step, in: &audio)
        dragged = distance
    }
}

/// The microphone's sound as the game gets it, after all that changes it, in round dots. Each column is a pitch, from low at
/// the left to high at the right, and grows up and down from the middle as that pitch gets louder. The dots get smaller
/// toward its tips. Silence is a row of small dots.
@available(macOS 26.0, *)
private struct MicrophoneDots: View {
    /// From one dot to the next, in both directions.
    private static let step: CGFloat = 3.2
    /// Of the largest dots. A little is left between them.
    private static let size: CGFloat = 2.9
    /// Over how many dots a column gets smaller.
    private static let tip: CGFloat = 2.6

    let levels: AudioLevels?
    let isRunning: Bool
    let motion: DotMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isRunning)) { timeline in
            let _ = motion.advance(to: timeline.date.timeIntervalSinceReferenceDate, levels: levels)
            // A new value for each frame: SwiftUI does not see that the motion has changed.
            let moment = motion.moment
            Canvas { context, size in
                let columns = max(Int((size.width - Self.size) / Self.step) + 1, 2), rows = Int((size.height - Self.size) / 2 / Self.step)
                // In the middle of the space, also with a part of a dot left over.
                let start = (size.width - CGFloat(columns - 1) * Self.step) / 2
                let dots = Path { path in
                    for (column, height) in moment.heights(count: columns).enumerated() {
                        let reach = height * CGFloat(rows) + 1
                        for row in -rows...rows {
                            let part = min((reach - CGFloat(abs(row))) / Self.tip, 1)
                            guard part > 0.1 else { continue }
                            let width = Self.size * part
                            path.addEllipse(in: CGRect(x: start + CGFloat(column) * Self.step - width / 2,
                                                       y: size.height / 2 + CGFloat(row) * Self.step - width / 2, width: width, height: width))
                        }
                    }
                }
                context.fill(dots, with: .color(.white.opacity(0.8)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The columns' heights. They follow the sound at once when it gets louder, and sink a little slower.
@available(macOS 26.0, *)
@MainActor
private final class DotMotion {
    struct Moment {
        /// Of the exponential from the level to the height: the louder it is, the more a small change does.
        private static let growth = 3.0
        /// At each end the columns get lower over this part of the width.
        private static let end = 0.2

        /// Of each band, from 0 to 1.
        var reach = [Double](repeating: 0, count: AudioLevels.bandCount)

        /// COUNT columns from left to right, from 0 to 1.
        func heights(count: Int) -> [Double] {
            (0..<count).map { column in
                let place = Double(column) / Double(count - 1), band = place * Double(reach.count - 1), low = Int(band)
                let level = reach[low] + (band - Double(low)) * (reach[min(low + 1, reach.count - 1)] - reach[low])
                let inside = min(min(place, 1 - place) / Self.end, 1)
                return (exp(Self.growth * level) - 1) / (exp(Self.growth) - 1) * inside * inside * (3 - 2 * inside)
            }
        }
    }

    /// In dBFS, from no height to all of it.
    private static let scale = -66.0...(-31)
    /// Voices have less of the high pitches, so these are shown louder, by this many dB for each octave from 1 kHz.
    private static let tilt = 3.0

    private(set) var moment = Moment()
    private var time: TimeInterval?

    func advance(to now: TimeInterval, levels: AudioLevels?) {
        // After a pause it goes on from where it was.
        let step = min(max(now - (time ?? now), 0), 0.1)
        time = now
        guard step > 0 else { return }
        let spectrum = levels?.spectrum
        let rise = 1 - exp(-step / 0.02), fall = 1 - exp(-step / 0.06)
        for band in moment.reach.indices {
            let target = spectrum.map { Self.reach($0[band], band: band) } ?? 0, now = moment.reach[band]
            moment.reach[band] += (target - now) * (target > now ? rise : fall)
        }
    }

    private static func reach(_ level: Double, band: Int) -> Double {
        let range = AudioLevels.frequencies, place = (Double(band) + 0.5) / Double(AudioLevels.bandCount)
        let octaves = log2(range.lowerBound / 1000 * pow(range.upperBound / range.lowerBound, place))
        return min(max((level + tilt * octaves - scale.lowerBound) / (scale.upperBound - scale.lowerBound), 0), 1)
    }
}
#endif
