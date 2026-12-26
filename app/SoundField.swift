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

/// The SWITCHES in the top right corner over the sound, whose dial and wave have their middle at that of the field.
@available(macOS 26.0, *)
struct SoundField<Switches: View>: View {
    /// Its size, with the height of the bar beside it.
    static var size: CGSize { CGSize(width: 300, height: 124) }
    /// Around the switches and between them, as in the bar.
    private static var inset: CGFloat { 7 }
    /// Around the sound.
    private static var margins: CGSize { CGSize(width: 13, height: 13) }

    @Binding var audio: AudioSettings
    /// Of the running virtual machine.
    let levels: AudioLevels?
    let isOpen: Bool
    @ViewBuilder let switches: Switches
    @State private var switchesHeight: CGFloat = 0
    @State private var flow = SoundFlow()
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: 14) {
            ThresholdDial(audio: $audio)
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
        MicrophoneWave(levels: levels, isRunning: isOpen && levels != nil, flow: flow)
            .frame(height: max(Self.size.height - 2 * (Self.inset + switchesHeight + 3), 0))
    }
}

/// A dial for the noise gate's level. The pin with the number stays in the middle, and the marks, one for each dB, turn
/// under its line.
@available(macOS 26.0, *)
private struct ThresholdDial: View {
    /// From one mark to the next.
    static let step: CGFloat = 7
    /// How many marks there are up and down from the line, with one that comes or goes.
    private static let reach = 7
    private static let markWidth: CGFloat = 11
    /// Of the line, before the marks and after them.
    private static let lineStart: CGFloat = 9, lineEnd: CGFloat = 4

    @Binding var audio: AudioSettings
    @State private var move: GateMove?
    /// How far the drag had gone at the last change.
    @State private var dragged: CGFloat = 0
    @GestureState private var isDragging = false

    var body: some View {
        ZStack(alignment: .leading) {
            Color.clear.frame(width: ThresholdPin.head.width + Self.lineStart + Self.markWidth + Self.lineEnd)
            Animated(Double(audio.gatePlace)) { place in
                ZStack(alignment: .leading) {
                    ForEach(-Self.reach...Self.reach, id: \.self) { index in
                        // Up from the line, in marks. They go up with the fingers.
                        let distance = place - place.rounded() + Double(index)
                        Capsule()
                            .fill(.white)
                            .frame(width: Self.markWidth, height: 1)
                            .opacity(Self.brightness(abs(distance)))
                            .offset(x: ThresholdPin.head.width + Self.lineStart, y: -distance * Self.step)
                    }
                }
            }
            // White like a switch that is on, and like one that is off without the gate.
            ThresholdPin()
                .fill(.white.opacity(audio.gate ? 0.96 : 0.24))
                .frame(height: ThresholdPin.head.height)
                .overlay(alignment: .leading) {
                    Group { if audio.gate { Counter(value: audio.gateLevel) } else { Text("Off") } }
                        .font(.system(size: 12, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(audio.gate ? .black : .white)
                        .fixedSize()
                        .frame(width: ThresholdPin.head.width)
                        .accessibilityHidden(true)
                }
                .animation(.easeOut(duration: 0.2), value: audio.gate)
        }
        .fixedSize(horizontal: true, vertical: false)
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

/// A round head on the left that flows into a line to the right.
@available(macOS 26.0, *)
private struct ThresholdPin: Shape {
    static let head = CGSize(width: 40, height: 23)
    private static let lineWidth: CGFloat = 2.5
    /// Of the curves between the head and the line.
    private static let neck: CGFloat = 9

    func path(in rect: CGRect) -> Path {
        let radius = rect.height / 2, half = Self.lineWidth / 2, middle = rect.midY
        let left = CGPoint(x: rect.minX + radius, y: middle), right = CGPoint(x: rect.minX + Self.head.width - radius, y: middle)
        // The neck's circles touch the head and the line.
        let rise = half + Self.neck, reach = radius + Self.neck, run = (reach * reach - rise * rise).squareRoot()
        let turn = Angle(radians: atan2(rise, run))
        return Path {
            $0.addArc(center: left, radius: radius, startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false)
            $0.addArc(center: right, radius: radius, startAngle: .degrees(-90), endAngle: -turn, clockwise: false)
            $0.addArc(center: CGPoint(x: right.x + run, y: middle - rise), radius: Self.neck,
                      startAngle: .degrees(180) - turn, endAngle: .degrees(90), clockwise: true)
            $0.addArc(center: CGPoint(x: rect.maxX - half, y: middle), radius: half,
                      startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
            $0.addArc(center: CGPoint(x: right.x + run, y: middle + rise), radius: Self.neck,
                      startAngle: .degrees(-90), endAngle: .degrees(-180) + turn, clockwise: true)
            $0.addArc(center: right, radius: radius, startAngle: turn, endAngle: .degrees(90), clockwise: false)
            $0.closeSubpath()
        }
    }
}

/// The microphone's sound as the game gets it, after all that changes it: one plain white wave. On the left are
/// the low pitches with long waves, on the right the high ones with short waves, and it is higher where the pitches are
/// louder. It is gone at both ends.
/// Silence is a line.
@available(macOS 26.0, *)
private struct MicrophoneWave: View {
    private static let lineWidth: CGFloat = 1.5

    let levels: AudioLevels?
    let isRunning: Bool
    let flow: SoundFlow
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isRunning)) { timeline in
            let _ = flow.advance(to: timeline.date.timeIntervalSinceReferenceDate, levels: levels, isStill: reducesMotion)
            // A new value for each frame: SwiftUI does not see that the flow has changed.
            let moment = flow.moment
            Canvas { context, size in
                let middle = size.height / 2, count = Int(size.width) + 1, step = size.width / CGFloat(max(count - 1, 1))
                let heights = moment.heights(count: count).map { Self.lineWidth / 2 + $0 * (middle - Self.lineWidth / 2) }
                let top = heights.enumerated().map { CGPoint(x: CGFloat($0) * step, y: middle - $1) }
                let bottom = heights.enumerated().reversed().map { CGPoint(x: CGFloat($0) * step, y: middle + $1) }
                context.fill(Path { $0.addLines(top + bottom) }, with: .color(.white.opacity(0.9)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The wave's movement. It follows the sound at once when it gets louder and sinks slowly.
@available(macOS 26.0, *)
@MainActor
private final class SoundFlow {
    struct Moment {
        /// How many bands it smooths.
        private static let width = 2.5
        /// How many crests would fit in the whole width, at the left end and at the right end.
        private static let crests = 1.0...5.0
        /// They sway back and forth: how far to each side, in crests, and how often each second.
        private static let sway = 0.3, pace = 0.45

        /// Of each band, from 0 to 1.
        var reach = [Double](repeating: 0, count: AudioLevels.bandCount)
        /// In seconds.
        var flowed = 0.0

        /// COUNT places from left to right, from 0 to 1.
        func heights(count: Int) -> [Double] {
            (0..<count).map { index in
                let place = Double(index) / Double(max(count - 1, 1)), middle = place * Double(reach.count - 1)
                var sum = 0.0, weights = 0.0
                let near = Int(3 * Self.width) + 1
                for band in max(Int(middle) - near, 0)...min(Int(middle) + near, reach.count - 1) {
                    let distance = (Double(band) - middle) / Self.width, weight = exp(-0.5 * distance * distance)
                    sum += weight * reach[band]
                    weights += weight
                }
                let crests = Self.crests.lowerBound * place + (Self.crests.upperBound - Self.crests.lowerBound) * place * place / 2
                let crest = 0.5 + 0.5 * sin(2 * .pi * (crests - Self.sway * sin(2 * .pi * Self.pace * flowed)))
                // Also a quiet voice can be seen well.
                let loudness = 1 - exp(-2.6 * sum / weights)
                return loudness * (0.2 + 0.8 * crest) * sin(.pi * place)
            }
        }
    }

    /// In dBFS, from no height to all of it.
    private static let scale = -72.0...(-26)
    /// Voices have less of the high pitches, so these are shown louder, by this many dB for each octave from 1 kHz.
    private static let tilt = 3.0

    private(set) var moment = Moment()
    private var time: TimeInterval?

    func advance(to now: TimeInterval, levels: AudioLevels?, isStill: Bool) {
        // After a pause it goes on from where it was.
        let step = min(max(now - (time ?? now), 0), 0.1)
        time = now
        guard step > 0 else { return }
        let spectrum = levels?.spectrum
        // Louder sound sways faster.
        if !isStill { moment.flowed += step * (0.6 + 1.2 * (moment.reach.max() ?? 0)) }
        let rise = 1 - exp(-step / 0.03), fall = 1 - exp(-step / 0.14)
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
