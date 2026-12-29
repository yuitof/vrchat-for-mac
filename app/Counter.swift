// SPDX-License-Identifier: MIT
//
// A number that counts like a mechanical counter, in the game window's sidebar.
#if compiler(>=6.2)
import SwiftUI

/// It counts to VALUE like a mechanical counter, so all numbers in between go by.
/// They flow down while it increases and up while it decreases.
@available(macOS 26.0, *)
struct Counter: View {
    let value: Int
    var unit = ""
    var showsPlus = false
    /// How long it counts, in seconds.
    var duration = 0.4
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        CounterWheels(shown: Double(value), unit: unit, showsPlus: showsPlus)
            // Without a bounce, which would count too far and back.
            .animation(reducesMotion ? nil : .smooth(duration: duration), value: value)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(showsPlus && value > 0 ? "+" : "")\(value) \(unit)")
    }
}

@available(macOS 26.0, *)
private struct CounterWheels: View, Animatable {
    /// Between two numbers while it counts.
    var shown: Double
    let unit: String
    let showsPlus: Bool

    var animatableData: Double {
        get { shown }
        set { shown = newValue }
    }

    /// Where each wheel stands, from the ones up. A wheel turns while the one below it goes from 9 to 0.
    private var wheels: [Double] {
        let size = abs(shown)
        var wheels = [size], unit = 10.0
        while size > unit - 1 {
            wheels.append((size / unit).rounded(.down) + max(size.truncatingRemainder(dividingBy: unit) - (unit - 1), 0))
            unit *= 10
        }
        return wheels
    }

    private var sign: String {
        let number = shown.rounded()
        return number < 0 ? "−" : number > 0 && showsPlus ? "+" : ""
    }

    var body: some View {
        let wheels = wheels
        HStack(spacing: 0) {
            Text(sign)
            ForEach(wheels.indices.reversed(), id: \.self) { place in
                CounterWheel(position: wheels[place], isOnes: place == 0, isNegative: shown < 0)
            }
            if !unit.isEmpty { Text(" \(unit)") }
        }
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        // SHOWN moves these already.
        .transaction { $0.animation = nil }
    }
}

@available(macOS 26.0, *)
private struct CounterWheel: View {
    private static let digitDistance: CGFloat = 15

    let position: Double
    let isOnes: Bool
    /// The digits of a negative number get smaller while it increases.
    let isNegative: Bool

    /// There are no zeros in front of a number.
    private func digit(_ number: Double) -> some View {
        Text(number < 1 && !isOnes ? "" : "\(Int(number.truncatingRemainder(dividingBy: 10)))")
    }

    var body: some View {
        let number = position.rounded(.down), turned = position - number
        let distance = isNegative ? -Self.digitDistance : Self.digitDistance
        // The place of a new first digit opens while that digit comes.
        PartOfWidth(part: isOnes ? 1 : min(position, 1)) {
            Text("0").hidden().overlay {
                ZStack {
                    digit(number).offset(y: turned * distance)
                    digit(number + 1).offset(y: (turned - 1) * distance)
                }
                .fixedSize()
                .frame(height: 20)
                .mask {
                    LinearGradient(stops: [.init(color: .clear, location: 0.06), .init(color: .black, location: 0.24),
                                           .init(color: .black, location: 0.76), .init(color: .clear, location: 0.94)],
                                   startPoint: .top, endPoint: .bottom)
                }
            }
        }
    }
}

/// Takes only a part of its view's width, from the right.
private struct PartOfWidth: Layout {
    let part: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        return CGSize(width: size.width * part, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}
#endif
