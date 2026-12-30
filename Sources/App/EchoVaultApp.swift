import AppKit
import Combine
import LocalAuthentication
import SwiftUI

#if !ECHOVAULT_UI_TEST
@main
#endif
struct EchoVaultApp: App {
    @NSApplicationDelegateAdaptor(EchoVaultAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

/// Renders adaptive idle and native recording menu bar icons.
private enum MenuBarIconRenderer {
    static func idleIcon(style: MenuBarIconStyle, badge: NSColor? = nil) -> NSImage {
        MenuBarGlyph.image(style: style, badge: badge)
    }

    static func privacyRecordingIcon(style: MenuBarIconStyle, tint: PrivacyTint) -> NSImage {
        MenuBarGlyph.tintedImage(style: style, tint: tint.color)
    }

    @MainActor private static var dots: [Int: NSImage] = [:]

    @MainActor static func recordingDotImage(pulse: CGFloat, warning: Bool) -> NSImage {
        let phase = Int((max(0, min(1, pulse)) * 16).rounded())
        let key = phase + (warning ? 17 : 0)
        if let cached = dots[key] { return cached }
        let tint: NSColor = warning ? .systemOrange : .systemRed
        let clamped = CGFloat(phase) / 16
        let size = NSSize(width: 14, height: 14)
        let image = NSImage(size: size, flipped: false) { _ in
            // Outer breathing halo
            let haloRadius: CGFloat = 4.2 + 2.2 * clamped
            let haloRect = NSRect(
                x: 7.0 - haloRadius,
                y: 7.0 - haloRadius,
                width: haloRadius * 2,
                height: haloRadius * 2
            )
            tint.withAlphaComponent(0.32 * (1.0 - clamped * 0.55)).setFill()
            NSBezierPath(ovalIn: haloRect).fill()

            // Inner solid core with subtle brightness pulse
            let coreRadius: CGFloat = 3.1 + 0.5 * clamped
            let coreRect = NSRect(
                x: 7.0 - coreRadius,
                y: 7.0 - coreRadius,
                width: coreRadius * 2,
                height: coreRadius * 2
            )
            tint.withAlphaComponent(0.55 + 0.45 * clamped).setFill()
            NSBezierPath(ovalIn: coreRect).fill()
            return true
        }
        image.isTemplate = false
        dots[key] = image
        return image
    }

    static func recordingAttributedTitle(_ elapsed: String) -> NSAttributedString {
        NSAttributedString(
            string: " \(elapsed)",
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ]
        )
    }
}

/// NSResponder-backed tracking overlay inside `NSStatusBarButton` so AppKit reliably delivers
/// `mouseEntered:` / `mouseMoved:` / `mouseExited:` even when the app is inactive.
private final class StatusBarHoverTrackingView: NSView {
    var onHoverActivity: (() -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverActivity?()
    }

    override func mouseMoved(with event: NSEvent) {
        onHoverActivity?()
    }

    override func mouseExited(with event: NSEvent) {
        onHoverActivity?()
    }
}

@MainActor
final class EchoVaultAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var appState: AppState!
    private var coordinator: RecordingCoordinator!
    private var hotKeyManager: HotKeyManager!
    private var levelHistory: LevelHistory!
    private var indicatorController: RecordingIndicatorPanelController!

    private var statusItem: NSStatusItem!
    private var hoverTrackingView: StatusBarHoverTrackingView!
    private var popover: NSPopover!

    private var cancellables = Set<AnyCancellable>()
    private var previousPhase: RecordingPhase = .idle
    private var statusBarAnimTimer: Timer?
    private var statusBarAnimStart: TimeInterval = 0

    // Polling-based hover-to-open & click-conflict guard state
    private var hoverPollTimer: Timer?
    private var hoverDwellStart: TimeInterval?
    private var pointerLeftAt: TimeInterval?
    private var hoverSessionConsumed = false
    private var popoverOpenedByHover = false
    private var hoverOpenedAt: TimeInterval = 0
    private var isPointerInsidePopover = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)

        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let diagnostic = !(environment["ECHOVAULT_PREVIEW"] ?? "").isEmpty
            || !(environment["ECHOVAULT_SELF_TEST"] ?? "").isEmpty
        #else
        let diagnostic = false
        #endif
        let state = AppState(isDiagnosticSession: diagnostic)
        let coord = RecordingCoordinator(appState: state)
        let history = LevelHistory()
        let hotKey = HotKeyManager(
            isPreview: diagnostic,
            onRegistrationError: { [weak state] in state?.hotKeyError = $0 },
            onToggleRecording: { coord.toggleRecording() },
            onStartRecording: {
                guard !state.phase.isRecording, !state.isStartingRecording,
                      !state.isFinishingRecording, !state.hasPendingArchiveWindow else { return }
                coord.startRecording()
            }
        )

        self.appState = state
        self.coordinator = coord
        self.levelHistory = history
        self.hotKeyManager = hotKey
        self.previousPhase = state.phase
        self.indicatorController = RecordingIndicatorPanelController(appState: state) { [weak coord] in
            coord?.stopAndPresentNamingWindow()
        }

        NotchIslandController.shared.configure(
            appState: state,
            levelHistory: history,
            discardAuth: coord.discardAuth,
            onStop: { [weak coord] in coord?.stopAndPresentNamingWindow() },
            onQuickSave: { [weak coord] in coord?.stopAndQuickSave() },
            onDiscard: { [weak coord] in coord?.requestDiscardActiveRecording(from: .island) }
        )
        SettingsWindowController.shared.configure(
            appState: state,
            coordinator: coord,
            hotKeyManager: hotKey
        )
        OnboardingWindowController.shared.configure(appState: state)

        setupStatusItemAndPopover()

        StatusItemAnchor.shared.provider = { [weak self] in
            self?.statusButtonScreenRect()
        }

        coord.onRequestDismissPopover = { [weak self] in
            self?.popover?.performClose(nil)
        }
        coord.onDidDiscardRecording = { [weak state] in
            guard state?.privacyMode != true else { return }
            if NotchIslandController.shared.prefersIsland {
                NotchIslandController.shared.presentNotice(symbol: "trash", text: "已丢弃")
            }
        }

        #if DEBUG
        if ProcessInfo.processInfo.environment["ECHOVAULT_SELF_TEST"] == "recording_island" {
            bindStatusBarUpdates()
            runRecordingIslandSelfTest()
            return
        }
        if ProcessInfo.processInfo.environment["ECHOVAULT_SELF_TEST"] == "privacy_mode" {
            bindStatusBarUpdates()
            runPrivacyModeSelfTest()
            return
        }
        if ProcessInfo.processInfo.environment["ECHOVAULT_SELF_TEST"] == "discard_auth" {
            bindStatusBarUpdates()
            runDiscardAuthSelfTest()
            return
        }
        if UIPreviewHarness.launchIfRequested(
            appState: state,
            coordinator: coord,
            levelHistory: history,
            indicatorController: indicatorController,
            showPopover: { [weak self] in
                self?.showPopover(activate: true)
            }
        ) {
            return
        }
        if diagnostic { return }
        #endif

        bindStatusBarUpdates()
        coord.startMonitoring()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if OnboardingWindowController.shared.isCompleted {
                state.requestInitialPermissionsOnLaunch()
            } else {
                OnboardingWindowController.shared.show()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let coordinator, appState?.isDiagnosticSession != true else { return .terminateNow }
        return coordinator.requestTermination(sender)
    }

    private func setupStatusItemAndPopover() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = MenuBarIconRenderer.idleIcon(style: appState.menuBarIconStyle)
            button.imagePosition = .imageOnly
            button.toolTip = appState.hoverToOpen ? nil : (appState.privacyMode ? "EchoVault" : "EchoVault · 就绪")
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])

            let tracker = StatusBarHoverTrackingView(frame: button.bounds)
            tracker.autoresizingMask = [.width, .height]
            tracker.onHoverActivity = { [weak self] in
                self?.startHoverPolling()
            }
            button.addSubview(tracker)
            self.hoverTrackingView = tracker
        }
        self.statusItem = item

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        let host = NSHostingController(
            rootView: MenuBarDropdownView(
                appState: appState,
                coordinator: coordinator,
                levelHistory: levelHistory,
                onOpenSettings: { [weak self] in
                    self?.popover.performClose(nil)
                    SettingsWindowController.shared.show()
                },
                onPointerInside: { [weak self] inside in
                    self?.handlePopoverPointer(inside)
                }
            )
        )
        host.sizingOptions = [.preferredContentSize]
        pop.contentViewController = host
        self.popover = pop
    }

    private func showPopover(activate: Bool) {
        guard let button = statusItem.button else { return }
        appState.refreshCatalogIfNeeded()
        if activate {
            NSApp.activate(ignoringOtherApps: true)
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if activate {
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    // MARK: - Polling-Based Hover-to-Open Tracking

    private func statusButtonScreenRect() -> NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil)).insetBy(dx: -2, dy: -2)
    }

    private func startHoverPolling() {
        guard hoverPollTimer == nil,
              (appState.hoverToOpen && !appState.privacyMode) || popoverOpenedByHover else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hoverTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverPollTimer = timer
    }

    private func stopHoverPolling() {
        hoverPollTimer?.invalidate()
        hoverPollTimer = nil
    }

    private func hoverTick() {
        if (!appState.hoverToOpen || appState.privacyMode) && !popoverOpenedByHover {
            hoverDwellStart = nil
            hoverSessionConsumed = false
            stopHoverPolling()
            return
        }
        let mouse = NSEvent.mouseLocation
        let now = ProcessInfo.processInfo.systemUptime
        let insideButton = statusButtonScreenRect()?.contains(mouse) == true
        let insidePopover = popover.isShown
            && (popover.contentViewController?.view.window?.frame.contains(mouse) == true)

        if insidePopover {
            handlePopoverPointer(true)
            // The popover is now interactive and no longer auto-closes on exit.
            // AppKit tracking will restart polling on the next button entry.
            hoverDwellStart = nil
            stopHoverPolling()
            return
        }

        if insideButton {
            pointerLeftAt = nil
            if NSEvent.pressedMouseButtons != 0 {
                hoverDwellStart = nil
                return
            }
            if appState.hoverToOpen && !appState.privacyMode && !popover.isShown && !hoverSessionConsumed {
                if hoverDwellStart == nil {
                    hoverDwellStart = now
                }
                if let dwellStart = hoverDwellStart, now - dwellStart >= appState.hoverOpenDelay {
                    hoverDwellStart = nil
                    showPopover(activate: false)
                    popoverOpenedByHover = true
                    hoverOpenedAt = now
                }
            }
        } else {
            hoverDwellStart = nil
            hoverSessionConsumed = false
            if popover.isShown && popoverOpenedByHover && !isPointerInsidePopover {
                if pointerLeftAt == nil {
                    pointerLeftAt = now
                }
                if let leftAt = pointerLeftAt, now - leftAt >= 0.8 {
                    popover.performClose(nil)
                    pointerLeftAt = nil
                }
            } else {
                pointerLeftAt = nil
            }
            if !(popover.isShown && popoverOpenedByHover) {
                stopHoverPolling()
            }
        }
    }

    private func handlePopoverPointer(_ inside: Bool) {
        isPointerInsidePopover = inside
        if inside {
            pointerLeftAt = nil
            if popoverOpenedByHover {
                popoverOpenedByHover = false
                NSApp.activate(ignoringOtherApps: true)
                popover.contentViewController?.view.window?.makeKey()
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        coordinator.discardAuth.cancelEmbedded(on: .popover)
        popoverOpenedByHover = false
        isPointerInsidePopover = false
        hoverSessionConsumed = statusButtonScreenRect()?.contains(NSEvent.mouseLocation) == true
        pointerLeftAt = nil
        hoverDwellStart = nil
    }

    // MARK: - Click & Context Menu

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }

        hoverDwellStart = nil
        hoverSessionConsumed = true

        if NSApp.currentEvent?.type == .rightMouseUp {
            if popover.isShown {
                popover.performClose(nil)
            }
            appState.refreshCatalogIfNeeded { [weak self, weak button] in
                guard let self, let button else { return }
                self.statusItem.menu = self.buildContextMenu()
                button.performClick(nil)
                self.statusItem.menu = nil
            }
            return
        }

        if popover.isShown {
            if popoverOpenedByHover && (ProcessInfo.processInfo.systemUptime - hoverOpenedAt) < 1.0 {
                popoverOpenedByHover = false
                NSApp.activate(ignoringOtherApps: true)
                popover.contentViewController?.view.window?.makeKey()
            } else {
                popover.performClose(sender)
            }
        } else {
            popoverOpenedByHover = false
            showPopover(activate: true)
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()

        let recordTitle = appState.isFinishingRecording ? "正在保存录音…" :
            (appState.isStartingRecording ? "取消启动" : (appState.phase.isRecording ? "结束并存储" : "开始录音"))
        let recordItem = NSMenuItem(title: recordTitle, action: #selector(toggleRecordingFromMenu), keyEquivalent: "")
        recordItem.target = self
        if appState.isFinishingRecording { recordItem.action = nil; recordItem.isEnabled = false }
        menu.addItem(recordItem)

        if appState.phase.isRecording {
            let quickSaveItem = NSMenuItem(title: "结束并随手存", action: #selector(quickSaveRecordingFromMenu), keyEquivalent: "")
            quickSaveItem.target = self
            menu.addItem(quickSaveItem)
        }

        if appState.hasPendingArchiveWindow {
            let pendingItem = NSMenuItem(title: "查看待存储录音", action: #selector(showPendingArchiveFromMenu), keyEquivalent: "")
            pendingItem.target = self
            menu.addItem(pendingItem)
        }

        menu.addItem(.separator())

        let count = coordinator.pendingItemCount
        let pending = NSMenuItem(title: count > 0 ? "待处理录音（\(count)）" : "待处理录音",
                                 action: #selector(openPendingItems), keyEquivalent: "")
        pending.target = self
        menu.addItem(pending)

        if let latest = appState.visibleRecentRecordings.first {
            let reveal = NSMenuItem(title: "在访达中显示上次存档", action: #selector(revealArchive(_:)), keyEquivalent: "")
            reveal.target = self
            reveal.representedObject = URL(fileURLWithPath: latest.path)
            menu.addItem(reveal)
        }
        if coordinator.needsRecovery {
            let recovery = NSMenuItem(title: "打开待恢复目录", action: #selector(openRecoveryDirectory), keyEquivalent: "")
            recovery.target = self
            menu.addItem(recovery)
            let retry = NSMenuItem(title: "重试恢复录音", action: #selector(retryRecovery), keyEquivalent: "")
            retry.target = self
            menu.addItem(retry)
        }

        let vaultItem = NSMenuItem(title: "打开存储目录", action: #selector(openVaultFromMenu), keyEquivalent: "")
        vaultItem.target = self
        menu.addItem(vaultItem)

        if appState.hasInboxDestination {
            let inboxItem = NSMenuItem(title: "打开知识库收件箱", action: #selector(openInboxFromMenu), keyEquivalent: "")
            inboxItem.target = self
            menu.addItem(inboxItem)
        }

        if appState.quickSaveRootURL != nil {
            let quickSaveDirItem = NSMenuItem(title: "打开随手存目录", action: #selector(openQuickSaveFromMenu), keyEquivalent: "")
            quickSaveDirItem.target = self
            menu.addItem(quickSaveDirItem)
        }

        let privacyItem = NSMenuItem(title: "隐私模式", action: #selector(togglePrivacyModeFromMenu), keyEquivalent: "")
        privacyItem.target = self
        privacyItem.state = appState.privacyMode ? .on : .off
        menu.addItem(privacyItem)

        let indicatorRoot = NSMenuItem(title: "录音指示器", action: nil, keyEquivalent: "")
        let indicatorSubmenu = NSMenu()
        for style in IndicatorStyle.allCases {
            let item = NSMenuItem(title: style.title, action: #selector(selectIndicatorStyleFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = (appState.indicatorStyle == style) ? .on : .off
            indicatorSubmenu.addItem(item)
        }
        indicatorRoot.submenu = indicatorSubmenu
        menu.addItem(indicatorRoot)

        let settingsItem = NSMenuItem(title: "偏好设置…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 EchoVault", action: #selector(quitAppFromMenu), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    @objc private func toggleRecordingFromMenu() {
        coordinator.toggleRecording()
    }

    @objc private func quickSaveRecordingFromMenu() {
        coordinator.stopAndQuickSave()
    }

    @objc private func showPendingArchiveFromMenu() {
        coordinator.bringPendingSaveWindowToFront()
    }

    @objc private func openPendingItems() {
        coordinator.showPendingItems()
    }

    @objc private func revealArchive(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func openRecoveryDirectory() {
        openFolder(coordinator.archiver.recoveryRoot)
    }

    @objc private func retryRecovery() {
        coordinator.recoverOrphanedTempRecordings()
    }

    @objc private func openVaultFromMenu() {
        openFolder(appState.vaultRootURL)
    }

    @objc private func openInboxFromMenu() {
        openFolder(appState.inboxRootURL)
    }

    @objc private func openQuickSaveFromMenu() {
        if let url = appState.quickSaveRootURL {
            openFolder(url)
        }
    }

    @objc private func togglePrivacyModeFromMenu() {
        appState.privacyMode.toggle()
    }

    @objc private func selectIndicatorStyleFromMenu(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String,
           let style = IndicatorStyle(rawValue: raw) {
            appState.indicatorStyle = style
        }
    }

    @objc private func openSettingsFromMenu() {
        SettingsWindowController.shared.show()
    }

    @objc private func quitAppFromMenu() {
        NSApplication.shared.terminate(nil)
    }

    private func openFolder(_ url: URL) {
        guard !appState.isDiagnosticSession else { return }
        do {
            if url.standardizedFileURL != coordinator.archiver.recoveryRoot.standardizedFileURL {
                try AudioFileArchiver.validateDestination(url)
            }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.open(url)
        } catch { appState.statusBannerMessage = error.localizedDescription }
    }

    // MARK: - Reactive Bindings

    private func bindStatusBarUpdates() {
        appState.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newPhase in
                guard let self else { return }
                self.handlePhaseFeedback(from: self.previousPhase, to: newPhase)
                if !newPhase.isRecording {
                    self.levelHistory.reset()
                }
                self.previousPhase = newPhase
                self.refreshStatusItem()
            }
            .store(in: &cancellables)

        appState.onMeterLevels = { [weak self] mic, system in
            guard let self, self.appState.phase.isRecording else { return }
            self.levelHistory.push(mic: mic, system: system,
                                   notify: self.popover.isShown || NotchIslandController.shared.displaysWaveform)
        }
        appState.$isStartingRecording
            .sink { [weak self] starting in
                if starting { self?.hotKeyManager?.singleKeys.endTest() }
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(appState.$isStartingRecording, appState.$hotKeyError,
                                   appState.$captureWarning, appState.$isFinishingRecording)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshStatusItem() }
            .store(in: &cancellables)

        coordinator.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshStatusItem() }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            appState.$hasPendingArchiveWindow,
            appState.$statusBannerMessage,
            appState.$micAuthStatus,
            appState.$systemAudioPermissionStatus
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.refreshStatusItem()
        }
        .store(in: &cancellables)

        Publishers.CombineLatest3(appState.$menuBarIconStyle, appState.$hoverToOpen, appState.$indicatorStyle)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshStatusItem()
            }
            .store(in: &cancellables)

        Publishers.CombineLatest(appState.$privacyMode, appState.$privacyTint)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshStatusItem()
            }
            .store(in: &cancellables)

        appState.$privacyMode
            .removeDuplicates()
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.hoverDwellStart = nil
                if self.popover.isShown { self.popover.performClose(nil) }
                ArchiveSuccessHUDController.shared.dismissImmediately()
                NotchIslandController.shared.hideForPrivacy()
            }
            .store(in: &cancellables)

        appState.$displayedSeconds
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.shouldShowRecordingInStatusBar else { return }
                self.updateStatusTimerTitle()
            }
            .store(in: &cancellables)

        coordinator.discardAuth.$session
            .receive(on: DispatchQueue.main)
            .sink { [weak self] session in
                guard let self,
                      let session,
                      session.surface == .popover,
                      session.stage == .awaitingTouch,
                      session.context != nil else { return }
                self.popoverOpenedByHover = false
                NSRunningApplication.current.activate(options: [.activateAllWindows])
                NSApp.activate(ignoringOtherApps: true)
                self.popover?.contentViewController?.view.window?.makeKeyAndOrderFront(nil)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            appState.$phase,
            appState.$indicatorStyle,
            NotchIslandController.shared.$isAvailable,
            appState.$privacyMode
        )
        .removeDuplicates { lhs, rhs in
            lhs.0 == rhs.0 && lhs.1 == rhs.1 && lhs.2 == rhs.2 && lhs.3 == rhs.3
        }
        .receive(on: DispatchQueue.main)
        .sink { [weak self] phase, style, islandAvailable, privacyMode in
            guard let self else { return }
            if phase.isRecording && !privacyMode {
                let useIsland = (style == .island) && islandAvailable
                if useIsland {
                    self.indicatorController.hide()
                    NotchIslandController.shared.showRecording()
                } else if style != .off {
                    NotchIslandController.shared.hideRecording()
                    self.indicatorController.show()
                } else {
                    NotchIslandController.shared.hideRecording()
                    self.indicatorController.hide()
                }
            } else {
                NotchIslandController.shared.hideRecording()
                self.indicatorController.hide()
            }
        }
        .store(in: &cancellables)
    }

    private func handlePhaseFeedback(from oldPhase: RecordingPhase, to newPhase: RecordingPhase) {
        guard oldPhase != newPhase else { return }
        if newPhase.isRecording {
            hotKeyManager.singleKeys.endTest()
            if appState.privacyMode && popover.isShown { popover.performClose(nil) }
        }
        guard !appState.privacyMode else { return }

        let playSounds = appState.playFeedbackSounds
        switch (oldPhase, newPhase) {
        case (.idle, .recording), (.error, .recording):
            if playSounds { EchoSoundEngine.shared.playStart() }
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        case (.recording, .idle):
            if playSounds { EchoSoundEngine.shared.playStop() }
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        case (_, .error):
            if playSounds { EchoSoundEngine.shared.playError() }
        default:
            break
        }
    }

    private var shouldShowRecordingInStatusBar: Bool {
        appState.phase.isRecording && appState.indicatorStyle == .off && !appState.privacyMode
    }

    private func startStatusBarRecordingAnimationIfNeeded() {
        guard statusBarAnimTimer == nil else { return }
        statusBarAnimStart = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickStatusBarRecordingAnimation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        statusBarAnimTimer = timer
    }

    private func stopStatusBarRecordingAnimation() {
        statusBarAnimTimer?.invalidate()
        statusBarAnimTimer = nil
    }

    private func tickStatusBarRecordingAnimation() {
        guard shouldShowRecordingInStatusBar, let button = statusItem.button else {
            stopStatusBarRecordingAnimation()
            return
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - statusBarAnimStart
        let pulse = CGFloat(0.5 + 0.5 * sin(elapsed * 4.2))
        let dot = MenuBarIconRenderer.recordingDotImage(pulse: pulse, warning: appState.recordingWarning != nil)
        if button.image !== dot { button.image = dot }
    }

    private func updateStatusTimerTitle() {
        guard let button = statusItem.button else { return }
        button.attributedTitle = MenuBarIconRenderer.recordingAttributedTitle(appState.formattedElapsedTime)
        hoverTrackingView.frame = button.bounds
        let tip = appState.hoverToOpen ? nil : (appState.recordingWarning ?? "EchoVault · 录音中")
        if button.toolTip != tip { button.toolTip = tip }
    }

    private func refreshStatusItem() {
        guard let button = statusItem.button else { return }

        if appState.isPrivateRecording {
            stopStatusBarRecordingAnimation()
            statusItem.length = NSStatusItem.variableLength
            button.image = MenuBarIconRenderer.privacyRecordingIcon(
                style: appState.menuBarIconStyle,
                tint: appState.privacyTint
            )
            button.imagePosition = .imageOnly
            button.attributedTitle = NSAttributedString(string: "")
            hoverTrackingView.frame = button.bounds
            button.toolTip = appState.hoverToOpen ? nil : "EchoVault"
        } else if shouldShowRecordingInStatusBar {
            startStatusBarRecordingAnimationIfNeeded()
            statusItem.length = NSStatusItem.variableLength
            let elapsed = ProcessInfo.processInfo.systemUptime - statusBarAnimStart
            let pulse = CGFloat(0.5 + 0.5 * sin(elapsed * 4.2))
            button.image = MenuBarIconRenderer.recordingDotImage(pulse: pulse, warning: appState.recordingWarning != nil)
            button.imagePosition = .imageLeading
            updateStatusTimerTitle()
        } else {
            stopStatusBarRecordingAnimation()
            statusItem.length = NSStatusItem.variableLength
            let badge: NSColor? = appState.phase.isRecording
                ? (appState.captureWarning == nil ? nil : .systemYellow) : currentIdleBadgeColor()
            button.image = MenuBarIconRenderer.idleIcon(style: appState.menuBarIconStyle, badge: badge)
            button.imagePosition = .imageOnly
            button.attributedTitle = NSAttributedString(string: "")
            hoverTrackingView.frame = button.bounds
            if appState.hoverToOpen {
                button.toolTip = nil
            } else if appState.privacyMode {
                button.toolTip = "EchoVault"
            } else {
                button.toolTip = appState.isStartingRecording ? "EchoVault · 正在启动" :
                    (appState.phase.isRecording ? "EchoVault · 录音中" : "EchoVault · 就绪")
            }
        }
    }

    private func currentIdleBadgeColor() -> NSColor? {
        if appState.isStartingRecording || appState.isFinishingRecording { return .systemBlue }
        if appState.hasPendingArchiveWindow || coordinator.pendingItemCount > 0 {
            return .systemOrange
        }
        let isErrorPhase: Bool = {
            if case .error = appState.phase { return true }
            return false
        }()
        if appState.hasPermissionIssue || appState.hotKeyError != nil || coordinator.needsRecovery ||
           isErrorPhase || appState.statusBannerMessage != nil {
            return .systemYellow
        }
        return nil
    }

    #if DEBUG
    private func runRecordingIslandSelfTest() {
        NotchIslandController.shared.resetDebugCounters()
        let savedPlaySounds = appState.playFeedbackSounds
        let savedIndicatorStyle = appState.indicatorStyle
        appState.playFeedbackSounds = false
        appState.indicatorStyle = .island

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.appState.phase = .recording

            // Simulate 1.5s of recording with timer/level updates on main RunLoop
            let start = ProcessInfo.processInfo.systemUptime
            var ticks = 0
            let tickTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else {
                        timer.invalidate()
                        return
                    }
                    ticks += 1
                    self.appState.elapsedSeconds = ProcessInfo.processInfo.systemUptime - start
                    self.appState.micLevel = 0.35
                    self.appState.systemLevel = 0.25

                    if ticks >= 15 {
                        timer.invalidate()
                        let available = NotchIslandController.shared.isAvailable
                        let count = NotchIslandController.shared.debugShowRecordingInvocationCount
                        let mode = NotchIslandController.shared.mode
                        let islandStatusTitleEmpty = self.statusItem.button?.attributedTitle.string.isEmpty == true
                        let islandAnimStopped = self.statusBarAnimTimer == nil
                        let debugPanel = NotchIslandController.shared.debugPanel
                        let overlayActive = !available || NotchIslandController.shared.hasOverlaySpace
                        let panelFullscreenReady = !available || (
                            debugPanel?.isFloatingPanel == true
                            && debugPanel?.level == .screenSaver
                            && debugPanel?.collectionBehavior.contains(.fullScreenAuxiliary) == true
                            && debugPanel?.collectionBehavior.contains(.canJoinAllApplications) == true
                        )
                        let fallbackGeom = NotchGeometry.fallback(
                            frame: NSRect(x: 0, y: 0, width: 1800, height: 1169),
                            notchWidth: 220,
                            notchHeight: 38
                        )
                        let fallbackOK = fallbackGeom?.rect == NSRect(x: 790, y: 1131, width: 220, height: 38)

                        // Switch indicator off mid-recording -> status bar should take over with timer & animation
                        self.appState.indicatorStyle = .off

                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                            guard let self else { return }
                            let offStatusHasTimer = !(self.statusItem.button?.attributedTitle.string.isEmpty ?? true)
                            let offAnimActive = self.statusBarAnimTimer != nil
                            self.appState.phase = .idle

                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                                let finalMode = NotchIslandController.shared.mode
                                let idleAnimStopped = self?.statusBarAnimTimer == nil
                                self?.appState.playFeedbackSounds = savedPlaySounds
                                self?.appState.indicatorStyle = savedIndicatorStyle
                                let ok = (!available || (count == 1 && mode == .recording))
                                    && islandStatusTitleEmpty
                                    && islandAnimStopped
                                    && panelFullscreenReady
                                    && fallbackOK
                                    && offStatusHasTimer
                                    && offAnimActive
                                    && idleAnimStopped
                                    && finalMode == .hidden
                                let msg = "SELF_TEST recording_island: ok=\(ok) isAvailable=\(available) overlayActive=\(overlayActive) showRecordingCalls=\(count) ticks=\(ticks) fullscreenReady=\(panelFullscreenReady) fallbackOK=\(fallbackOK) islandStatusClean=\(islandStatusTitleEmpty) offStatusTimer=\(offStatusHasTimer) offAnim=\(offAnimActive) modeDuring=\(mode) modeAfter=\(finalMode)\n"
                                if let data = msg.data(using: .utf8) {
                                    FileHandle.standardOutput.write(data)
                                }
                                if let outPath = ProcessInfo.processInfo.environment["ECHOVAULT_SELF_TEST_OUT"] {
                                    try? msg.write(toFile: outPath, atomically: true, encoding: .utf8)
                                }
                                exit(ok ? 0 : 1)
                            }
                        }
                    }
                }
            }
            RunLoop.main.add(tickTimer, forMode: .common)
        }
    }

    private func runDiscardAuthSelfTest() {
        appState.isPreviewMode = true
        appState.playFeedbackSounds = false
        appState.requireAuthToDiscard = true

        Task { @MainActor [weak self] in
            guard let self else { exit(1) }
            let auth = self.coordinator.discardAuth
            let bioAvailable = LAContext().canEvaluatePolicy(
                .deviceOwnerAuthenticationWithBiometricsOrCompanion,
                error: nil
            )

            // (a) Notch Island embedded Touch ID probe
            let islandAvailable = NotchIslandController.shared.isAvailable
            var islandLive = true
            var islandKey = true
            var islandMouseReady = true
            var islandCancelled = true
            var islandRestored = true
            if islandAvailable {
                self.appState.phase = .recording
                self.appState.elapsedSeconds = 120
                NotchIslandController.shared.showForPreview(mode: .recording, phase: .expanded)
                try? await Task.sleep(nanoseconds: 400_000_000)

                let authTask = Task { @MainActor in
                    await auth.authenticate(surface: .island, reason: "运行丢弃保护自检")
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let snap = auth.session
                let islandPanel = NotchIslandController.shared.debugPanel
                islandLive = (snap?.surface == .island && snap?.stage == .awaitingTouch && snap?.context != nil)
                islandKey = (islandPanel?.isKeyWindow == true && NSApp.isActive)
                islandMouseReady = (islandPanel?.ignoresMouseEvents == false)
                auth.cancel()
                let outcome = await authTask.value
                try? await Task.sleep(nanoseconds: 150_000_000)
                islandCancelled = (outcome == .cancelled && auth.session == nil)
                islandRestored = (islandPanel?.canBecomeKey == false && islandPanel?.level == .screenSaver)
                self.appState.phase = .idle
                NotchIslandController.shared.hideRecording()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }

            // (b) SaveNamingWindow embedded Touch ID probe
            let sampleResult = ArchiveResult(
                vaultFileURL: URL(fileURLWithPath: "/tmp/echovault_selftest.m4a"),
                inboxFileURL: nil
            )
            let controller = SaveNamingWindowController(
                appState: self.appState,
                discardAuth: auth,
                recordingDate: Date(),
                durationFormatted: "02:00",
                defaultTopic: "自检录音",
                onConfirmSave: { _, _, _, _ in .success(sampleResult) },
                onAuthorizeDiscard: {
                    await auth.authenticate(surface: .saveSheet, reason: "运行丢弃保护自检")
                },
                onDiscard: { .success(()) },
                onDidFinishClose: {}
            )
            controller.show(freezeCountdownAt: 11.0)
            try? await Task.sleep(nanoseconds: 400_000_000)
            controller.debugTriggerDiscard()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let sheetSnap = auth.session
            let sheetLive = (sheetSnap?.surface == .saveSheet && sheetSnap?.stage == .awaitingTouch && sheetSnap?.context != nil)
            let sheetKey = (controller.debugWindow?.isKeyWindow == true && NSApp.isActive)
            auth.cancel()
            try? await Task.sleep(nanoseconds: 300_000_000)
            let sheetIdle = (controller.debugDiscardPhase == .idle && auth.session == nil)
            controller.closeImmediately()

            let islandOK = !islandAvailable || ((!bioAvailable || (islandLive && islandKey && islandMouseReady)) && islandCancelled && islandRestored)
            let sheetOK = (!bioAvailable || (sheetLive && sheetKey)) && sheetIdle
            let ok = islandOK && sheetOK
            let msg = "SELF_TEST discard_auth: ok=\(ok) bioAvailable=\(bioAvailable) island=(available:\(islandAvailable),live:\(islandLive),key:\(islandKey),mouse:\(islandMouseReady),cancelled:\(islandCancelled),restored:\(islandRestored)) sheet=(live:\(sheetLive),key:\(sheetKey),idle:\(sheetIdle))\n"
            if let data = msg.data(using: .utf8) {
                FileHandle.standardOutput.write(data)
            }
            if let outPath = ProcessInfo.processInfo.environment["ECHOVAULT_SELF_TEST_OUT"] {
                try? msg.write(toFile: outPath, atomically: true, encoding: .utf8)
            }
            exit(ok ? 0 : 1)
        }
    }

    private func runPrivacyModeSelfTest() {
        let savedPlaySounds = appState.playFeedbackSounds
        let savedIndicatorStyle = appState.indicatorStyle
        let savedPrivacyMode = appState.privacyMode
        appState.playFeedbackSounds = false
        appState.indicatorStyle = .island
        appState.privacyMode = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.appState.phase = .recording

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.60) { [weak self] in
                guard let self else { return }
                let privacyIslandHidden = (NotchIslandController.shared.mode != .recording)
                let privacyAnimStopped = (self.statusBarAnimTimer == nil)
                let privacyTitleEmpty = (self.statusItem.button?.attributedTitle.string.isEmpty == true)
                let privacyIconTinted = (self.statusItem.button?.image?.isTemplate == false)

                self.appState.privacyMode = false

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.50) { [weak self] in
                    guard let self else { return }
                    let available = NotchIslandController.shared.isAvailable
                    let restoredMode = NotchIslandController.shared.mode
                    let restoredIslandOK = !available || (restoredMode == .recording)

                    self.appState.phase = .idle

                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.50) { [weak self] in
                        guard let self else { return }
                        let idleIconTemplate = (self.statusItem.button?.image?.isTemplate == true)
                        self.appState.playFeedbackSounds = savedPlaySounds
                        self.appState.indicatorStyle = savedIndicatorStyle
                        self.appState.privacyMode = savedPrivacyMode

                        let ok = privacyIslandHidden
                            && privacyAnimStopped
                            && privacyTitleEmpty
                            && privacyIconTinted
                            && restoredIslandOK
                            && idleIconTemplate
                        let msg = "SELF_TEST privacy_mode: ok=\(ok) isAvailable=\(available) islandHidden=\(privacyIslandHidden) animStopped=\(privacyAnimStopped) titleEmpty=\(privacyTitleEmpty) iconTinted=\(privacyIconTinted) restoredIslandOK=\(restoredIslandOK) restoredMode=\(restoredMode) idleTemplate=\(idleIconTemplate)\n"
                        if let data = msg.data(using: .utf8) {
                            FileHandle.standardOutput.write(data)
                        }
                        if let outPath = ProcessInfo.processInfo.environment["ECHOVAULT_SELF_TEST_OUT"] {
                            try? msg.write(toFile: outPath, atomically: true, encoding: .utf8)
                        }
                        exit(ok ? 0 : 1)
                    }
                }
            }
        }
    }
    #endif
}
