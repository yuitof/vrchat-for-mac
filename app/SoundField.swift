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
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: 14) {
            LevelSlider(audio: $audio, slider: slider)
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
        // From the sound's top right corner to that of the switches.
        let corner = CGSize(width: Self.margins.width - Self.inset, height: Self.inset + Self.margins.height + MicrophoneDots.height - Self.size.height)
        return MicrophoneDots(levels: levels, threshold: DotMotion.reach(slider.level(in: audio)), cover: (switchesSize, corner),
                              isRunning: isOpen && levels != nil, motion: motion)
            .overlay { LevelLine(audio: $audio, slider: slider) }
            .frame(height: MicrophoneDots.height)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .overlay(alignment: .topTrailing) {
                HStack(spacing: Self.inset) { switches }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { switchesSize = $0 }
                    .offset(x: corner.width, y: Self.inset - Self.margins.height)
            }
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
/// the left to high at the right, and the sound moves through them as water (DotMotion). Silence is a row of small dots. Dots under the noise gate's line are dimmed, and those around the switches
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
    /// The switches' size, and how far their top right corner is right of and under that of the sound.
    let cover: (size: CGSize, corner: CGSize)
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
                    let covered = CGRect(origin: CGPoint(x: size.width + cover.corner.width - cover.size.width, y: cover.corner.height), size: cover.size)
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

/// The sound as a fountain (ADR-0056). When it gets louder, one big drop shoots up from the bottom at the loudest pitch, and
/// breaks into small ones that spread and fall. While a sound lasts, each column is a jet that gets as high as its pitch is
/// loud. Gravity and the air's resistance slow all water down. The dots stay in their places, and each is as large as the
/// water at its place.
@available(macOS 26.0, *)
@MainActor
private final class DotMotion {
    /// In dBFS, from no height to all of it. The slider goes over all of it.
    nonisolated static let scale = AudioSettings.levelRange
    /// At each end the columns get lower over this part of the width.
    private static let end = 0.2
    /// Lengths are in dots and times in seconds.
    private static let gravity = 170.0
    private static let tick = 1.0 / 120
    /// The jets follow the sound this slowly, so that a short one is mostly a drop.
    private static let jetRise = 0.15, jetFall = 0.03
    /// How often a jet swells in a second, and its size between two swells.
    private static let swells = 11.0, thin = 0.3
    /// How much louder the sound has to get for a big drop, in dots.
    private static let burst = 2.5
    /// The drop leaves when the sound has not got louder for this long.
    private static let wait = 0.02
    /// A big drop breaks when it is this much slower than at its start.
    private static let breaking = 0.4
    /// In seconds, in which a dot gets through 63% of the way to its size.
    private static let growth = 0.018
    /// Of the dots at the bottom, which are always there.
    private static let still = 0.4

    private struct Water {
        /// From the left and from the bottom.
        var column: Double, row: Double
        var aside: Double, up: Double
        /// Of a dot in its middle. What is over 1 reaches the dots around it.
        let size: Double
        /// A big drop breaks at this speed.
        var breaksAt: Double?

        /// At this speed the air's resistance is as strong as gravity. Small drops are slowed down more.
        var fallSpeed: Double { Self.fallSpeed(size) }
        static func fallSpeed(_ size: Double) -> Double { 46 * max(size, 0.6).squareRoot() }

        /// With which water of SIZE has to start to turn back at HEIGHT.
        static func start(to height: Double, size: Double) -> Double {
            let fall = fallSpeed(size)
            return fall * (exp(2 * gravity * height / (fall * fall)) - 1).squareRoot()
        }
    }

    private var water: [Water] = []
    /// Of each column: how high its jet gets, and where it is between two swells, from 0 to 1.
    private var jets: [Double] = [], swell: [Double] = []
    /// The loudest column while the sound gets louder, and the time since it last did.
    private var rising: (column: Int, height: Double, time: Double)?
    /// The height that a sound has to be over for a new drop.
    private var known = 0.0
    /// Of each dot, from 0 to 1: column by column from the left, and each from the bottom.
    private(set) var scales: [Double] = []
    private var rows = 0
    private var time: TimeInterval?
    /// Time that has passed but was too short for a tick.
    private var rest = 0.0

    func advance(to now: TimeInterval, levels: AudioLevels?, columns: Int, rows: Int) {
        // After a pause it goes on from where it was.
        let step = min(max(now - (time ?? now), 0), 0.1)
        time = now
        if rows != self.rows || scales.count != columns * rows {
            (scales, self.rows, water) = ([Double](repeating: 0, count: columns * rows), rows, [])
            (jets, swell) = ([Double](repeating: 0, count: columns), (0..<columns).map { _ in .random(in: 0..<1) })
            for column in 0..<columns { scales[column * rows] = Self.still }
        }
        let reach = levels?.spectrum.map { $0.map(Self.reach) }
        let heights = (0..<columns).map { column in
            reach.map { Self.height(at: Double(column) / Double(columns - 1), of: $0) * Double(rows - 1) } ?? 0
        }
        rest += step
        while rest >= Self.tick {
            rest -= Self.tick
            move()
            shootDrop(heights)
            shootJets(heights)
        }
        let sizes = sizes(columns), part = 1 - exp(-step / Self.growth)
        for index in scales.indices { scales[index] += (sizes[index] - scales[index]) * part }
    }

    private func move() {
        var pieces: [Water] = []
        for index in water.indices {
            var drop = water[index]
            let resistance = Self.gravity * hypot(drop.aside, drop.up) / (drop.fallSpeed * drop.fallSpeed)
            let up = drop.up
            drop.up -= (Self.gravity + resistance * up) * Self.tick
            drop.aside -= resistance * drop.aside * Self.tick
            drop.row += (up + drop.up) / 2 * Self.tick
            drop.column += drop.aside * Self.tick
            water[index] = drop
            if let speed = drop.breaksAt, drop.up < speed { pieces += Self.pieces(of: drop) }
        }
        water.removeAll { $0.breaksAt.map { [up = $0.up] in up < $0 } ?? false || $0.row < -$0.size && $0.up < 0 }
        water += pieces
    }

    /// Small drops all around the middle of a big one, which fly apart.
    private static func pieces(of drop: Water) -> [Water] {
        let count = Int((drop.size * 4).rounded())
        return (0..<count).map { piece in
            let angle = 2 * .pi * (Double(piece) + .random(in: -0.3...0.3)) / Double(count), away = Double.random(in: 0.3...1)
            return Water(column: drop.column + cos(angle) * away * drop.size * 0.6, row: drop.row + sin(angle) * away * drop.size * 0.6,
                         aside: drop.aside + cos(angle) * away * 26, up: drop.up * 0.8 + sin(angle) * away * 13, size: .random(in: 0.7...1.3))
        }
    }

    private func shootDrop(_ heights: [Double]) {
        guard let column = heights.indices.max(by: { heights[$0] < heights[$1] }) else { return }
        let height = heights[column]
        known += (min(height, known) - known) * (1 - exp(-Self.tick / 0.06))
        if height > max(rising?.height ?? 0, known + Self.burst) {
            rising = (column, height, 0)
        } else if let now = rising {
            rising?.time += Self.tick
            guard now.time >= Self.wait else { return }
            let size = 1.4 + 1.8 * min((now.height - known) / Double(rows - 1), 1)
            let up = Water.start(to: now.height, size: size)
            water.append(Water(column: Double(now.column), row: -size / 2, aside: .random(in: -3...3), up: up, size: size, breaksAt: up * Self.breaking))
            (rising, known) = (nil, now.height)
        }
    }

    private func shootJets(_ heights: [Double]) {
        for column in jets.indices {
            jets[column] += (heights[column] - jets[column]) * (1 - exp(-Self.tick / (heights[column] > jets[column] ? Self.jetRise : Self.jetFall)))
            swell[column] = (swell[column] + Self.swells * Self.tick * .random(in: 0.6...1.4)).truncatingRemainder(dividingBy: 1)
            guard jets[column] > 0.5 else { continue }
            let size = Self.thin + (1 - Self.thin) * (0.5 - 0.5 * cos(2 * .pi * swell[column]))
            water.append(Water(column: Double(column), row: 0, aside: .random(in: -2.5...2.5), up: Water.start(to: jets[column], size: size), size: size))
        }
    }

    /// Of all dots, from the most water at each.
    private func sizes(_ columns: Int) -> [Double] {
        var sizes = [Double](repeating: 0, count: scales.count)
        for column in 0..<columns { sizes[column * rows] = Self.still }
        for drop in water {
            // Between two dots, a small drop is a little of both.
            let around = max(drop.size, 1)
            let across = max(Int((drop.column - around).rounded(.up)), 0)...max(Int(drop.column + around), 0)
            let high = max(Int((drop.row - around).rounded(.up)), 0)...max(Int(drop.row + around), 0)
            for column in across where column < columns {
                for row in high where row < rows {
                    let distance = hypot(drop.column - Double(column), drop.row - Double(row))
                    let size = drop.size > 1 ? drop.size - distance : drop.size * (1 - distance * distance)
                    sizes[column * rows + row] = max(sizes[column * rows + row], min(size, 1))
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
