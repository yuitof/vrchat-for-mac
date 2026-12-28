// SPDX-License-Identifier: MIT
//
// What is in the game window's sound field (ADR-0054): the microphone's sound now as others hear it (ADR-0056), with a
// slider for the noise gate's level. Two fingers that swipe up or down move it.
#if compiler(>=6.2)
import SwiftUI

/// Where the noise gate's slider is while it moves, and what two fingers do to it.
@available(macOS 26.0, *)
@MainActor
final class GateSlider: ObservableObject {
    /// Of the line through the sound, and of the slider's long mark.
    static let color = Color.white.opacity(0.6)

    /// In dBFS, between two marks. While it rests it is where its setting is.
    @Published fileprivate(set) var moving: Double?
    private var move: SliderMove?
    private var time: TimeInterval = 0
    private var rest: Task<Void, Never>?

    /// In dBFS. Off is at the bottom.
    func level(in audio: AudioSettings) -> Double {
        audio.gate ? moving ?? audio.gateLevel : AudioSettings.levelRange.lowerBound
    }

    /// Moves it with two fingers or a mouse wheel. Up is louder, whichever way the Mac scrolls. The scrolling that a swipe
    /// leaves behind (inertia) moves it too.
    func scroll(_ event: NSEvent, in audio: inout AudioSettings) {
        rest?.cancel()
        if event.phase.contains(.began) || event.timestamp - time > 0.5 { move = nil }
        // Inertia only goes on with a swipe on the field, not with one from before it opened.
        guard move != nil || event.momentumPhase == [] else { return }
        time = event.timestamp
        let current = move ?? SliderMove(self, audio)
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

/// The slider on its way. Its setting is always at the closest mark.
@available(macOS 26.0, *)
@MainActor
final class SliderMove {
    private let slider: GateSlider
    /// In dBFS, down to where it is off.
    private(set) var place: Double
    /// The level for when it is off.
    private let kept: Double
    /// From one tick of the trackpad to the next, in dB.
    private let feel: Double

    init(_ slider: GateSlider, _ audio: AudioSettings, feel: Double = AudioSettings.mark) {
        (self.slider, self.feel) = (slider, feel)
        (place, kept) = (audio.gatePlace, audio.gateLevel)
    }

    func move(by change: Double, in audio: inout AudioSettings) {
        let wasOn = audio.gate, old = slider.level(in: audio) / feel
        place = min(max(place + change, AudioSettings.off), AudioSettings.levelRange.upperBound)
        audio.moveGate(to: AudioSettings.atMark(place), keeping: kept)
        slider.moving = max(place, AudioSettings.levelRange.lowerBound)
        // The trackpad ticks when another mark gets the closest to the line, and where the gate turns on or off.
        if wasOn != audio.gate || (slider.level(in: audio) / feel).rounded() != old.rounded() {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    /// Goes to the closest mark.
    func rest() { slider.moving = nil }

    /// By one mark, or from the lowest level to off and back.
    func step(up: Bool, in audio: inout AudioSettings) {
        let lowest = AudioSettings.levelRange.lowerBound
        move(by: (up ? max(place + AudioSettings.mark, lowest) : place > lowest ? place - AudioSettings.mark : AudioSettings.off) - place, in: &audio)
        rest()
    }
}

/// The noise gate's slider and the sound, with the SWITCHES side by side over its top right corner.
@available(macOS 26.0, *)
struct SoundField<Switches: View>: View {
    /// Its size, with the height of the bar beside it. With that bar and the gap between them it is as wide as the settings' field,
    /// which goes under the bar (SidebarLayout.settingsWidth).
    static var size: CGSize { CGSize(width: 350, height: 124) }
    /// From the switches to the field's edges and between them, as in the bar.
    private static var inset: CGFloat { 7 }
    /// Around the slider and the sound, which have the same bottom. The sound goes up to the switches.
    private static var margins: CGSize { CGSize(width: 16, height: 15.5) }

    @Binding var audio: AudioSettings
    /// Of the running virtual machine.
    let levels: AudioLevels?
    let isOpen: Bool
    @ObservedObject var slider: GateSlider
    @ViewBuilder let switches: Switches
    @State private var switchesSize = CGSize.zero
    @State private var motion = DotMotion()
    @State private var isPressed = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: 14) {
            // Over the water beside the sound, so that it gets its clicks first.
            LevelSlider(audio: $audio, slider: slider).zIndex(1)
            sound
        }
        .padding(.horizontal, Self.margins.width)
        .padding(.vertical, Self.margins.height)
        .animation(reducesMotion ? nil : .interactiveSpring(response: 0.16, dampingFraction: 0.9), value: slider.level(in: audio))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Microphone")
    }

    private var sound: some View {
        let sides = MicrophoneDots.sides, right = CGFloat(sides.right) * MicrophoneDots.step, left = CGFloat(sides.left) * MicrophoneDots.step
        // From the dots' top right corner to that of the switches.
        let corner = CGSize(width: Self.margins.width - Self.inset - right, height: Self.inset + Self.margins.height + MicrophoneDots.fullHeight - Self.size.height)
        return Color.clear
            .frame(height: MicrophoneDots.height)
            // Over the sound and beside it there is only thrown water, up to the field's edges.
            .overlay(alignment: .bottom) {
                ZStack {
                    MicrophoneDots(levels: levels, threshold: DotMotion.reach(slider.level(in: audio)), cover: (switchesSize, corner, Self.inset), isRunning: isOpen, motion: motion)
                    pointerArea
                }
                .frame(height: MicrophoneDots.fullHeight + CGFloat(MicrophoneDots.below) * MicrophoneDots.step)
                .padding(.bottom, -CGFloat(MicrophoneDots.below) * MicrophoneDots.step)
                .padding(.leading, -left)
                .padding(.trailing, -right)
            }
            .overlay { LevelLine(audio: $audio, slider: slider) }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .overlay(alignment: .topTrailing) {
                HStack(spacing: Self.inset) { switches }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { switchesSize = $0 }
                    .offset(x: Self.margins.width - Self.inset, y: Self.inset - Self.margins.height)
            }
    }

    /// Where the pointer plays with the water. The line and the switches are over it and get their clicks first.
    private var pointerArea: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    if !isPressed { motion.click(at: drag.location) }
                    isPressed = true
                    motion.point(at: drag.location)
                }
                .onEnded { _ in isPressed = false })
            .onContinuousHover { phase in
                if case .active(let place) = phase { motion.point(at: place) } else { motion.point(at: nil) }
            }
            .accessibilityHidden(true)
    }
}

/// The slider beside the sound. It rests only where its long mark is level with the line through the sound.
@available(macOS 26.0, *)
private struct LevelSlider: View {
    /// How far the pointer or the fingers go for 1 dB. That is a little more than the marks do.
    nonisolated static let speed: CGFloat = 20

    @Binding var audio: AudioSettings
    let slider: GateSlider
    @State private var drag: LevelDrag?
    @GestureState private var isDragging = false

    var body: some View {
        LevelMarks(level: slider.level(in: audio), color: audio.gate ? GateSlider.color : .white.opacity(0.25))
        .contentShape(Rectangle().inset(by: -8))
        .gesture(DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { follow($0.translation.height) }
            .onEnded { follow($0.translation.height) })
        .onChange(of: isDragging) { if !isDragging { (drag, _) = (nil, drag?.move.rest()) } }
        .focusable(interactions: .activate)
        .onMoveCommand { direction in
            if direction == .up { SliderMove(slider, audio).step(up: true, in: &audio) }
            if direction == .down { SliderMove(slider, audio).step(up: false, in: &audio) }
        }
        .help("Threshold of the noise gate: swipe up or down with two fingers.\n\nWhile you are quieter than this, others do not hear you. The sound beside it still shows, dimmed below the line. Swipe up if others hear people around you. Swipe down if your own words are cut off. All the way down, the gate is off.")
        .accessibilityRepresentation { VStack { GateRepresentation(audio: $audio) } }
    }

    private func follow(_ distance: CGFloat) {
        let current = drag ?? LevelDrag(SliderMove(slider, audio), speed: Self.speed)
        drag = current
        current.follow(distance, &audio)
    }
}

/// The slider's marks, one for each half dB, which go much faster than its line through the sound. The one that is closest to the
/// line gets long and gets its color, but only when it has been the closest for a moment, so not while the slider goes fast. It
/// gets short again as soon as another one is closer. While
/// the gate is off, a dim long one is at the bottom.
@available(macOS 26.0, *)
private struct LevelMarks: View {
    /// From one mark to the next.
    private static let step: CGFloat = 8
    /// How long a mark is the closest before it gets long.
    private static let delay = Duration.milliseconds(120)

    let level: Double
    /// Of the long mark.
    let color: Color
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
                    LevelMark(isLong: index == closest && index == long, color: color,
                              brightness: Self.brightness(min(y, height - y) / height))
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

/// A mark of the slider. It grows and gets its color in the same time however fast the slider goes.
@available(macOS 26.0, *)
private struct LevelMark: View {
    private static let shortWidth: CGFloat = 11
    static let longWidth: CGFloat = 18

    let isLong: Bool
    let color: Color
    /// While it is short.
    let brightness: Double

    var body: some View {
        // Only this part is animated. The brightness and the place go with the slider.
        Animated(isLong ? 1.0 : 0) { part in
            ZStack {
                Capsule().fill(.white.opacity(brightness * (1 - part)))
                Capsule().fill(color).opacity(part)
            }
            .frame(width: Self.shortWidth + (Self.longWidth - Self.shortWidth) * part, height: 1 + 0.5 * part)
            // It grows toward the sound.
            .frame(width: Self.longWidth, alignment: .leading)
        }
        .animation(.easeOut(duration: 0.1), value: isLong)
    }
}

/// A drag of the slider or its line.
@available(macOS 26.0, *)
@MainActor
private final class LevelDrag {
    /// How far the line goes for 1 dB.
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

/// The noise gate's level, through the sound. The line can be dragged too. It is gone while the gate is off.
@available(macOS 26.0, *)
private struct LevelLine: View {
    /// How far above and below it a drag can begin.
    private static let reach: CGFloat = 8

    @Binding var audio: AudioSettings
    let slider: GateSlider
    @State private var drag: LevelDrag?
    @GestureState private var isDragging = false

    var body: some View {
        GeometryReader { space in
            let top = MicrophoneDots.top(of: DotMotion.reach(slider.level(in: audio)), in: space.size.height)
            Capsule()
                .fill(GateSlider.color)
                .frame(width: space.size.width, height: 1.5)
                .position(x: space.size.width / 2, y: top)
                .opacity(audio.gate ? 1 : 0)
                .contentShape(Path { path in
                    guard audio.gate else { return }
                    path.addRect(CGRect(x: 0, y: top - Self.reach, width: space.size.width, height: 2 * Self.reach))
                })
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($isDragging) { _, isDragging, _ in isDragging = true }
                    .onChanged { follow($0.translation.height) }
                    .onEnded { follow($0.translation.height) })
        }
        .onChange(of: isDragging) { if !isDragging { (drag, _) = (nil, drag?.move.rest()) } }
        .accessibilityHidden(true)
    }

    private func follow(_ distance: CGFloat) {
        // The line goes fast, so a tick of the trackpad at each mark would be too much.
        let current = drag ?? LevelDrag(SliderMove(slider, audio, feel: 5), speed: LevelDrag.lineSpeed)
        drag = current
        current.follow(distance, &audio)
    }
}

/// The microphone's sound as the noise gate gets it, after all else that changes it, in round dots. Each column is a pitch, from low at
/// the left to high at the right, and the sound moves through them as water (DotMotion). Silence is a row of small dots.
/// Dots under the noise gate's line are dimmed, and those right behind the switches are blurred and dimmed.
@available(macOS 26.0, *)
private struct MicrophoneDots: View {
    /// From one dot to the next, in both directions.
    nonisolated static let step: CGFloat = 5.2
    /// Of the largest dots. A little is left between them.
    nonisolated static let size: CGFloat = 4.7
    /// Of 12 dots, which end 7 points under the switches.
    nonisolated static let height = CGFloat(ceiling) * step + size
    /// How many dots the loudest sound gets over the one at the bottom.
    nonisolated static let ceiling = 11
    /// Of 20 dots, which end 5 points under the field's top. Only thrown water gets to those over the sound.
    nonisolated static let fullHeight = 19 * step + size
    /// How many columns there are beside the sound, up to 6 points from the field's sides. Only thrown water gets there.
    /// Those at the left go on behind the slider.
    nonisolated static let sides = (left: 8, right: 2)
    /// The first and the last of the columns behind the slider's marks, and how bright they are.
    nonisolated private static let behindSlider = (first: 2, last: 5, part: 0.44)
    /// How many rows there are under the bottom one, up to 5 points from the field's bottom. Only water that falls beside the
    /// sound gets there.
    nonisolated static let below = 2
    /// Toward the field's top the dots get dimmer over this many rows.
    nonisolated private static let fade = 6

    let levels: AudioLevels?
    /// How high the noise gate's line is, from 0 to 1.
    let threshold: Double
    /// The switches' size, how far their top right corner is right of and under that of the dots, and the gap between two.
    let cover: (size: CGSize, corner: CGSize, gap: CGFloat)
    let isRunning: Bool
    let motion: DotMotion

    /// How many dots there are over the one at the bottom.
    nonisolated private static func rows(in height: CGFloat) -> Int { max(Int(((height - size) / step).rounded()), 0) }

    /// Where a column of that height, from 0 to 1, ends.
    nonisolated static func top(of reach: Double, in height: CGFloat) -> CGFloat {
        height - size / 2 - reach * CGFloat(rows(in: height)) * step
    }

    /// How bright the dot at PLACE from an edge is, when COUNT of them get dimmer. The last one is nearly gone.
    nonisolated private static func part(_ place: Int, of count: Int) -> Double {
        let way = min((Double(place) + 0.5) / (Double(count) + 0.5), 1)
        return way * way * (3 - 2 * way)
    }

    /// Of a column from the left: gone at the edge, dim behind the slider's marks, and bright where the sound begins.
    nonisolated private static func leftPart(_ column: Int) -> Double {
        let marks = behindSlider
        return column <= marks.last ? marks.part * part(column, of: marks.first)
            : marks.part + (1 - marks.part) * min(Double(column - marks.last) / Double(sides.left - marks.last), 1)
    }

    var body: some View {
        // The dimmed part goes with the line.
        Animated(threshold) { dots(below: $0) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func dots(below threshold: Double) -> some View {
        GeometryReader { space in
            let columns = max(Int((space.size.width - Self.size) / Self.step) + 1, Self.sides.left + Self.sides.right + 2), rows = Self.rows(in: space.size.height) + 1
            TimelineView(.animation(minimumInterval: 1 / 60, paused: !isRunning)) { timeline in
                let _ = motion.advance(to: timeline.date.timeIntervalSinceReferenceDate, levels: levels, columns: columns, rows: rows, space: space.size, line: threshold * Double(Self.ceiling))
                // A new value for each frame: SwiftUI does not see that the motion has changed.
                let scales = motion.scales
                Canvas { context, size in
                    // In the middle of the space, also with a part of a dot left over.
                    let start = (size.width - CGFloat(columns - 1) * Self.step) / 2
                    let line = size.height - CGFloat(Self.below) * Self.step - Self.height + Self.top(of: threshold, in: Self.height)
                    var bright = Path(), dimmed = Path()
                    // Those beside and under the sound, by how bright they are. The line does not dim them.
                    var beside: [(path: Path, opacity: Double)] = []
                    for (index, scale) in scales.enumerated() where scale > 0.02 {
                        let (column, row) = index.quotientAndRemainder(dividingBy: rows), width = Self.size * scale
                        let x = start + CGFloat(column) * Self.step, y = size.height - Self.size / 2 - CGFloat(row) * Self.step
                        let dot = CGRect(x: x - width / 2, y: y - width / 2, width: width, height: width)
                        if column < Self.sides.left || column >= columns - Self.sides.right || row < Self.below {
                            beside.append((Path(ellipseIn: dot), 0.8 * Self.leftPart(column) * Self.part(columns - 1 - column, of: Self.sides.right)
                                * Self.part(row, of: Self.below) * Self.part(rows - 1 - row, of: Self.fade)))
                        } else if y > line { dimmed.addEllipse(in: dot) } else { bright.addEllipse(in: dot) }
                    }
                    func fill(_ context: GraphicsContext) {
                        // Dimmer toward the field's top, where only thrown water gets.
                        let stops = (0...Self.fade).map { Gradient.Stop(color: .white.opacity(0.8 * Self.part($0, of: Self.fade)), location: Double($0) / Double(Self.fade)) }
                        context.fill(bright, with: .linearGradient(Gradient(stops: stops), startPoint: CGPoint(x: 0, y: Self.size / 2),
                                                                   endPoint: CGPoint(x: 0, y: Self.size / 2 + CGFloat(Self.fade) * Self.step)))
                        context.fill(dimmed, with: .color(.white.opacity(0.3)))
                        for dot in beside { context.fill(dot.path, with: .color(.white.opacity(dot.opacity))) }
                    }
                    // Only right behind each of the round switches.
                    var behind = Path()
                    let left = size.width + cover.corner.width - cover.size.width, width = cover.size.height
                    for x in stride(from: left, to: left + cover.size.width - width / 2, by: width + cover.gap) where width > 0 {
                        behind.addEllipse(in: CGRect(x: x, y: cover.corner.height, width: width, height: width))
                    }
                    context.drawLayer { layer in
                        layer.clip(to: behind, options: .inverse)
                        fill(layer)
                    }
                    context.drawLayer { layer in
                        layer.clip(to: behind)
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

/// The sound as a fountain (ADR-0056). Each column shoots water straight up from the bottom, just fast enough to get as high as
/// its pitch is loud. Gravity and the air's resistance slow the water down, and then it falls back. The dots stay in their
/// places, and each is as large as the water at its place. The pointer and the noise gate's line push the water
/// while they move, and a click shoots a big drop up, which breaks into small ones.
@available(macOS 26.0, *)
@MainActor
private final class DotMotion {
    /// In dBFS, from no height to all of it. The slider goes over all of it.
    nonisolated static let scale = AudioSettings.levelRange
    /// At each end the columns get lower over this part of the width.
    private static let end = 0.2
    /// Lengths are in dots and times in seconds.
    nonisolated private static let gravity = 170.0
    nonisolated private static let tick = 1.0 / 120
    /// How often a column's water swells in a second, which makes drops of it, and the size between two of them.
    private static let swells = 11.0, thin = 0.3
    /// In seconds, in which a dot gets through 63% of the way to its size.
    private static let growth = 0.018
    /// Of the dots at the bottom, which are always there.
    private static let still = 0.4
    /// Of the disc that the pointer is for the water. It is gone this long after the pointer's last move, so that a
    /// pointer at rest hides no sound.
    nonisolated private static let pointerRadius = 2.0
    private static let pointerRest = 0.5
    /// How often the holes in the line change in a second, and how much of the water on it goes through the largest ones in a second.
    private static let changes = 6.0, trickle = 40.0
    /// The most that the pointer and the line push.
    private static let push = 70.0
    /// A clicked drop's size, the lowest that it gets, and the part of its first speed at which it breaks.
    private static let bigDrop = 2.8, lowest = 5.0, breaking = 0.4

    private struct Water {
        /// From the left and from the bottom.
        var column: Double, height = 0.0
        var aside = 0.0, speed: Double
        /// Of a dot in its middle. What is over 1 reaches the dots around it.
        var size: Double
        /// The noise gate's line has it, or threw it. Other water goes through the line at rest.
        var isCaught = false
        /// It fell past the bottom row beside the sound, and is under it.
        var isUnder = false
        /// A big drop breaks at this speed.
        var breaksAt: Double?

        /// At this speed the air's resistance is as strong as gravity. Small drops are slowed down more.
        private static func fallSpeed(_ size: Double) -> Double { 46 * max(size, 0.6).squareRoot() }

        /// With which water has to start to turn back at TOP.
        static func start(to top: Double, size: Double) -> Double {
            let fall = fallSpeed(size)
            return fall * (exp(2 * gravity * top / (fall * fall)) - 1).squareRoot()
        }

        mutating func move() {
            let old = speed, fall = Self.fallSpeed(size), resistance = gravity * hypot(aside, speed) / (fall * fall)
            speed -= (gravity + resistance * speed) * tick
            aside -= resistance * aside * tick
            height += (old + speed) / 2 * tick
            column += aside * tick
        }

        /// Off the field's sides, top, bottom and round corners, softly. The heights are of the lowest and the highest row, and SOUND
        /// is where the bottom row of the sound stops the water.
        mutating func bounce(columns: Double, heights: ClosedRange<Double>, sound: ClosedRange<Double>) {
            let isBeside = !(sound ~= column)
            if isBeside, height < 0 { isUnder = true }
            if isUnder, !isBeside, height > -0.8, height < 0.5 { (height, speed) = (-0.8, min(speed, 0)) }
            let radius = 3.0, middle = min(max(column, radius), columns - radius)
            let level = min(max(height, heights.lowerBound + radius), heights.upperBound - radius), away = hypot(column - middle, height - level)
            if isUnder || isBeside || height > level, away > radius {
                let out = ((column - middle) / away, (height - level) / away), hit = aside * out.0 + speed * out.1
                (column, height) = (middle + out.0 * radius, level + out.1 * radius)
                if hit > 0 { (aside, speed) = (aside - 1.3 * hit * out.0, speed - 1.3 * hit * out.1) }
            }
            // On the bottom it runs along under the sound, and drains.
            if isUnder, height < heights.lowerBound + 0.3 {
                if abs(aside) < 2 { aside = (column < columns / 2 ? 1 : -1) * .random(in: 4...16) }
                size *= 1 - 3.5 * tick
            }
        }

        /// Bounces off a disc that moves.
        mutating func meet(_ disc: Disc) {
            var away = (column - disc.column, height - disc.height)
            var distance = hypot(away.0, away.1)
            guard distance < DotMotion.pointerRadius else { return }
            if distance < 0.01 { (away, distance) = ((.random(in: -1...1), 1), 1) }
            // A little to the side, so that water that hits the middle parts.
            let angle = atan2(away.1, away.0) + .random(in: -0.35...0.35), out = (cos(angle), sin(angle))
            (column, height) = (disc.column + out.0 * DotMotion.pointerRadius, disc.height + out.1 * DotMotion.pointerRadius)
            let hit = (aside - disc.aside) * out.0 + (speed - disc.speed) * out.1
            if hit < 0 { (aside, speed) = (aside - 1.3 * hit * out.0, speed - 1.3 * hit * out.1) }
        }
    }

    /// The pointer.
    private struct Disc {
        var column: Double, height: Double
        var aside = 0.0, speed = 0.0
    }

    private var water: [Water] = []
    /// Where each column is between two swells, from 0 to 1.
    private var swell: [Double] = []
    /// Of each dot, from 0 to 1: column by column from the left, and each from the bottom.
    private(set) var scales: [Double] = []
    private var rows = 0
    private var time: TimeInterval?
    /// Time that has passed but was too short for a tick.
    private var rest = 0.0
    /// Where the pointer is now, in points from the top left, and the time since it last moved.
    private var pointer: CGPoint?, pointerAge = 0.0
    private var clicks: [CGPoint] = []
    private var disc: Disc?
    /// The noise gate's line, from the bottom, and how much goes through it at each column, from 0 to 1.
    private var line: Double?
    private var holes: [Double] = []

    func point(at place: CGPoint?) {
        if place != pointer { pointerAge = 0 }
        pointer = place
    }

    func click(at place: CGPoint) { clicks.append(place) }

    /// LINE is in dots over the one at the bottom.
    func advance(to now: TimeInterval, levels: AudioLevels?, columns: Int, rows: Int, space: CGSize, line: Double) {
        // After a pause it goes on from where it was.
        let step = min(max(now - (time ?? now), 0), 0.1)
        time = now
        if rows != self.rows || scales.count != columns * rows {
            (scales, self.rows, water) = ([Double](repeating: 0, count: columns * rows), rows, [])
            swell = (0..<columns).map { _ in .random(in: 0..<1) }
            holes = (0..<columns).map { _ in Self.hole() }
            for column in Self.sound(columns) { scales[column * rows + MicrophoneDots.below] = Self.still }
        }
        let reach = levels?.spectrum.map { $0.map(Self.reach) }
        /// In dots, from the one at the bottom left.
        func dots(_ place: CGPoint) -> Disc {
            let start = (space.width - CGFloat(columns - 1) * MicrophoneDots.step) / 2
            return Disc(column: (place.x - start) / MicrophoneDots.step, height: (space.height - MicrophoneDots.size / 2 - place.y) / MicrophoneDots.step - Double(MicrophoneDots.below))
        }
        for click in clicks {
            let place = dots(click), part = Self.place(place.column, columns)
            // Always over the water around it, where it can be seen.
            let around = (reach.map { Self.height(at: min(max(part, 0), 1), of: $0) } ?? 0) * Double(MicrophoneDots.ceiling) + 3
            // Beside the sound it comes from the field's bottom.
            let bottom = 0...1 ~= part ? 0 : Double(MicrophoneDots.below)
            let speed = Water.start(to: min(max(place.height, around, Self.lowest), Double(rows - 1 - MicrophoneDots.below)) + bottom, size: Self.bigDrop)
            water.append(Water(column: place.column, height: -bottom - Self.bigDrop / 2, speed: speed, size: Self.bigDrop, breaksAt: speed * Self.breaking))
        }
        clicks = []
        pointerAge += step
        let goal = pointerAge < Self.pointerRest ? pointer.map(dots) : nil
        if goal == nil { disc = nil }
        rest += step
        let ticks = Int(rest / Self.tick)
        rest -= Double(ticks) * Self.tick
        let lineStep = ticks > 0 ? (line - (self.line ?? line)) / Double(ticks) : 0
        let heights = Double(-MicrophoneDots.below)...Double(rows - 1 - MicrophoneDots.below)
        let sound = Double(Self.sound(columns).lowerBound) - 0.5...Double(Self.sound(columns).upperBound) - 0.5
        for left in stride(from: ticks, to: 0, by: -1) {
            for index in water.indices {
                water[index].move()
                water[index].bounce(columns: Double(columns - 1), heights: heights, sound: sound)
            }
            breakDrops()
            if let reach { shoot(reach, columns) }
            if let goal { move(to: goal, in: Double(left), columns) }
            moveLine(by: lineStep, columns)
            water.removeAll { $0.isUnder ? $0.size < 0.15 : $0.height < -$0.size && $0.speed < 0 && sound ~= $0.column }
        }
        if ticks > 0 || self.line == nil { self.line = line }
        let sizes = sizes(columns), part = 1 - exp(-step / Self.growth)
        for index in scales.indices { scales[index] += (sizes[index] - scales[index]) * part }
    }

    /// The columns that show the sound.
    private static func sound(_ columns: Int) -> Range<Int> { MicrophoneDots.sides.left..<columns - MicrophoneDots.sides.right }

    /// Of a column, from 0 to 1 over the sound.
    private static func place(_ column: Double, _ columns: Int) -> Double {
        (column - Double(sound(columns).lowerBound)) / Double(sound(columns).count - 1)
    }

    private func shoot(_ reach: [Double], _ columns: Int) {
        for column in Self.sound(columns) {
            swell[column] = (swell[column] + Self.swells * Self.tick * .random(in: 0.6...1.4)).truncatingRemainder(dividingBy: 1)
            let top = Self.height(at: Self.place(Double(column), columns), of: reach) * Double(MicrophoneDots.ceiling)
            guard top > 0.5 else { continue }
            let size = Self.thin + (1 - Self.thin) * (0.5 - 0.5 * cos(2 * .pi * swell[column]))
            water.append(Water(column: Double(column), speed: Water.start(to: top, size: size), size: size))
        }
    }

    /// Big drops into small ones all around their middle, which fly apart.
    private func breakDrops() {
        for index in water.indices.reversed() {
            let drop = water[index]
            guard let speed = drop.breaksAt, drop.speed < speed else { continue }
            water.remove(at: index)
            let count = Int((drop.size * 4).rounded())
            for piece in 0..<count {
                let angle = 2 * .pi * (Double(piece) + .random(in: -0.3...0.3)) / Double(count), away = Double.random(in: 0.3...1)
                water.append(Water(column: drop.column + cos(angle) * away * drop.size * 0.6, height: drop.height + sin(angle) * away * drop.size * 0.6,
                                   aside: drop.aside + cos(angle) * away * 26, speed: drop.speed * 0.8 + sin(angle) * away * 13,
                                   size: .random(in: 0.7...1.3)))
            }
        }
    }

    /// The pointer goes to its new place in that many ticks, and pushes the water on its way.
    private func move(to goal: Disc, in ticks: Double, _ columns: Int) {
        guard var disc else { return self.disc = goal }
        let way = (goal.column - disc.column, goal.height - disc.height)
        disc.column += way.0 / ticks
        disc.height += way.1 / ticks
        // Smooth, because the pointer moves only in some frames.
        disc.aside += (min(max(way.0 / ticks / Self.tick, -Self.push), Self.push) - disc.aside) * 0.3
        disc.speed += (min(max(way.1 / ticks / Self.tick, -Self.push), Self.push) - disc.speed) * 0.3
        self.disc = disc
        for index in water.indices where water[index].breaksAt == nil { water[index].meet(disc) }
        // At the bottom it splashes, also in silence.
        let speed = hypot(disc.aside, disc.speed)
        if Self.sound(columns) ~= Int(disc.column.rounded()), disc.height < Self.pointerRadius, speed > 12, Double.random(in: 0..<1) < speed / 60 {
            water.append(Water(column: disc.column + .random(in: -1...1), aside: disc.aside * 0.4 + .random(in: -6...6),
                               speed: 14 + min(speed, 60) * .random(in: 0.2...0.6), size: .random(in: 0.6...1.1)))
        }
    }

    /// Most are small, and a few are large.
    private static func hole() -> Double { pow(.random(in: 0...1), 4) }

    /// The noise gate's line is like a sieve. It takes the water along that it meets while it moves. The water on it trickles
    /// through holes that change all the time, also once the line rests.
    private func moveLine(by step: Double, _ columns: Int) {
        guard let old = line else { return }
        let new = old + step, speed = min(max(step / Self.tick, -Self.push), Self.push), moves = abs(speed) > 2
        line = new
        for column in holes.indices where Double.random(in: 0..<1) < Self.changes * Self.tick { holes[column] = Self.hole() }
        for index in water.indices where water[index].breaksAt == nil {
            var drop = water[index]
            let meets = moves && min(old, new) - 0.5...max(old, new) + 0.5 ~= drop.height
            // What it threw up falls back on it.
            let lands = drop.isCaught && drop.speed <= max(speed, 0) && new - 1...new + 0.2 ~= drop.height
            // The line is only as wide as the sound.
            let column = Int(drop.column.rounded())
            guard meets || lands, Self.sound(columns) ~= column else { continue }
            if Double.random(in: 0..<1) < holes[column] * Self.trickle * Self.tick {
                // Out on the other side, as a small drop that falls by itself.
                (drop.isCaught, drop.size) = (false, min(drop.size, .random(in: 0.35...1)))
                (drop.height, drop.speed, drop.aside) = (speed < 0 ? new + 0.8 : min(old, new) - 0.8, .random(in: -16...3), 0)
            } else {
                (drop.isCaught, drop.height, drop.aside) = (true, new, 0)
                drop.speed = moves ? speed * .random(in: 0.9...1.4) : 0
            }
            water[index] = drop
        }
    }

    /// Of all dots, from the most water at each.
    private func sizes(_ columns: Int) -> [Double] {
        var sizes = [Double](repeating: 0, count: scales.count)
        let sound = Self.sound(columns), below = MicrophoneDots.below
        for column in Self.sound(columns) { sizes[column * rows + MicrophoneDots.below] = Self.still }
        for drop in water {
            let around = max(drop.size, 1)
            let across = Int((drop.column - around).rounded(.up))...Int((drop.column + around).rounded(.down))
            let high = Int((drop.height - around).rounded(.up))...Int((drop.height + around).rounded(.down))
            for column in across where 0..<columns ~= column {
                // What lands on the sound's bottom row does not show under it.
                let lowest = drop.isUnder || !(sound ~= column) ? -below : 0
                for height in high where lowest..<rows - below ~= height {
                    // Between two dots, a small drop is a little of both.
                    let distance = hypot(drop.column - Double(column), drop.height - Double(height)), dot = column * rows + height + below
                    let size = drop.size > 1 ? drop.size - distance : drop.size * (1 - distance * distance)
                    sizes[dot] = max(sizes[dot], min(size, 1))
                }
            }
        }
        return sizes
    }

    /// Of the column at PLACE, from 0 at the left to 1 at the right. The height is from 0 to 1.
    private static func height(at place: Double, of reach: [Double]) -> Double {
        let band = place * Double(reach.count - 1), low = Int(band)
        let level = reach[low] + (band - Double(low)) * (reach[min(low + 1, reach.count - 1)] - reach[low])
        let inside = min(min(place, 1 - place) / end, 1)
        return level * inside * inside * (3 - 2 * inside)
    }

    nonisolated static func reach(_ level: Double) -> Double {
        min(max((level - scale.lowerBound) / (scale.upperBound - scale.lowerBound), 0), 1)
    }
}
#endif
