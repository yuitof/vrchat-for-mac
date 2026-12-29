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
/// down from the middle. It is white while its pitch sounds. Behind it is a green bar for a longer time, which comes and goes
/// later. Silence is a row of gray dots.
@available(macOS 26.0, *)
private struct SoundBars: View {
    nonisolated private static let width: CGFloat = 1
    /// The bars in front, those behind, and the dots of silence.
    nonisolated private static let front = Color.white, behind = Color.green.opacity(0.9), silent = Color.white.opacity(0.45)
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
            let front = short.bars, back = long.bars
            Canvas { [displayScale] context, size in
                // SwiftUI keeps only the part that is drawn on. When its size changed, it showed one frame in about 100 at a wrong
                // height, so all of it always has something.
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.002)))
                let step = (size.width - Self.width) / CGFloat(front.count - 1)
                func bar(_ index: Int, _ part: Double) -> Path {
                    let height = Self.width + (size.height - Self.width) * part
                    // Between two pixels, a bar this thin would be blurred.
                    let x = (CGFloat(index) * step * displayScale).rounded() / displayScale
                    return Path(roundedRect: CGRect(x: x, y: (size.height - height) / 2, width: Self.width, height: height),
                                cornerRadius: Self.width / 2)
                }
                for index in front.indices {
                    let part = Self.height(of: index, in: front)
                    let isBehind = back[index] > Self.audible
                    context.fill(bar(index, isBehind ? Self.height(of: index, in: back) : 0), with: .color(isBehind ? Self.behind : Self.silent))
                    if front[index] > Self.audible { context.fill(bar(index, part), with: .color(Self.front)) }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// From 0 to 1.
    nonisolated private static func height(of index: Int, in bars: [Double]) -> Double {
        let around = bars[max(index - 3, 0)...min(index + 3, bars.count - 1)], mean = around.reduce(0, +) / Double(around.count)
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
