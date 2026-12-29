// SPDX-License-Identifier: MIT
//
// What is in the game window's sound field (ADR-0054): the microphone's sound now (ADR-0056), under a row of
// controls.
#if compiler(>=6.2)
import SwiftUI

/// The microphone's sound under a row of CONTROLS.
@available(macOS 26.0, *)
struct SoundField<Controls: View>: View {
    /// Its size, with the height of the bar beside it.
    static var size: CGSize { CGSize(width: 326, height: 124) }
    /// From the controls to the field's edges and between them, as in the bar (SidebarLayout.buttonMargin).
    private static var inset: CGFloat { 7 }

    /// Of the running virtual machine.
    let levels: AudioLevels?
    let isOpen: Bool
    @ViewBuilder let controls: Controls

    var body: some View {
        VStack(spacing: Self.inset) {
            HStack(spacing: Self.inset) { controls }
            SoundBars(levels: levels, isRunning: isOpen)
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

/// The microphone's sound as the game gets it. Each bar is a pitch, from low at the left to high at the right, and grows up and
/// down from the middle. Silence is a row of gray dots.
@available(macOS 26.0, *)
private struct SoundBars: View {
    nonisolated private static let width: CGFloat = 2
    /// How bright the dots of silence are, and the bars.
    nonisolated private static let dimmed = 0.45, bright = 0.95
    /// How far over silence a bar has its full brightness, in dB.
    nonisolated private static let dawn = 14.0
    /// In dBFS, from a dot to a bar of the full height. Single pitches are quieter than the whole sound.
    nonisolated private static let scale = -80.0...(-15.0)
    /// More than 1 makes loud pitches stand out from the others.
    nonisolated private static let contrast = 1.8
    /// How much more a pitch differs from those around it than it really does, so that the bars are not one smooth hill.
    nonisolated private static let detail = 0.8

    let levels: AudioLevels?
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
                    context.fill(Path(roundedRect: bar, cornerRadius: Self.width / 2), with: .color(.white.opacity(Self.brightness(of: level))))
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

    nonisolated private static func brightness(of level: Double) -> Double {
        dimmed + (bright - dimmed) * Flow.part(level, scale.lowerBound, scale.lowerBound + dawn)
    }
}

/// How loud each bar is now, in dBFS. Bars rise quickly with the sound and sink back slowly.
@available(macOS 26.0, *)
@MainActor
private final class BarMotion {
    /// In seconds, in which a bar gets through 63% of the way.
    private static let rise = 0.03, fall = 0.13
    /// In dBFS, from silence.
    private static let range = -88.0...0

    private(set) var bars = [Double](repeating: range.lowerBound, count: AudioLevels.bandCount)
    private var time: TimeInterval?

    func advance(to now: TimeInterval, spectrum: [Double]?) {
        // After a pause it goes on from where it was.
        let step = min(max(now - (time ?? now), 0), 0.1), range = Self.range
        time = now
        for index in bars.indices {
            let goal = min(max(spectrum?[index] ?? range.lowerBound, range.lowerBound), range.upperBound)
            bars[index] += (goal - bars[index]) * (1 - exp(-step / (goal > bars[index] ? Self.rise : Self.fall)))
        }
    }
}
#endif
