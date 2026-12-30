import AppKit
import Combine
import SwiftUI

// MARK: - Unified Single-Row Banner

enum EchoBannerKind: Equatable {
    case info
    case success
    case warning
    case error

    var color: Color {
        switch self {
        case .info: return EchoPalette.accent
        case .success: return EchoPalette.success
        case .warning: return EchoPalette.warning
        case .error: return EchoPalette.record
        }
    }

    var symbol: String {
        switch self {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "exclamationmark.octagon.fill"
        }
    }
}

struct EchoBannerAction {
    let title: String
    let handler: () -> Void
}

struct EchoBanner: View {
    let kind: EchoBannerKind
    let title: String
    var symbol: String? = nil
    var action: EchoBannerAction? = nil

    var body: some View {
        HStack(spacing: EchoSpace.s) {
            Image(systemName: symbol ?? kind.symbol)
                .font(.system(size: 13, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(kind.color)

            Text(title)
                .font(EchoFont.body)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: EchoSpace.xs)

            if let action {
                Button(action.title, action: action.handler)
                    .buttonStyle(EchoButtonStyle(kind: .neutral, size: .small))
            }
        }
        .padding(.horizontal, EchoSpace.m)
        .padding(.vertical, EchoSpace.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(kind.color.opacity(0.10))
        )
    }
}

// MARK: - KeyHint Badge

struct KeyHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
            )
    }
}

// MARK: - Record / Stop Semantic Glyph

enum RecordGlyphShape {
    case dot
    case square
}

struct RecordGlyph: View {
    let shape: RecordGlyphShape
    var size: CGFloat = 10

    var body: some View {
        Group {
            switch shape {
            case .dot:
                Circle()
                    .fill(EchoPalette.record)
            case .square:
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(EchoPalette.record)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Neutral Monochrome Icon Tile

struct IconTile: View {
    let systemName: String
    var size: CGFloat = 26

    var body: some View {
        ZStack {
            Circle()
                .fill(.fill.tertiary)
            Image(systemName: systemName)
                .font(.system(size: size * 0.46, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.primary)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Waveform Track Legend Swatch

struct TrackSwatch: View {
    let isMe: Bool

    var body: some View {
        Capsule(style: .continuous)
            .fill(Color.primary.opacity(isMe ? 0.85 : 0.36))
            .frame(width: 3, height: 12)
    }
}

// MARK: - Category / Selection Chip

struct EchoChip: View {
    let title: String
    let isSelected: Bool
    @State private var isHovered = false

    var body: some View {
        Text(title)
            .font(.system(size: 13, weight: isSelected ? .medium : .regular))
            .lineLimit(1)
            .truncationMode(.middle)
            .help(title)
            .foregroundStyle(isSelected ? Color.accentColor : .primary)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(
                Capsule(style: .continuous)
                    .fill(backgroundStyle)
            )
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
    }

    private var backgroundStyle: AnyShapeStyle {
        if isSelected {
            return AnyShapeStyle(Color.accentColor.opacity(0.16))
        }
        return isHovered ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.fill.quaternary)
    }
}

// MARK: - Recent Suggestion Chip

struct SuggestionChip: View {
    let title: String
    @State private var isHovered = false

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(isHovered ? .primary : .secondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                Capsule(style: .continuous)
                    .fill(isHovered ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.fill.quaternary))
            )
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
    }
}

// MARK: - Recording Dot (Smooth Opacity Breath)

struct RecordingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var size: CGFloat = 8
    var body: some View {
        RecordingDotLayer(size: size, animates: !reduceMotion)
            .frame(width: size, height: size)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// A composited opacity animation keeps the 1.2 s pulse off the SwiftUI layout path.
private struct RecordingDotLayer: NSViewRepresentable {
    let size: CGFloat
    let animates: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let layer = view.layer else { return }
        layer.backgroundColor = NSColor.systemRed.cgColor
        layer.cornerRadius = size / 2
        if !animates {
            layer.removeAnimation(forKey: "pulse")
        } else if layer.animation(forKey: "pulse") == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.5
            pulse.duration = 1.2
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            layer.add(pulse, forKey: "pulse")
        }
    }
}

// MARK: - Shared Live Audio Level History

@MainActor
final class LevelHistory: ObservableObject {
    static let capacity = 72

    struct Frame {
        var mic: Float = 0
        var system: Float = 0
    }

    private(set) var frames = Array(repeating: Frame(), count: capacity)
    @Published private var revision: UInt = 0
    private(set) var cursor = 0

    // Preserve every sample for the next reveal. Hidden canvases don't need a
    // SwiftUI invalidation on every writer tick.
    func push(mic: Float, system: Float, notify: Bool = true) {
        if notify { revision &+= 1 }
        frames[cursor] = Frame(mic: mic, system: system)
        cursor = (cursor + 1) % frames.count
    }

    func reset() {
        revision &+= 1
        frames = Array(repeating: Frame(), count: Self.capacity)
        cursor = 0
    }
}

// MARK: - Mirrored Monochrome Dual-Track Canvas Waveform

struct StereoWaveformView: View {
    @ObservedObject var history: LevelHistory
    var height: CGFloat = 40

    var body: some View {
        let frames = history.frames
        let cursor = history.cursor
        Canvas { context, size in
            let midY = size.height / 2.0

            // Subtle baseline across full width
            let baseline = CGRect(x: 0, y: midY - 0.25, width: size.width, height: 0.5)
            context.fill(Path(baseline), with: .color(Color.primary.opacity(0.10)))

            let barWidth: CGFloat = 2.5
            let spacing: CGFloat = 2
            let strideWidth = barWidth + spacing
            let maxBars = max(1, Int((size.width + spacing) / strideWidth))
            let sampleCount = frames.count
            guard sampleCount > 0 else { return }

            let drawCount = min(maxBars, sampleCount)
            let startIndex = sampleCount - drawCount
            let halfHeight = max(2, midY - 1.5)
            let totalWidth = CGFloat(drawCount) * barWidth + CGFloat(max(0, drawCount - 1)) * spacing
            let originX = size.width - totalWidth

            for i in 0..<drawCount {
                let sampleIdx = (cursor + startIndex + i) % sampleCount
                let progress = drawCount > 1 ? Double(i) / Double(drawCount - 1) : 1.0
                let alpha = 0.30 + 0.62 * progress
                let x = originX + CGFloat(i) * strideWidth

                let micVal = CGFloat(max(0, min(1, frames[sampleIdx].mic)))
                let sysVal = CGFloat(max(0, min(1, frames[sampleIdx].system)))

                if micVal < 0.03 && sysVal < 0.03 {
                    let dotRect = CGRect(x: x, y: midY - 1, width: barWidth, height: 2)
                    context.fill(
                        Path(roundedRect: dotRect, cornerRadius: 1),
                        with: .color(Color.primary.opacity(alpha * 0.5))
                    )
                    continue
                }

                let micH = max(1, halfHeight * micVal)
                let micRect = CGRect(x: x, y: midY - 0.5 - micH, width: barWidth, height: micH)
                context.fill(
                    Path(roundedRect: micRect, cornerRadius: 1.25),
                    with: .color(Color.primary.opacity(alpha))
                )

                let sysH = max(1, halfHeight * sysVal)
                let sysRect = CGRect(x: x, y: midY + 0.5, width: barWidth, height: sysH)
                context.fill(
                    Path(roundedRect: sysRect, cornerRadius: 1.25),
                    with: .color(Color.primary.opacity(alpha * 0.42))
                )
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - Unified macOS Neutral Button System

enum EchoButtonKind {
    case neutral
    case plain
    case destructiveTinted
    case accent
    case onDark
    case onDarkSubtle
}

enum EchoButtonSize {
    case large   // 44pt
    case regular // 32pt
    case small   // 28pt
    case island  // 30pt

    var height: CGFloat {
        switch self {
        case .large: return 44
        case .regular: return 32
        case .small: return 28
        case .island: return 30
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .large: return 16
        case .regular: return 14
        case .small: return 10
        case .island: return 12
        }
    }

    var font: Font {
        switch self {
        case .large:
            return .system(size: 13, weight: .semibold)
        case .regular:
            return .system(size: 13, weight: .medium)
        case .small:
            return .system(size: 12, weight: .medium)
        case .island:
            return .system(size: 12, weight: .semibold)
        }
    }
}

struct EchoButtonStyle: ButtonStyle {
    var kind: EchoButtonKind = .neutral
    var size: EchoButtonSize = .regular
    var fullWidth: Bool = false
    var isCircular: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        EchoButtonBody(
            configuration: configuration,
            kind: kind,
            size: size,
            fullWidth: fullWidth,
            isCircular: isCircular
        )
    }
}

private struct EchoButtonBody: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let configuration: ButtonStyle.Configuration
    let kind: EchoButtonKind
    let size: EchoButtonSize
    let fullWidth: Bool
    let isCircular: Bool

    @State private var isHovered = false

    private var foregroundStyle: AnyShapeStyle {
        switch kind {
        case .neutral:
            return AnyShapeStyle(.primary)
        case .plain:
            return isHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
        case .destructiveTinted:
            return AnyShapeStyle(EchoPalette.record)
        case .accent, .onDark:
            return AnyShapeStyle(Color.white)
        case .onDarkSubtle:
            return AnyShapeStyle(Color.white.opacity(isHovered ? 0.98 : 0.88))
        }
    }

    private var baseFill: AnyShapeStyle {
        switch kind {
        case .neutral:
            return isHovered ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.fill.tertiary)
        case .plain:
            return isHovered ? AnyShapeStyle(.fill.quaternary) : AnyShapeStyle(Color.clear)
        case .destructiveTinted:
            return AnyShapeStyle(EchoPalette.record.opacity(isHovered ? 0.20 : 0.14))
        case .accent:
            return AnyShapeStyle(Color.accentColor)
        case .onDark:
            return AnyShapeStyle(Color.white.opacity(isHovered ? 0.28 : 0.20))
        case .onDarkSubtle:
            return AnyShapeStyle(Color.white.opacity(isHovered ? 0.19 : 0.13))
        }
    }

    var body: some View {
        let shape = Capsule(style: .continuous)
        configuration.label
            .font(size.font)
            .foregroundStyle(foregroundStyle)
            .padding(.horizontal, isCircular ? 0 : size.horizontalPadding)
            .frame(
                width: isCircular ? size.height : nil,
                height: size.height
            )
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background {
                ZStack {
                    shape.fill(baseFill)
                    if kind == .accent && isHovered {
                        shape.fill(Color.white.opacity(0.08))
                    }
                    if configuration.isPressed {
                        shape.fill(Color.black.opacity(0.06))
                    }
                }
            }
            .contentShape(shape)
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(EchoMotion.resolve(EchoMotion.tap, reduceMotion: reduceMotion), value: configuration.isPressed)
            .animation(EchoMotion.resolve(EchoMotion.tap, reduceMotion: reduceMotion), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

// MARK: - Ghost Circular Icon Button

struct EchoIconButtonStyle: ButtonStyle {
    var size: CGFloat = 26

    func makeBody(configuration: Configuration) -> some View {
        EchoIconButtonBody(configuration: configuration, size: size)
    }
}

private struct EchoIconButtonBody: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let configuration: ButtonStyle.Configuration
    let size: CGFloat
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(isHovered ? .primary : .secondary)
            .frame(width: size, height: size)
            .background(
                Circle()
                    .fill(isHovered ? AnyShapeStyle(.fill.quaternary) : AnyShapeStyle(Color.clear))
            )
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(EchoMotion.resolve(EchoMotion.tap, reduceMotion: reduceMotion), value: configuration.isPressed)
            .animation(EchoMotion.resolve(EchoMotion.tap, reduceMotion: reduceMotion), value: isHovered)
            .onHover { isHovered = $0 }
    }
}
