import AppKit
import SwiftUI

enum PrivacyTint: String, CaseIterable, Identifiable {
    case green
    case blue
    case amber
    case violet

    var id: String { rawValue }

    var title: String {
        switch self {
        case .green: return "青绿"
        case .blue: return "湖蓝"
        case .amber: return "琥珀"
        case .violet: return "薰紫"
        }
    }

    /// Dynamic color resolved against the status bar button's appearance at draw time.
    var color: NSColor {
        switch self {
        case .green:
            return Self.dynamicColor(
                dark: NSColor(srgbRed: 0x4C / 255.0, green: 0xD3 / 255.0, blue: 0xA0 / 255.0, alpha: 1.0),
                light: NSColor(srgbRed: 0x13 / 255.0, green: 0x87 / 255.0, blue: 0x5A / 255.0, alpha: 1.0)
            )
        case .blue:
            return Self.dynamicColor(
                dark: NSColor(srgbRed: 0x5A / 255.0, green: 0xB0 / 255.0, blue: 0xFF / 255.0, alpha: 1.0),
                light: NSColor(srgbRed: 0x1F / 255.0, green: 0x6F / 255.0, blue: 0xD1 / 255.0, alpha: 1.0)
            )
        case .amber:
            return Self.dynamicColor(
                dark: NSColor(srgbRed: 0xFF / 255.0, green: 0xC0 / 255.0, blue: 0x4D / 255.0, alpha: 1.0),
                light: NSColor(srgbRed: 0xB5 / 255.0, green: 0x78 / 255.0, blue: 0x00 / 255.0, alpha: 1.0)
            )
        case .violet:
            return Self.dynamicColor(
                dark: NSColor(srgbRed: 0xB8 / 255.0, green: 0x9C / 255.0, blue: 0xFF / 255.0, alpha: 1.0),
                light: NSColor(srgbRed: 0x70 / 255.0, green: 0x48 / 255.0, blue: 0xC8 / 255.0, alpha: 1.0)
            )
        }
    }

    var swatch: Color {
        Color(nsColor: color)
    }

    private static func dynamicColor(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }
}

enum MenuBarIconStyle: String, CaseIterable, Identifiable, Codable {
    case waveform
    case waveformMic
    case mic
    case tape

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .waveform: return "waveform"
        case .waveformMic: return "waveform.and.mic"
        case .mic: return "mic"
        case .tape: return "recordingtape"
        }
    }

    var title: String {
        switch self {
        case .waveform: return "声波"
        case .waveformMic: return "声波麦克风"
        case .mic: return "麦克风"
        case .tape: return "磁带"
        }
    }
}

enum MenuBarGlyph {
    private static let barHeights: [CGFloat] = [3.5, 7.0, 9.5, 6.0, 3.5]

    static func baseImage(style: MenuBarIconStyle) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        if let symbol = NSImage(systemSymbolName: style.symbolName, accessibilityDescription: "EchoVault")?
            .withSymbolConfiguration(config) {
            symbol.isTemplate = true
            return symbol
        }

        // Fallback to drawn 18x18 glyph if symbol unavailable
        let fallback = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            drawGlyph(in: rect)
            return true
        }
        fallback.isTemplate = true
        return fallback
    }

    /// Fallback glyph drawer into an 18x18pt (or scaled) non-flipped rect.
    static func drawGlyph(in rect: NSRect) {
        guard let ctx = NSGraphicsContext.current else { return }
        ctx.saveGraphicsState()
        defer { ctx.restoreGraphicsState() }

        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        let transform = NSAffineTransform()
        transform.translateX(by: rect.minX, yBy: rect.minY)
        transform.scaleX(by: sx, yBy: sy)
        transform.concat()

        let bodyRect = NSRect(x: 1.0, y: 2.5, width: 16.0, height: 13.0)
        NSColor.black.setFill()
        NSBezierPath(roundedRect: bodyRect, xRadius: 4.0, yRadius: 4.0).fill()

        ctx.compositingOperation = .destinationOut
        let barWidth: CGFloat = 1.5
        let spacing: CGFloat = 1.25
        let totalWidth = CGFloat(barHeights.count) * barWidth + CGFloat(barHeights.count - 1) * spacing
        let startX = 9.0 - totalWidth / 2.0

        NSColor.black.setFill()
        for (index, height) in barHeights.enumerated() {
            let x = startX + CGFloat(index) * (barWidth + spacing)
            let y = 9.0 - height / 2.0
            let barRect = NSRect(x: x, y: y, width: barWidth, height: height)
            NSBezierPath(roundedRect: barRect, xRadius: 0.75, yRadius: 0.75).fill()
        }
    }

    /// nil badge -> template image; otherwise labelColor-tinted image with a punched-out top-right badge dot (isTemplate=false).
    static func image(style: MenuBarIconStyle = .waveform, badge: NSColor?) -> NSImage {
        let base = baseImage(style: style)
        guard let badge else { return base }

        let size = base.size
        let w = max(size.width, 16)
        let h = max(size.height, 16)
        let targetSize = NSSize(width: w, height: h)

        let img = NSImage(size: targetSize, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current else { return false }

            let drawRect = NSRect(
                x: (w - size.width) / 2.0,
                y: (h - size.height) / 2.0,
                width: size.width,
                height: size.height
            )
            base.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            NSColor.labelColor.setFill()
            rect.fill(using: .sourceAtop)

            let center = NSPoint(x: w - 3.5, y: h - 3.5)

            ctx.saveGraphicsState()
            ctx.compositingOperation = .destinationOut
            let cutoutRadius: CGFloat = 3.6
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(
                x: center.x - cutoutRadius,
                y: center.y - cutoutRadius,
                width: cutoutRadius * 2,
                height: cutoutRadius * 2
            )).fill()
            ctx.restoreGraphicsState()

            let dotRadius: CGFloat = 2.6
            badge.setFill()
            NSBezierPath(ovalIn: NSRect(
                x: center.x - dotRadius,
                y: center.y - dotRadius,
                width: dotRadius * 2,
                height: dotRadius * 2
            )).fill()
            return true
        }
        img.isTemplate = false
        return img
    }

    /// Low-key tinted glyph for privacy mode recording (no badge cutout, isTemplate=false).
    static func tintedImage(style: MenuBarIconStyle = .waveform, tint: NSColor) -> NSImage {
        let base = baseImage(style: style)
        let size = base.size
        let w = max(size.width, 16)
        let h = max(size.height, 16)
        let targetSize = NSSize(width: w, height: h)

        let img = NSImage(size: targetSize, flipped: false) { rect in
            let drawRect = NSRect(
                x: (w - size.width) / 2.0,
                y: (h - size.height) / 2.0,
                width: size.width,
                height: size.height
            )
            base.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            tint.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        img.isTemplate = false
        return img
    }
}
