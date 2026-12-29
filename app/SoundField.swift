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
/// down from the middle. There are two lengths of time for each pitch: the louder one is a green bar, and the
/// other a thin white one inside it. Silence is a row of gray dots.
@available(macOS 26.0, *)
private struct SoundBars: View {
    /// Of the bars, of those inside them, and of the dots of silence.
    nonisolated private static let width: CGFloat = 6, innerWidth: CGFloat = 2, dot: CGFloat = 3
    /// How many bars at each side count as around one.
    nonisolated private static let near = 2
    /// The bars, those inside them, and the dots of silence.
    nonisolated private static let outer = Color.green, inner = Color.white, silent = Color.white.opacity(0.45)
    /// From where a pitch sounds, in dBFS. Its bar is then just longer than a dot.
    nonisolated private static let audible = -70.0
    /// In dBFS, from a dot to a bar of the full height. Single pitches are quieter than the whole sound.
    nonisolated private static let scale = -80.0...(-15.0)
    /// More than 1 makes loud pitches stand out from the others.
    nonisolated private static let contrast = 1.8
    /// How much more a pitch differs from those around it than it really does, so that the bars are not one smooth hill.
    nonisolated private static let detail = 0.8

    let levels: AudioLevels?
    let isRunning: Bool
    @Environment(\.displayScale) private var displayScale
    @State private var short = BarMotion()
    @State private var long = BarMotion()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isRunning)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate, spectra = levels?.spectra
            let _ = short.advance(to: time, spectrum: spectra?.short)
            let _ = long.advance(to: time, spectrum: spectra?.long)
            // New values for each frame: SwiftUI does not see that the motion has changed.
            let short = short.bars, long = long.bars
            Canvas { [displayScale] context, size in
                // SwiftUI keeps only the part that is drawn on. When its size changed, it showed one frame in about 100 at a wrong
                // height, so all of it always has something.
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.002)))
                let step = (size.width - Self.width) / CGFloat(short.count - 1)
                func fill(_ index: Int, _ width: CGFloat, _ height: CGFloat, _ color: Color) {
                    // Between two pixels, a thin bar would be blurred.
                    let left = (CGFloat(index) * step * displayScale).rounded() / displayScale
                    let bar = CGRect(x: left + (Self.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: width / 2), with: .color(color))
                }
                for index in short.indices {
                    guard max(short[index], long[index]) > Self.audible else {
                        fill(index, Self.dot, Self.dot, Self.silent)
                        continue
                    }
                    let heights = [short, long].map { Self.width + (size.height - Self.width) * Self.height(of: index, in: $0) }
                    fill(index, Self.width, heights.max()!, Self.outer)
                    // The green goes all around it.
                    fill(index, Self.innerWidth, heights.min()! - (Self.width - Self.innerWidth), Self.inner)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// From 0 to 1.
    nonisolated private static func height(of index: Int, in bars: [Double]) -> Double {
        let around = bars[max(index - near, 0)...min(index + near, bars.count - 1)], mean = around.reduce(0, +) / Double(around.count)
        return pow(Flow.part(bars[index] + (bars[index] - mean) * detail, scale.lowerBound, scale.upperBound), contrast)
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
