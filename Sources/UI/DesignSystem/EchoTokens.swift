import AppKit
import SwiftUI

// MARK: - Design Tokens (macOS 27 Native)

enum EchoPalette {
    /// Follows the user's macOS system accent color
    static let accent = Color.accentColor
    /// Native systemRed exclusively for small record/stop glyphs, RecordingDot, destructive confirmations, and error icons
    static let record = Color(nsColor: .systemRed)
    /// Native systemGreen exclusively for small success checkmarks and granted permission indicators
    static let success = Color(nsColor: .systemGreen)
    /// Native systemOrange for warnings and caution icons
    static let warning = Color(nsColor: .systemOrange)
    /// Subtle adaptive tint layered over thickMaterial on borderless floating panels
    static let floatingSurfaceTint = Color(
        nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 0.14, green: 0.15, blue: 0.17, alpha: 0.92)
                : NSColor(srgbRed: 0.97, green: 0.975, blue: 0.985, alpha: 0.94)
        }
    )
}

enum EchoFont {
    static let timer = Font.system(size: 40, weight: .light).monospacedDigit()
    static let islandTimer = Font.system(size: 24, weight: .semibold).monospacedDigit()
    static let largeTitle = Font.system(size: 26, weight: .semibold)
    static let sectionTitle = Font.system(size: 20, weight: .semibold)
    static let title = Font.system(size: 15, weight: .semibold)
    static let headline = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 13, weight: .regular)
    static let callout = Font.system(size: 12, weight: .regular)
    static let caption = Font.system(size: 11, weight: .regular)
}

enum EchoSpace {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 24
}

enum EchoRadius {
    static let window: CGFloat = 20
    static let card: CGFloat = 14
    static let control: CGFloat = 10
    static let small: CGFloat = 8
}

enum EchoMotion {
    static let tap = Animation.snappy(duration: 0.18)
    static let morph = Animation.spring(duration: 0.38, bounce: 0.18)
    static let present = Animation.smooth(duration: 0.30)
    static let dismiss = Animation.smooth(duration: 0.22)
    static let celebrate = Animation.bouncy(duration: 0.45)
    static let authMorph = Animation.spring(duration: 0.42, bounce: 0.16)

    static let notchPeek = Animation.spring(response: 0.44, dampingFraction: 0.75, blendDuration: 0.08)
    static let notchCollapse = Animation.spring(response: 0.36, dampingFraction: 0.91, blendDuration: 0.08)
    static let notchExpand = Animation.spring(response: 0.50, dampingFraction: 0.86, blendDuration: 0.08)

    static let presentDuration: TimeInterval = 0.30
    static let dismissDuration: TimeInterval = 0.22
    static let authSuccessHold: TimeInterval = 0.45
    static let authSettleDelay: TimeInterval = 0.20

    static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : animation
    }
}
