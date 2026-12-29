// SPDX-License-Identifier: MIT
//
// What is in the game window's sound field (ADR-0054): the microphone's sound now, before the noise gate (ADR-0056), under a
// row of controls. Two fingers that swipe up or down move the noise gate's level.
#if compiler(>=6.2)
import SwiftUI

/// Where the noise gate's level is while it moves, and what two fingers and a press on its button do to it.
@available(macOS 26.0, *)
@MainActor
final class GateSlider: ObservableObject {
    /// How far two fingers go for 1 dB.
    private static let speed: CGFloat = 20
    /// How far the slider's thumb goes for 1 dB.
    static let step: CGFloat = 2.2

    /// A press on the button, which shows the slider.
    struct Hold {
        /// Where it is, from the left of the game. The thumb comes there.
        let start: CGFloat
        let move: SliderMove
    }

    /// Also while the slider goes back into the button.
    @Published private(set) var hold: Hold?
    @Published private(set) var isHeld = false
    /// In dBFS, between two marks, down to where it is off. While it rests it is where its setting is.
    @Published fileprivate(set) var moving: Double?
    private var move: SliderMove?
    private var time: TimeInterval = 0
    private var rest: Task<Void, Never>?

    /// In dBFS, down to where it is off.
    func place(in audio: AudioSettings) -> Double { moving ?? audio.gatePlace }

    /// The level that sound has to reach, in dBFS. All of it does while the gate is off.
    func level(in audio: AudioSettings) -> Double {
        audio.gate ? max(place(in: audio), AudioSettings.levelRange.lowerBound) : -.infinity
    }

    func press(at start: CGFloat, _ audio: AudioSettings) {
        // It goes fast, so a tick of the trackpad at each mark would be too much.
        hold = Hold(start: start, move: SliderMove(self, audio, feel: 5))
        withAnimation(Self.animation(.spring(duration: 0.34, bounce: 0.18))) { isHeld = true }
    }

    /// DISTANCE is from where the press began. Back from beyond an end, the thumb is under the pointer again.
    func drag(by distance: CGFloat, in audio: inout AudioSettings) {
        guard isHeld, let move = hold?.move else { return }
        move.move(by: move.start + distance / Self.step - move.place, in: &audio)
    }

    func release() {
        guard isHeld, let move = hold?.move else { return }
        move.rest()
        withAnimation(Self.animation(.spring(duration: 0.36, bounce: 0.1))) { isHeld = false } completion: { [self] in
            // Not that of a new press.
            if !isHeld, hold?.move === move { hold = nil }
        }
    }

    private static func animation(_ animation: Animation) -> Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .linear(duration: 0) : animation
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
            current.move(by: change / Self.speed, in: &audio)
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

/// The noise gate's level on its way. Its setting is always at the closest mark.
@available(macOS 26.0, *)
@MainActor
final class SliderMove {
    private let slider: GateSlider
    /// Where it began, and where it is: in dBFS, down to where it is off.
    let start: Double
    private(set) var place: Double
    /// The level for when it is off.
    private let kept: Double
    /// From one tick of the trackpad to the next, in dB.
    private let feel: Double

    init(_ slider: GateSlider, _ audio: AudioSettings, feel: Double = AudioSettings.mark) {
        (self.slider, self.feel) = (slider, feel)
        (start, place, kept) = (audio.gatePlace, audio.gatePlace, audio.gateLevel)
    }

    func move(by change: Double, in audio: inout AudioSettings) {
        let wasOn = audio.gate, old = tick
        place = min(max(place + change, AudioSettings.off), AudioSettings.levelRange.upperBound)
        audio.moveGate(to: AudioSettings.atMark(place), keeping: kept)
        slider.moving = place
        // Also where the gate turns on or off.
        if wasOn != audio.gate || tick != old {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private var tick: Double { (max(place, AudioSettings.levelRange.lowerBound) / feel).rounded() }

    /// Goes to the closest mark.
    func rest() { slider.moving = nil }

    /// By one mark, or from the lowest level to off and back.
    func step(up: Bool, in audio: inout AudioSettings) {
        let lowest = AudioSettings.levelRange.lowerBound
        move(by: (up ? max(place + AudioSettings.mark, lowest) : place > lowest ? place - AudioSettings.mark : AudioSettings.off) - place, in: &audio)
        rest()
    }
}

/// The microphone's sound under a row of CONTROLS.
@available(macOS 26.0, *)
struct SoundField<Controls: View>: View {
    /// Its size, with the height of the bar beside it. With that bar and the gap between them it is as wide as the settings' field,
    /// which goes under the bar (SidebarLayout.settingsWidth).
    static var size: CGSize { CGSize(width: 350, height: 124) }
    /// From the controls to the field's edges and between them, as in the bar (SidebarLayout.buttonMargin).
    private static var inset: CGFloat { 7 }

    let audio: AudioSettings
    /// Of the running virtual machine.
    let levels: AudioLevels?
    let isOpen: Bool
    @ObservedObject var slider: GateSlider
    @ViewBuilder let controls: Controls

    var body: some View {
        VStack(spacing: Self.inset) {
            HStack(spacing: Self.inset) { controls }
            SoundBars(levels: levels, threshold: slider.level(in: audio), isRunning: isOpen)
                .padding(.horizontal, 16)
                .padding(.top, 1)
                .padding(.bottom, 10)
        }
        .padding(Self.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Microphone")
    }
}

/// The microphone's sound as the noise gate gets it, after all else that changes it. Each bar is a pitch, from low at the left to
/// high at the right, and grows up and down from the middle. Silence is a row of dots. Pitches over the noise gate's level
/// are white and those under it gray. Those close to it are split: white in the middle and gray at both ends.
@available(macOS 26.0, *)
private struct SoundBars: View {
    nonisolated private static let width: CGFloat = 2
    /// How bright a bar is under the noise gate's level and over it.
    nonisolated private static let dimmed = 0.45, bright = 0.95
    /// How far from the noise gate's level a bar is still split, in dB.
    nonisolated private static let split = 7.0
    /// In dBFS, from a dot to a bar of the full height. Single pitches are quieter than the whole sound.
    nonisolated private static let scale = -80.0...(-15.0)
    /// More than 1 makes loud pitches stand out from the others.
    nonisolated private static let contrast = 1.8
    /// How much more a pitch differs from those around it than it really does, so that the bars are not one smooth hill.
    nonisolated private static let detail = 0.8

    let levels: AudioLevels?
    /// The noise gate's level, in dBFS.
    let threshold: Double
    let isRunning: Bool
    @State private var motion = BarMotion()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isRunning)) { timeline in
            let _ = motion.advance(to: timeline.date.timeIntervalSinceReferenceDate, spectrum: levels?.spectrum)
            // A new value for each frame: SwiftUI does not see that the motion has changed.
            let bars = motion.bars
            Canvas { context, size in
                // SwiftUI keeps only the part that is drawn on. When its size changed, it showed one frame in about 100 at a wrong
                // height, so all of it always has something.
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.002)))
                let step = (size.width - Self.width) / CGFloat(bars.count - 1)
                for (index, level) in bars.enumerated() {
                    let around = bars[max(index - 3, 0)...min(index + 3, bars.count - 1)], mean = around.reduce(0, +) / Double(around.count)
                    let height = Self.width + (size.height - Self.width) * Self.height(of: level + (level - mean) * Self.detail)
                    let bar = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2, width: Self.width, height: height)
                    let shape = Path(roundedRect: bar, cornerRadius: Self.width / 2), part = passed(level)
                    if part < 1 { context.fill(shape, with: .color(.white.opacity(Self.dimmed))) }
                    guard part > 0 else { continue }
                    var middle = context
                    middle.clip(to: Path(bar.insetBy(dx: 0, dy: (1 - part) * height / 2)))
                    middle.fill(shape, with: .color(.white.opacity(Self.bright)))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// From 0 to 1.
    nonisolated private static func height(of level: Double) -> Double {
        pow(Flow.part(level, scale.lowerBound, scale.upperBound), contrast)
    }

    /// How much of a bar is white, from 0 to 1. The dots of silence are gray also while the gate is off.
    nonisolated private func passed(_ level: Double) -> Double {
        Flow.part(level - max(threshold, Self.scale.lowerBound + Self.split), -Self.split, Self.split)
    }
}

/// How loud each bar is now, in dBFS. Bars rise quickly with the sound and sink back slowly.
@available(macOS 26.0, *)
@MainActor
private final class BarMotion {
    /// In seconds, in which a bar gets through 63% of the way.
    private static let rise = 0.03, fall = 0.13

    private(set) var bars = [Double](repeating: AudioSettings.levelRange.lowerBound, count: AudioLevels.bandCount)
    private var time: TimeInterval?

    func advance(to now: TimeInterval, spectrum: [Double]?) {
        // After a pause it goes on from where it was.
        let step = min(max(now - (time ?? now), 0), 0.1), range = AudioSettings.levelRange
        time = now
        for index in bars.indices {
            let goal = min(max(spectrum?[index] ?? range.lowerBound, range.lowerBound), range.upperBound)
            bars[index] += (goal - bars[index]) * (1 - exp(-step / (goal > bars[index] ? Self.rise : Self.fall)))
        }
    }
}
#endif
