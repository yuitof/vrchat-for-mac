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

/// The SWITCHES in the top right corner over the sound, whose dial and waves have their middle at that of the field.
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
    @State private var flow = SoundFlow()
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
            sound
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
    private var sound: some View {
        let waves = MicrophoneWaves(levels: levels, isRunning: isOpen && levels != nil, flow: flow)
        return ZStack {
            waves.mask {
                Rectangle()
                    .overlay(alignment: .topTrailing) { behindSwitches.blendMode(.destinationOut) }
                    .compositingGroup()
            }
            waves.blur(radius: 4).opacity(0.38).mask(alignment: .topTrailing) { behindSwitches }
        }
    }

    /// A soft shape around them, in the space of the waves.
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

/// The microphone's sound as the game gets it, after all that changes it: waves of white light that flow through each other,
/// like Siri's but without color. From left to right are the pitches from low to high, and a wave grows up and down from the
/// middle as the pitches there get louder. Silence is a line.
@available(macOS 26.0, *)
private struct MicrophoneWaves: View {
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
                let middle = size.height / 2
                // Overlapping waves add up to white.
                context.blendMode = .plusLighter
                for wave in SoundFlow.waves {
                    let heights = moment.heights(of: wave, count: Int(size.width / 2) + 1).map { $0 * (middle - 1) }
                    let tallest = heights.max() ?? 0
                    guard tallest > 0.3 else { continue }
                    let top = Self.curve(heights, size: size, up: -1), bottom = Self.curve(heights, size: size, up: 1)
                    var body = top
                    body.addPath(bottom)
                    // Light in the middle that thins out to the crests.
                    let light = Gradient(stops: [.init(color: .white.opacity(0.1 * wave.light), location: 0),
                                                 .init(color: .white.opacity(wave.light), location: 0.5),
                                                 .init(color: .white.opacity(0.1 * wave.light), location: 1)])
                    context.fill(body, with: .linearGradient(light, startPoint: CGPoint(x: 0, y: middle - tallest),
                                                             endPoint: CGPoint(x: 0, y: middle + tallest)))
                    let edge = GraphicsContext.Shading.color(.white.opacity(0.75 * wave.light * min(tallest / 5, 1)))
                    context.stroke(top, with: edge, lineWidth: 1)
                    context.stroke(bottom, with: edge, lineWidth: 1)
                }
                let line = Gradient(stops: [.init(color: .clear, location: 0), .init(color: .white.opacity(0.7), location: 0.12),
                                            .init(color: .white.opacity(0.7), location: 0.88), .init(color: .clear, location: 1)])
                context.fill(Path(CGRect(x: 0, y: middle - 0.75, width: size.width, height: 1.5)),
                             with: .linearGradient(line, startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// From the left end to the right end, through HEIGHTS over or under the middle.
    private static func curve(_ heights: [Double], size: CGSize, up: Double) -> Path {
        let step = size.width / CGFloat(max(heights.count - 1, 1))
        return Path { $0.addLines(heights.enumerated().map { CGPoint(x: CGFloat($0) * step, y: size.height / 2 + up * $1) }) }
    }
}

/// The waves' movement. They follow the sound at once when it gets louder and sink slowly.
@available(macOS 26.0, *)
@MainActor
private final class SoundFlow {
    struct Wave {
        /// How many bands it smooths: a wide one is a slow swell, a narrow one shows each pitch.
        let width: Double
        /// Crests over the whole width, and how many of them pass each second. Below 0 they go to the left.
        let crests: Double, speed: Double
        let start: Double
        let height: Double
        let light: Double
    }

    struct Moment {
        /// Of each band, from 0 to 1.
        var reach = [Double](repeating: 0, count: AudioLevels.bandCount)
        /// In seconds.
        var flowed = 0.0

        /// COUNT places from left to right, from 0 to 1.
        func heights(of wave: Wave, count: Int) -> [Double] {
            (0..<count).map { index in
                let place = Double(index) / Double(max(count - 1, 1)), middle = place * Double(reach.count) - 0.5
                var sum = 0.0, weights = 0.0
                let near = Int(3 * wave.width) + 1
                for band in max(Int(middle) - near, 0)...min(Int(middle) + near, reach.count - 1) {
                    let distance = (Double(band) - middle) / wave.width, weight = exp(-0.5 * distance * distance)
                    sum += weight * reach[band]
                    weights += weight
                }
                let crest = 0.5 + 0.5 * sin(2 * .pi * (wave.crests * place - wave.speed * flowed + wave.start))
                // It comes out of the line at both ends.
                let end = min(place, 1 - place) / 0.14, inside = end < 1 ? end * end * (3 - 2 * end) : 1
                return wave.height * sum / weights * (0.12 + 0.88 * crest * crest) * inside
            }
        }
    }

    static let waves = [Wave(width: 4.2, crests: 1.3, speed: 0.34, start: 0.15, height: 1, light: 0.2),
                        Wave(width: 3, crests: 2.1, speed: -0.46, start: 0.6, height: 0.92, light: 0.26),
                        Wave(width: 2.2, crests: 3, speed: 0.62, start: 0.35, height: 0.8, light: 0.32),
                        Wave(width: 1.6, crests: 4.2, speed: -0.8, start: 0.85, height: 0.62, light: 0.42)]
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
        // Louder sound flows faster.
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
