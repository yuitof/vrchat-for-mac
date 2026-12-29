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
                // 281 points are left, for 22 bars and the spaces between them.
                .padding(.horizontal, 15.5)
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
/// down from the middle. The dark bar is for a longer time and the light one in it for a short one, so the light one leaves the
/// dark one's end when a sound gets weaker. Silence is a row of gray dots.
@available(macOS 26.0, *)
private struct SoundBars: View {
    nonisolated private static let width: CGFloat = 8, space: CGFloat = 5
    nonisolated private static let dark = 0.17
    /// The light bar's two ends.
    nonisolated private static let gray = 0.42, bright = 1.0
    /// How far the light bar's gray end goes past the middle, as a part of the way to its bright end.
    nonisolated private static let tail = 0.5
    /// How much is left of the bars nearest to the row's ends, from the outermost.
    nonisolated private static let fading = [0.35, 0.7]
    /// In dBFS, from no light bar to one that is as bright as it gets.
    nonisolated private static let brightness = -72.0...(-50.0)
    /// In dBFS, from a dot to a bar of the full height. Single pitches are quieter than the whole sound.
    nonisolated private static let scale = -80.0...(-15.0)
    /// More than 1 makes loud pitches stand out from the others.
    nonisolated private static let contrast = 1.8
    /// How much more a pitch differs from those around it than it really does, so that the bars are not one smooth hill.
    nonisolated private static let detail = 0.8

    let levels: AudioLevels?
    let isRunning: Bool
    @State private var short = BarMotion()
    @State private var long = BarMotion()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isRunning)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate, spectra = levels?.spectra
            let _ = short.advance(to: time, spectrum: spectra?.short)
            let _ = long.advance(to: time, spectrum: spectra?.long)
            // New values for each frame: SwiftUI does not see that the motion has changed.
            let light = short.bars, dark = long.bars
            Canvas { context, size in
                // SwiftUI keeps only the part that is drawn on. When its size changed, it showed one frame in about 100 at a wrong
                // height, so all of it always has something.
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.002)))
                let middle = size.height / 2
                func bar(_ index: Int, from top: CGFloat, to bottom: CGFloat) -> Path {
                    Path(roundedRect: CGRect(x: CGFloat(index) * (Self.width + Self.space), y: top, width: Self.width, height: bottom - top),
                         cornerRadius: Self.width / 2)
                }
                func draw(_ index: Int, in context: GraphicsContext) {
                    var context = context
                    let fromEnd = min(index, light.count - 1 - index)
                    context.opacity = fromEnd < Self.fading.count ? Self.fading[fromEnd] : 1
                    // From the middle to each end.
                    let half = [light, dark].map { (Self.width + (size.height - Self.width) * Self.height(of: index, in: $0)) / 2 }
                    let reach = half[0], whole = max(half[0], half[1])
                    context.fill(bar(index, from: middle - whole, to: middle + whole), with: .color(.white.opacity(Self.dark)))
                    let brightness = Flow.part(light[index], Self.brightness.lowerBound, Self.brightness.upperBound)
                    guard brightness > 0 else { return }
                    // It points down and up in turns.
                    let down: CGFloat = index.isMultiple(of: 2) ? 1 : -1
                    let end = middle + down * reach, other = middle - down * max(reach * Self.tail, Self.width / 2)
                    context.fill(bar(index, from: min(end, other), to: max(end, other)),
                                 with: .linearGradient(Gradient(colors: [.white.opacity(brightness * Self.bright), .white.opacity(brightness * Self.gray)]),
                                                       startPoint: CGPoint(x: 0, y: end), endPoint: CGPoint(x: 0, y: other)))
                }
                for index in light.indices { draw(index, in: context) }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// From 0 to 1.
    nonisolated private static func height(of index: Int, in bars: [Double]) -> Double {
        let around = bars[max(index - 2, 0)...min(index + 2, bars.count - 1)], mean = around.reduce(0, +) / Double(around.count)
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
