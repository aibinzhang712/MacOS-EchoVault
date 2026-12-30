import AppKit

/// Provides the current screen-space frame of the menu bar status item button
/// so anchor-relative HUDs (e.g. ArchiveSuccessHUD fallback) can appear directly beneath it.
@MainActor
final class StatusItemAnchor {
    static let shared = StatusItemAnchor()

    var provider: (() -> NSRect?)?

    private init() {}

    func screenRect() -> NSRect? {
        provider?()
    }
}
