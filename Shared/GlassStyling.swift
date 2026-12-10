import SwiftUI

enum GlassMetrics {
    /// The standard size of a Liquid Glass control, so the wrapped UIKit
    /// paste control matches the SwiftUI buttons beside it.
    static let button: CGFloat = 48

    /// Inset from the container's edges. The same on the sides and the
    /// bottom, so the controls sit evenly in the corners.
    static let margin: CGFloat = 32

    /// Insets of the floating controls over the Messages grid. Smaller than
    /// `margin`: the compact panel is short to begin with.
    static let barInset: CGFloat = 16
    static let barVerticalInset: CGFloat = 12

    /// Padding around the sticker grid, on every side.
    static let gridPadding: CGFloat = 24
}

/// Liquid Glass arrived in iOS 26 and the deployment target is iOS 18, so
/// every use of it is guarded. On 18 the controls keep their plain
/// appearance; nothing is conditioned on the look beyond the look itself.
extension View {
    /// Glass on this control alone, rather than inheriting a container's.
    @ViewBuilder
    func individualGlass() -> some View {
        if #available(iOS 26, *) {
            buttonStyle(.glass).buttonBorderShape(.circle)
        } else {
            self
        }
    }

    /// Glass capsule for a text button, the height of the round controls.
    @ViewBuilder
    func capsuleGlass() -> some View {
        if #available(iOS 26, *) {
            buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
        } else {
            self.padding(.horizontal, 14).frame(height: GlassMetrics.button)
        }
    }

    /// For controls that are not buttons — a `UIViewRepresentable`, say —
    /// where `buttonStyle` has nothing to apply to.
    @ViewBuilder
    func individualGlassEffect(in shape: some Shape = .capsule) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            self
        }
    }
}

extension ToolbarContent {
    /// Drops the toolbar's shared background so each item carries its own.
    @ToolbarContentBuilder
    func withoutSharedBackground() -> some ToolbarContent {
        if #available(iOS 26, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}
