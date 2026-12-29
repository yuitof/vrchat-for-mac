// SPDX-License-Identifier: MIT
//
// What is in the game window's sound field (ADR-0054): the microphone's switches with their names.
#if compiler(>=6.2)
import SwiftUI

/// The rows of CONTROLS, one beside each icon of the bar.
@available(macOS 26.0, *)
struct SoundField<Controls: View>: View {
    /// Its size, with the height of the bar beside it.
    static var size: CGSize { CGSize(width: 176, height: 124) }
    /// From the controls to the field's edges and between them, as in the bar (SidebarLayout.buttonMargin).
    private static var inset: CGFloat { 7 }

    @ViewBuilder let controls: Controls

    var body: some View {
        VStack(spacing: Self.inset) { controls }
            .padding(Self.inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Microphone")
    }
}
#endif
