// SPDX-License-Identifier: MIT
//
// What is in the game window's sound field (ADR-0054): the microphone's sound now as others hear it (ADR-0056), with
// sliders for the voice's loudness and the noise gate's level. Two fingers that swipe up or down move them.
#if compiler(>=6.2)
import SwiftUI

/// What the field's two sliders set.
@available(macOS 26.0, *)
enum SoundSlider {
    /// How loud the automatic gain makes the voice.
    case target
    /// The noise gate's level.
    case threshold

    func place(in audio: AudioSettings) -> Double { self == .target ? audio.targetPlace : audio.gatePlace }

    /// It is off all the way down, and the target also at the threshold.
    func isOn(in audio: AudioSettings) -> Bool { self == .target ? audio.automaticGain : audio.gate }

    /// Of its line through the sound, and of its long mark.
    var color: Color { self == .target ? .white.opacity(0.6) : Color(red: 1, green: 0.27, blue: 0.25) }

    var help: String {
        switch self {
        case .target:
            "Loudness of your voice: swipe up or down here with two fingers.\n\nThe automatic gain brings your voice to this level, a little at a time while you speak. Swipe up if others find you too quiet, and down if you are too loud. Down at the red line, or all the way down, the automatic gain is off."
        case .threshold:
            "Threshold of the noise gate: swipe up or down with two fingers.\n\nWhile you are quieter than this, others do not hear you. The sound beside it still shows, dimmed below the red line. Swipe up if others hear people around you. Swipe down if your own words are cut off. All the way down, the gate is off."
        }
    }
}

/// Where the sliders are while they move, and what two fingers do to them.
@available(macOS 26.0, *)
@MainActor
final class SoundSliders: ObservableObject {
    /// In dBFS, between two marks. A slider that rests is where its setting is.
    @Published fileprivate(set) var moving: [SoundSlider: Double] = [:]
    /// The one that a swipe moves, which is the threshold's unless the pointer is over the other one.
    var swiped = SoundSlider.threshold
    private var move: SliderMove?
    private var time: TimeInterval = 0
    private var rest: Task<Void, Never>?

    /// In dBFS. Off is at the bottom, and for the target at the threshold.
    func level(of slider: SoundSlider, in audio: AudioSettings) -> Double {
        if slider.isOn(in: audio) { return moving[slider] ?? slider.place(in: audio) }
        return slider == .target ? level(of: .threshold, in: audio) : AudioSettings.levelRange.lowerBound
    }

    /// Moves a slider with two fingers or a mouse wheel. Up is louder, whichever way the Mac scrolls. A swipe stays with its
    /// slider, also in the scrolling that it leaves behind (inertia).
    func scroll(_ event: NSEvent, in audio: inout AudioSettings) {
        rest?.cancel()
        if event.phase.contains(.began) || event.timestamp - time > 0.5 { move = nil }
        // Inertia only goes on with a swipe on the sliders, not with one from before the field opened.
        guard move != nil || event.momentumPhase == [] else { return }
        time = event.timestamp
        let current = move ?? SliderMove(swiped, audio, self)
        move = current
        let change = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            current.move(by: change / LevelSlider.speed, in: &audio)
        } else if change != 0 {
            // A wheel goes at least one mark at a time.
            current.move(by: (change < 0 ? -1 : 1) * max(abs(change).rounded(), 1) * AudioSettings.mark, in: &audio)
        }
        let hasEnded = !event.momentumPhase.isDisjoint(with: [.ended, .cancelled])
        // Inertia may follow when the fingers leave. They can also rest on the way.
        let mayEnd = !event.phase.isDisjoint(with: [.ended, .cancelled]) || event.phase == [] && event.momentumPhase == []
        if hasEnded { current.rest() } else if mayEnd {
            rest = Task {
                guard (try? await Task.sleep(for: .milliseconds(80))) != nil else { return }
                current.rest()
            }
        }
    }
}

/// A slider on its way. Its setting is always at the closest mark.
@available(macOS 26.0, *)
@MainActor
final class SliderMove {
    private let slider: SoundSlider
    private let sliders: SoundSliders
    /// In dBFS, down to where it is off.
    private(set) var place: Double
    /// The level for when it is off.
    private let kept: Double
    /// The target that the threshold cannot go over. It is off while the threshold is there.
    private let limit: Double?
    /// From one tick of the trackpad to the next, in dB.
    private let feel: Double

    init(_ slider: SoundSlider, _ audio: AudioSettings, _ sliders: SoundSliders, feel: Double = AudioSettings.mark) {
        (self.slider, self.sliders, self.feel) = (slider, sliders, feel)
        place = slider.place(in: audio)
        kept = slider == .target ? audio.target : audio.gateLevel
        limit = slider == .threshold && audio.automaticGain ? audio.target : nil
    }

    func move(by change: Double, in audio: inout AudioSettings) {
        let wereOn = [audio.gate, audio.automaticGain], old = sliders.level(of: slider, in: audio) / feel
        place = min(max(place + change, slider == .target ? audio.gatePlace : AudioSettings.off),
                    limit ?? AudioSettings.levelRange.upperBound)
        let level = AudioSettings.atMark(place)
        switch slider {
        case .target: audio.moveTarget(to: level, keeping: kept)
        case .threshold:
            audio.moveGate(to: level, keeping: kept)
            if let limit { audio.automaticGain = !audio.gate || audio.gateLevel < limit }
        }
        sliders.moving[slider] = max(place, AudioSettings.levelRange.lowerBound)
        // The trackpad ticks when another mark gets the closest to the line, and where something turns on or off.
        let new = sliders.level(of: slider, in: audio) / feel
        if wereOn != [audio.gate, audio.automaticGain] || new.rounded() != old.rounded() {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    /// Goes to the closest mark.
    func rest() { sliders.moving[slider] = nil }

    /// By one mark, or from the lowest level to off and back.
    func step(up: Bool, in audio: inout AudioSettings) {
        let lowest = AudioSettings.levelRange.lowerBound
        move(by: (up ? max(place + AudioSettings.mark, lowest) : place > lowest ? place - AudioSettings.mark : AudioSettings.off) - place, in: &audio)
        rest()
    }
}

/// The sound between the threshold's slider and the target's, and the SWITCHES side by side over its top right corner.
@available(macOS 26.0, *)
struct SoundField<Switches: View>: View {
    /// Its size, with the height of the bar beside it. With that bar and the gap between them it is as wide as the settings' field,
    /// which goes under the bar (SidebarLayout.settingsWidth).
    static var size: CGSize { CGSize(width: 350, height: 124) }
    /// Above the switches and between them, as in the bar.
    private static var inset: CGFloat { 7 }
    /// Around the sliders. The sound is between them, from the same bottom up to the switches.
    private static var margins: CGSize { CGSize(width: 16, height: 15.5) }

    @Binding var audio: AudioSettings
    /// Of the running virtual machine.
    let levels: AudioLevels?
    let isOpen: Bool
    @ObservedObject var sliders: SoundSliders
    @ViewBuilder let switches: Switches
    @State private var switchesSize = CGSize.zero
    @State private var motion = DotMotion()
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: 14) {
            LevelSlider(slider: .threshold, audio: $audio, sliders: sliders)
            sound
            LevelSlider(slider: .target, audio: $audio, sliders: sliders)
                .onHover { sliders.swiped = $0 ? .target : .threshold }
                .onDisappear { sliders.swiped = .threshold }
        }
        .padding(.horizontal, Self.margins.width)
        .padding(.vertical, Self.margins.height)
        .animation(moves, value: [SoundSlider.threshold, .target].map { sliders.level(of: $0, in: audio) })
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Microphone")
    }

    private var moves: Animation? { reducesMotion ? nil : .interactiveSpring(response: 0.16, dampingFraction: 0.9) }

    private var sound: some View {
        MicrophoneDots(levels: levels, threshold: DotMotion.reach(sliders.level(of: .threshold, in: audio)),
                       cover: (switchesSize, Self.inset + Self.margins.height + MicrophoneDots.height - Self.size.height),
                       isRunning: isOpen && levels != nil, motion: motion)
            .overlay { LevelLines(audio: $audio, sliders: sliders) }
            .frame(height: MicrophoneDots.height)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .overlay(alignment: .topTrailing) {
                HStack(spacing: Self.inset) { switches }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { switchesSize = $0 }
                    .offset(y: Self.inset - Self.margins.height)
            }
    }
}

/// A slider beside the sound. It rests only where its long mark is level with its line through the sound.
@available(macOS 26.0, *)
private struct LevelSlider: View {
    /// How far the pointer or the fingers go for 1 dB. That is a little more than the marks do.
    nonisolated static let speed: CGFloat = 20

    let slider: SoundSlider
    @Binding var audio: AudioSettings
    let sliders: SoundSliders
    @State private var drag: LevelDrag?
    @GestureState private var isDragging = false

    var body: some View {
        LevelMarks(slider: slider, level: sliders.level(of: slider, in: audio),
                   color: slider.isOn(in: audio) ? slider.color : audio.gate || audio.automaticGain ? nil : .white.opacity(0.25))
        .contentShape(Rectangle().inset(by: -8))
        .gesture(DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { follow($0.translation.height) }
            .onEnded { follow($0.translation.height) })
        .onChange(of: isDragging) { if !isDragging { (drag, _) = (nil, drag?.move.rest()) } }
        .focusable(interactions: .activate)
        .onMoveCommand { direction in
            if direction == .up { SliderMove(slider, audio, sliders).step(up: true, in: &audio) }
            if direction == .down { SliderMove(slider, audio, sliders).step(up: false, in: &audio) }
        }
        .help(slider.help)
        .accessibilityRepresentation {
            VStack {
                switch slider {
                case .target: TargetRepresentation(audio: $audio)
                case .threshold: GateRepresentation(audio: $audio)
                }
            }
        }
    }

    private func follow(_ distance: CGFloat) {
        let current = drag ?? LevelDrag(SliderMove(slider, audio, sliders), speed: Self.speed)
        drag = current
        current.follow(distance, &audio)
    }
}

/// A slider's marks, one for each half dB, which go much faster than its line through the sound. The one that is closest to the
/// line gets long and gets its color, but only when it has been the closest for a moment, so not while the slider goes fast. It
/// gets short again as soon as another one is closer. While only what this slider sets is off, all are short. With both off, each slider has a dim long one at the bottom.
@available(macOS 26.0, *)
private struct LevelMarks: View {
    /// From one mark to the next.
    private static let step: CGFloat = 8
    /// How long a mark is the closest before it gets long.
    private static let delay = Duration.milliseconds(120)

    let slider: SoundSlider
    let level: Double
    /// Of the long mark, if there is one.
    let color: Color?
    /// None until the closest one has been that for long enough.
    @State private var long: Int?

    var body: some View {
        let closest = Int((level / AudioSettings.mark).rounded())
        Animated(level) { level in
            GeometryReader { space in
                let height = space.size.height, position = level / AudioSettings.mark, middle = Int(position.rounded())
                // The sound has the same bottom.
                let line = height - MicrophoneDots.height + MicrophoneDots.top(of: DotMotion.reach(level), in: MicrophoneDots.height)
                let reach = Int(height / Self.step) + 1
                ForEach(middle - reach...middle + reach, id: \.self) { index in
                    let y = line + (Double(index) - position) * Self.step
                    LevelMark(isLong: color != nil && index == closest && index == long, color: color ?? slider.color,
                              brightness: Self.brightness(min(y, height - y) / height),
                              // The long one goes from the edge toward the sound.
                              side: slider == .threshold ? .leading : .trailing)
                        .opacity(Self.visible(min(y, height - y)))
                        .position(x: space.size.width / 2, y: y)
                        .transition(.identity)
                }
            }
        }
        .frame(width: LevelMark.longWidth)
        // In a very fast swipe, one can be past the end before it is clear.
        .clipShape(Rectangle().inset(by: -5))
        .onAppear { long = closest }
        .task(id: closest) {
            guard long != closest else { return }
            long = nil
            // Another one that gets the closest cancels this.
            if (try? await Task.sleep(for: Self.delay)) != nil { long = closest }
        }
    }

    /// Of a mark at DISTANCE from the closer end. One that was long is still in color when a fast swipe takes it past the end.
    private static func visible(_ distance: Double) -> Double { min(max(1 + distance / 5, 0), 1) }

    /// Of a mark at DISTANCE from the closer end, as a part of the whole length. It gets clear toward the end.
    private static func brightness(_ distance: Double) -> Double {
        let part = min(max(distance / 0.4, 0), 1)
        return 0.6 * part * part * (3 - 2 * part)
    }
}

/// A mark of a slider. It grows and gets its color in the same time however fast the slider goes.
@available(macOS 26.0, *)
private struct LevelMark: View {
    private static let shortWidth: CGFloat = 11
    static let longWidth: CGFloat = 18

    let isLong: Bool
    let color: Color
    /// While it is short.
    let brightness: Double
    let side: Alignment

    var body: some View {
        // Only this part is animated. The brightness and the place go with the slider.
        Animated(isLong ? 1.0 : 0) { part in
            ZStack {
                Capsule().fill(.white.opacity(brightness * (1 - part)))
                Capsule().fill(color).opacity(part)
            }
            .frame(width: Self.shortWidth + (Self.longWidth - Self.shortWidth) * part, height: 1 + 0.5 * part)
            .frame(width: Self.longWidth, alignment: side)
        }
        .animation(.easeOut(duration: 0.1), value: isLong)
    }
}

/// A drag of a slider or its line.
@available(macOS 26.0, *)
@MainActor
private final class LevelDrag {
    /// How far a line goes for 1 dB.
    nonisolated static let lineSpeed = (MicrophoneDots.top(of: 0, in: MicrophoneDots.height) - MicrophoneDots.top(of: 1, in: MicrophoneDots.height))
        / (DotMotion.scale.upperBound - DotMotion.scale.lowerBound)

    let move: SliderMove
    /// In points for 1 dB.
    private let speed: CGFloat
    private let start: Double

    init(_ move: SliderMove, speed: CGFloat) { (self.move, self.speed, start) = (move, speed, move.place) }

    /// DISTANCE is down from where it began. Back from beyond an end, it is under the pointer again.
    func follow(_ distance: CGFloat, _ audio: inout AudioSettings) {
        move.move(by: start - distance / speed - move.place, in: &audio)
    }
}

/// What the sliders are set to, through the sound. The lines can be dragged too. One is gone while what it shows is off.
@available(macOS 26.0, *)
private struct LevelLines: View {
    private static let shown = [SoundSlider.target, .threshold]
    /// How far above and below a line a drag can begin.
    private static let reach: CGFloat = 8

    @Binding var audio: AudioSettings
    let sliders: SoundSliders
    @State private var drag: LevelDrag?
    @GestureState private var isDragging = false

    var body: some View {
        GeometryReader { space in
            let height = space.size.height
            ZStack {
                ForEach(Self.shown, id: \.self) { slider in
                    Capsule()
                        .fill(slider.color)
                        .frame(width: space.size.width, height: 1.5)
                        .position(x: space.size.width / 2, y: top(of: slider, in: height))
                        .opacity(slider.isOn(in: audio) ? 1 : 0)
                }
            }
            .contentShape(Path { path in
                for slider in Self.shown where slider.isOn(in: audio) {
                    path.addRect(CGRect(x: 0, y: top(of: slider, in: height) - Self.reach, width: space.size.width, height: 2 * Self.reach))
                }
            })
            .gesture(DragGesture(minimumDistance: 0)
                .updating($isDragging) { _, isDragging, _ in isDragging = true }
                .onChanged { follow($0, in: height) }
                .onEnded { follow($0, in: height) })
        }
        .onChange(of: isDragging) { if !isDragging { (drag, _) = (nil, drag?.move.rest()) } }
        .accessibilityHidden(true)
    }

    private func top(of slider: SoundSlider, in height: CGFloat) -> CGFloat {
        MicrophoneDots.top(of: DotMotion.reach(sliders.level(of: slider, in: audio)), in: height)
    }

    /// It begins with the closer line.
    private func follow(_ gesture: DragGesture.Value, in height: CGFloat) {
        if drag == nil {
            let distance = { abs(top(of: $0, in: height) - gesture.startLocation.y) }
            guard let slider = Self.shown.filter({ $0.isOn(in: audio) }).min(by: { distance($0) < distance($1) }) else { return }
            // The line goes fast, so a tick of the trackpad at each mark would be too much.
            drag = LevelDrag(SliderMove(slider, audio, sliders, feel: 5), speed: LevelDrag.lineSpeed)
        }
        drag?.follow(gesture.translation.height, &audio)
    }
}

/// The microphone's sound as the noise gate gets it, after all else that changes it, in round dots. Each column is a pitch, from low at
/// the left to high at the right, and grows up from the bottom as that pitch gets louder. Its top three dots get smaller
/// toward the tip. Silence is a row of small dots. Dots under the noise gate's line are dimmed, and those around the switches
/// are blurred and dimmed.
@available(macOS 26.0, *)
private struct MicrophoneDots: View {
    /// From one dot to the next, in both directions.
    nonisolated private static let step: CGFloat = 5.2
    /// Of the largest dots. A little is left between them.
    nonisolated private static let size: CGFloat = 4.7
    /// How far around the switches the dots are blurred and dimmed.
    private static let halo: CGFloat = 10
    /// Of 12 dots, which end 7 points under the switches.
    nonisolated static let height = 11 * step + size

    let levels: AudioLevels?
    /// How high the noise gate's line is, from 0 to 1.
    let threshold: Double
    /// The switches' size, and how far they are under the top. They are at the right.
    let cover: (size: CGSize, top: CGFloat)
    let isRunning: Bool
    let motion: DotMotion

    /// How many dots there are over the one at the bottom.
    nonisolated private static func rows(in height: CGFloat) -> Int { max(Int(((height - size) / step).rounded()), 0) }

    /// Where a column of that height, from 0 to 1, ends.
    nonisolated static func top(of reach: Double, in height: CGFloat) -> CGFloat {
        height - size / 2 - reach * CGFloat(rows(in: height)) * step
    }

    var body: some View {
        // The dimmed part goes with the line.
        Animated(threshold) { dots(below: $0) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func dots(below threshold: Double) -> some View {
        GeometryReader { space in
            let columns = max(Int((space.size.width - Self.size) / Self.step) + 1, 2), rows = Self.rows(in: space.size.height) + 1
            TimelineView(.animation(minimumInterval: 1 / 60, paused: !isRunning)) { timeline in
                let _ = motion.advance(to: timeline.date.timeIntervalSinceReferenceDate, levels: levels, columns: columns, rows: rows)
                // A new value for each frame: SwiftUI does not see that the motion has changed.
                let scales = motion.scales
                Canvas { context, size in
                    // In the middle of the space, also with a part of a dot left over.
                    let start = (size.width - CGFloat(columns - 1) * Self.step) / 2
                    let line = Self.top(of: threshold, in: size.height)
                    var bright = Path(), dimmed = Path()
                    for (index, scale) in scales.enumerated() where scale > 0.02 {
                        let (column, row) = index.quotientAndRemainder(dividingBy: rows), width = Self.size * scale
                        let x = start + CGFloat(column) * Self.step, y = size.height - Self.size / 2 - CGFloat(row) * Self.step
                        let dot = CGRect(x: x - width / 2, y: y - width / 2, width: width, height: width)
                        if y > line { dimmed.addEllipse(in: dot) } else { bright.addEllipse(in: dot) }
                    }
                    func fill(_ context: GraphicsContext) {
                        context.fill(bright, with: .color(.white.opacity(0.8)))
                        context.fill(dimmed, with: .color(.white.opacity(0.3)))
                    }
                    // One picture becomes the other over a soft edge.
                    let covered = CGRect(origin: CGPoint(x: size.width - cover.size.width, y: cover.top), size: cover.size)
                        .insetBy(dx: -Self.halo, dy: -Self.halo)
                    func mask(_ layer: inout GraphicsContext) {
                        layer.addFilter(.blur(radius: Self.halo / 2))
                        layer.fill(Capsule().path(in: covered), with: .color(.white))
                    }
                    context.drawLayer { layer in
                        layer.clipToLayer(options: .inverse) { mask(&$0) }
                        fill(layer)
                    }
                    context.drawLayer { layer in
                        layer.clipToLayer { mask(&$0) }
                        layer.opacity = 0.35
                        layer.drawLayer { blurred in
                            blurred.addFilter(.blur(radius: 2.5))
                            fill(blurred)
                        }
                    }
                }
            }
        }
    }
}

/// The columns' heights and their dots. The heights follow the sound at once when it gets louder, and sink a little slower.
/// A dot grows from nothing when it appears, and shrinks to nothing when it goes.
@available(macOS 26.0, *)
@MainActor
private final class DotMotion {
    /// In dBFS, from no height to all of it. The sliders go over all of it.
    nonisolated static let scale = AudioSettings.levelRange
    /// At each end the columns get lower over this part of the width.
    private static let end = 0.2
    /// Of a column's top dots, from the highest down. All under them are as large as they can be.
    private static let tip = [0.4, 0.6, 0.8]
    /// In seconds, in which a dot gets through 63% of the way to its size.
    private static let growth = 0.06

    /// Of each band, from 0 to 1.
    private var reach = [Double](repeating: 0, count: AudioLevels.bandCount)
    /// Of each dot, from 0 to 1: column by column from the left, and each from the bottom.
    private(set) var scales: [Double] = []
    private var rows = 0
    private var time: TimeInterval?

    func advance(to now: TimeInterval, levels: AudioLevels?, columns: Int, rows: Int) {
        // After a pause it goes on from where it was.
        let step = min(max(now - (time ?? now), 0), 0.1)
        time = now
        if step > 0 {
            let spectrum = levels?.spectrum
            let rise = 1 - exp(-step / 0.02), fall = 1 - exp(-step / 0.06)
            for band in reach.indices {
                let target = spectrum.map { Self.reach($0[band]) } ?? 0, now = reach[band]
                reach[band] += (target - now) * (target > now ? rise : fall)
            }
        }
        // In a space of another size all dots are other ones, which are there at once.
        let isNew = rows != self.rows || scales.count != columns * rows
        if isNew { (scales, self.rows) = ([Double](repeating: 0, count: columns * rows), rows) }
        let part = isNew ? 1 : 1 - exp(-step / Self.growth)
        for column in 0..<columns {
            // The one at the bottom is always there.
            let highest = Int((height(at: Double(column) / Double(columns - 1)) * Double(rows - 1)).rounded())
            for row in 0..<rows {
                let below = highest - row
                let target = below < 0 ? 0 : below < Self.tip.count ? Self.tip[below] : 1
                scales[column * rows + row] += (target - scales[column * rows + row]) * part
            }
        }
    }

    /// Of the column at PLACE, from 0 at the left to 1 at the right. The height is from 0 to 1.
    private func height(at place: Double) -> Double {
        let band = place * Double(reach.count - 1), low = Int(band)
        let level = reach[low] + (band - Double(low)) * (reach[min(low + 1, reach.count - 1)] - reach[low])
        let inside = min(min(place, 1 - place) / Self.end, 1)
        return level * inside * inside * (3 - 2 * inside)
    }

    nonisolated static func reach(_ level: Double) -> Double {
        min(max((level - scale.lowerBound) / (scale.upperBound - scale.lowerBound), 0), 1)
    }
}
#endif
