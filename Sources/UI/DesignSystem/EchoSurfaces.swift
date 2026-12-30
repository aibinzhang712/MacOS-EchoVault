import AppKit
import SwiftUI

// MARK: - Direct Single-Layer Floating Card Host

/// Direct `NSHostingView` host for transparent borderless `NSPanel`s.
/// Eliminates outer `NSGlassEffectView` refractive halos and reliably reports SwiftUI `fittingSize` changes.
@MainActor
final class FloatingCardHostView<Content: View>: NSHostingView<Content> {
    var onFittingSizeChange: ((NSSize) -> Void)?
    private var lastReportedFittingSize: NSSize = .zero

    required init(rootView: Content) {
        super.init(rootView: rootView)
        self.safeAreaRegions = []
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
        self.layer?.masksToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        scheduleSizeReportIfNeeded()
    }

    override func layout() {
        super.layout()
        scheduleSizeReportIfNeeded()
    }

    private func scheduleSizeReportIfNeeded() {
        guard onFittingSizeChange != nil else { return }
        let measured = fittingSize
        guard measured.width > 10, measured.height > 10 else { return }
        guard abs(measured.width - lastReportedFittingSize.width) > 0.5
                || abs(measured.height - lastReportedFittingSize.height) > 0.5 else { return }
        lastReportedFittingSize = measured
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let latest = self.fittingSize
            guard latest.width > 10, latest.height > 10 else { return }
            self.lastReportedFittingSize = latest
            self.onFittingSizeChange?(latest)
        }
    }
}

// MARK: - Surface Modifiers

extension View {
    /// Zero-halo single-clip floating card surface for borderless `NSPanel`s.
    /// Automatically adapts to Reduce Transparency and Increase Contrast accessibility preferences.
    func echoFloatingSurface(cornerRadius: CGFloat = EchoRadius.window) -> some View {
        modifier(EchoFloatingSurfaceModifier(cornerRadius: cornerRadius))
    }

    /// Solid-tinted content card (L1) inside popovers or floating panels — never stacks extra blur.
    func echoCard(cornerRadius: CGFloat = EchoRadius.card) -> some View {
        modifier(EchoCardModifier(cornerRadius: cornerRadius))
    }

    /// Pointing hand cursor on hover without cursor stack leaks.
    func echoPointingCursor() -> some View {
        modifier(EchoPointingCursorModifier())
    }
}

private struct EchoFloatingSurfaceModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let borderOpacity: Double = contrast == .increased ? 1.0 : 0.55
        let borderWidth: CGFloat = contrast == .increased ? 1.0 : 0.75

        content
            .background {
                if reduceTransparency {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    ZStack {
                        shape.fill(.thickMaterial)
                        shape.fill(EchoPalette.floatingSurfaceTint)
                    }
                }
            }
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    Color(nsColor: .separatorColor).opacity(borderOpacity),
                    lineWidth: borderWidth
                )
            )
    }
}

private struct EchoCardModifier: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(shape.fill(.fill.quaternary))
            .overlay(
                shape.strokeBorder(
                    contrast == .increased ? Color(nsColor: .separatorColor) : Color.clear,
                    lineWidth: contrast == .increased ? 1.0 : 0
                )
            )
    }
}

private struct EchoPointingCursorModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    NSCursor.pointingHand.set()
                case .ended:
                    NSCursor.arrow.set()
                }
            }
            .onDisappear {
                NSCursor.arrow.set()
            }
    }
}
