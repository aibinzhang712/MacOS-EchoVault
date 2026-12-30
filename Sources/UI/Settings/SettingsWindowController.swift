import AppKit
import SwiftUI

/// Dedicated native macOS 27 Settings window (`NavigationSplitView` + grouped `Form`).
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?
    private weak var appState: AppState?
    private weak var coordinator: RecordingCoordinator?
    private var hotKeyManager: HotKeyManager?

    private override init() { super.init() }

    func windowWillClose(_ notification: Notification) {
        if let keys = hotKeyManager?.singleKeys, keys.isTesting { keys.endTest() }
    }

    func configure(
        appState: AppState,
        coordinator: RecordingCoordinator,
        hotKeyManager: HotKeyManager
    ) {
        self.appState = appState
        self.coordinator = coordinator
        self.hotKeyManager = hotKeyManager
    }

    func show() {
        guard let appState, let coordinator, let hotKeyManager else { return }

        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let rootView = SettingsRootView(
            appState: appState,
            coordinator: coordinator,
            hotKeyManager: hotKeyManager
        )
        let hostingController = NSHostingController(rootView: rootView)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.delegate = self
        win.title = "偏好设置"
        win.contentViewController = hostingController
        win.setContentSize(NSSize(width: 720, height: 520))
        win.minSize = NSSize(width: 640, height: 460)
        win.toolbarStyle = .unified
        win.titlebarAppearsTransparent = false
        win.isReleasedWhenClosed = false
        win.center()

        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    #if DEBUG
    func debugSnapshotParts() -> (AppState, RecordingCoordinator, HotKeyManager)? {
        guard let appState, let coordinator, let hotKeyManager else { return nil }
        return (appState, coordinator, hotKeyManager)
    }
    #endif
}
