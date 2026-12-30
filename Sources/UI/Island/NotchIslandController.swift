import AppKit
import Combine
import CoreGraphics
import SwiftUI

/// Formats a concise archive destination label shared between Notch Island and the fallback Success HUD.
enum ArchiveSuccessDetailFormatter {
    static func detail(for result: ArchiveResult, vaultRoot: URL) -> String {
        let dirComponents = result.vaultFileURL.deletingLastPathComponent().standardizedFileURL.pathComponents
        let rootComponents = vaultRoot.standardizedFileURL.pathComponents

        if dirComponents.starts(with: rootComponents) {
            let relative = Array(dirComponents.dropFirst(rootComponents.count))
            // Strip leading YYYY and YYYY-MM segments when present
            let trimmed = relative.count > 2 ? Array(relative.dropFirst(2)) : relative
            if !trimmed.isEmpty {
                return trimmed.joined(separator: " › ")
            }
        }
        return result.vaultFileURL.lastPathComponent
    }
}

// Adapted from 用量助手 NotchUsage.swift (Apache-2.0)

/// Process-owned SkyLight overlay Space that keeps the Notch HUD live above sliding
/// Desktop / Fullscreen Space snapshots so switching fullscreen pages never flashes or reloads.
/// Gracefully returns `nil` if private SkyLight symbols are unavailable.
private final class NotchOverlaySpace {
    typealias Connection = @convention(c) () -> Int32
    typealias Create = @convention(c) (Int32, Int32, Int32) -> Int32
    typealias Level = @convention(c) (Int32, Int32, Int32) -> Int32
    typealias Show = @convention(c) (Int32, CFArray) -> Void
    typealias Attach = @convention(c) (Int32, Int32, CFArray, Int32) -> Void
    typealias Destroy = @convention(c) (Int32, Int32) -> Void

    private static let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private let connection: Int32
    private let space: Int32
    private let setSpaceLevel: Level
    private let attachWindows: Attach
    private let destroy: Destroy

    @MainActor init?(panel: NSPanel) {
        guard panel.windowNumber > 0,
              let library = Self.library,
              let connectSym = dlsym(library, "SLSMainConnectionID"),
              let createSym = dlsym(library, "SLSSpaceCreate"),
              let levelSym = dlsym(library, "SLSSpaceSetAbsoluteLevel"),
              let showSym = dlsym(library, "SLSShowSpaces"),
              let attachSym = dlsym(library, "SLSSpaceAddWindowsAndRemoveFromSpaces"),
              let releaseSym = dlsym(library, "SLSSpaceDestroy") else { return nil }

        let connect = unsafeBitCast(connectSym, to: Connection.self)
        let create = unsafeBitCast(createSym, to: Create.self)
        let level = unsafeBitCast(levelSym, to: Level.self)
        let show = unsafeBitCast(showSym, to: Show.self)
        let attach = unsafeBitCast(attachSym, to: Attach.self)
        let release = unsafeBitCast(releaseSym, to: Destroy.self)

        let cid = connect()
        let sid = create(cid, 1, 0)
        guard sid > 0 else { return nil }
        guard level(cid, sid, Int32(panel.level.rawValue)) == 0 else {
            release(cid, sid)
            return nil
        }

        self.connection = cid
        self.space = sid
        self.setSpaceLevel = level
        self.attachWindows = attach
        self.destroy = release

        show(cid, [sid] as CFArray)
        attach(cid, sid, [panel.windowNumber] as CFArray, 7)
    }

    @MainActor func setLevel(_ windowLevel: NSWindow.Level) {
        _ = setSpaceLevel(connection, space, Int32(windowLevel.rawValue))
    }

    @MainActor func reattach(panel: NSPanel) {
        guard panel.windowNumber > 0 else { return }
        attachWindows(connection, space, [panel.windowNumber] as CFArray, 7)
    }

    deinit {
        if space > 0 {
            destroy(connection, space)
        }
    }
}

/// Exact hardware camera exclusion rect derived from `NSScreen.auxiliaryTopLeftArea` & `auxiliaryTopRightArea`,
/// with a cached fallback for fullscreen Spaces where macOS temporarily zeroes `safeAreaInsets.top`.
struct NotchGeometry: Equatable {
    let rect: NSRect

    static func detect(frame: NSRect, topInset: CGFloat, left: NSRect?, right: NSRect?) -> Self? {
        guard topInset > 0, let left, let right, right.minX > left.maxX else { return nil }
        return Self(
            rect: NSRect(
                x: left.maxX,
                y: frame.maxY - topInset,
                width: right.minX - left.maxX,
                height: topInset
            )
        )
    }

    static func fallback(frame: NSRect, notchWidth: CGFloat, notchHeight: CGFloat) -> Self? {
        guard notchWidth > 0, notchHeight > 0, frame.width > notchWidth, frame.height > notchHeight else { return nil }
        return Self(
            rect: NSRect(
                x: round(frame.midX - notchWidth / 2.0),
                y: frame.maxY - notchHeight,
                width: notchWidth,
                height: notchHeight
            )
        )
    }
}

private struct CachedNotchSpec: Codable, Equatable {
    let displayID: UInt32
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let screenWidth: CGFloat?
    let screenHeight: CGFloat?
    let notchOffsetX: CGFloat?
}

/// Hover reveals peek wings; clicking expands full controls; dismissing holds closed until pointer leaves.
struct NotchInteraction {
    enum Phase: Equatable {
        case compact
        case peek
        case expanded
    }

    private(set) var phase: Phase = .compact
    static let hoverDelay: TimeInterval = 0.16
    static let leaveDelay: TimeInterval = 0.22

    private var enteredAt: TimeInterval?
    private var leftAt: TimeInterval?
    private var heldClosed = false

    mutating func update(inside: Bool, now: TimeInterval) {
        if !inside { heldClosed = false }
        guard phase != .expanded else { return }
        if inside {
            leftAt = nil
            guard !heldClosed else { return }
            if enteredAt == nil { enteredAt = now }
            if now - (enteredAt ?? now) >= Self.hoverDelay { phase = .peek }
        } else {
            enteredAt = nil
            if leftAt == nil { leftAt = now }
            if now - (leftAt ?? now) >= Self.leaveDelay { phase = .compact }
        }
    }

    mutating func expand() {
        phase = .expanded
    }

    mutating func dismiss() {
        phase = .compact
        enteredAt = nil
        leftAt = nil
        heldClosed = true
    }

    mutating func reset() {
        phase = .compact
        enteredAt = nil
        leftAt = nil
        heldClosed = false
    }
}

enum NotchIslandLayout {
    static let residentWing: CGFloat = 58
    static let wingWidth: CGFloat = 144
    static let combinedWingWidth: CGFloat = wingWidth * 2
    static let callWingWidth: CGFloat = 162
    static let callCombinedWingWidth: CGFloat = callWingWidth * 2
    static let successWingWidth: CGFloat = 150
    static let successCombinedWingWidth: CGFloat = successWingWidth * 2
    static let noticeWing: CGFloat = 72
}

/// Transparent notch HUD panel: non-activating by default, dynamically promoted to a key window
/// only while embedded Touch ID (`LAAuthenticationView`) is actively awaiting a fingerprint.
@MainActor
private final class NotchPanel: NSPanel {
    var allowKey = false
    override var canBecomeKey: Bool { allowKey }
    override var canBecomeMain: Bool { allowKey }
}

/// Ensures clicks on Notch Island buttons execute on the first click even while another fullscreen app is active.
@MainActor
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Manages the MacBook hardware-notch Dynamic Island HUD across recording (compact/peek/expanded),
/// incoming call prompt, and archive success states.
@MainActor
final class NotchIslandController: ObservableObject {
    static let shared = NotchIslandController()

    enum Mode: Equatable {
        case hidden
        case recording
        case callPrompt(appName: String?)
        case success(title: String, detail: String, url: URL)
        case notice(symbol: String, text: String)
    }

    typealias Phase = NotchInteraction.Phase

    @Published private(set) var mode: Mode = .hidden
    @Published private(set) var phase: Phase = .compact
    @Published private(set) var isAvailable: Bool = false
    @Published private(set) var notchSize: NSSize = NSSize(width: 220, height: 38)
    @Published private(set) var callProgress: Double = 1.0
    @Published private(set) var isAuthPinned: Bool = false

    var displaysWaveform: Bool {
        mode == .recording && phase != .compact && !isAuthPinned && panel?.isVisible == true
    }

    var width: CGFloat {
        let w = notchSize.width
        switch mode {
        case .hidden:
            return w
        case .recording:
            switch phase {
            case .compact: return w + 2 * NotchIslandLayout.residentWing
            case .peek: return w + NotchIslandLayout.combinedWingWidth
            case .expanded: return max(418, w + 158)
            }
        case .callPrompt:
            return w + NotchIslandLayout.callCombinedWingWidth
        case .success:
            return w + NotchIslandLayout.successCombinedWingWidth
        case .notice:
            return w + 2 * NotchIslandLayout.noticeWing
        }
    }

    var height: CGFloat {
        let h = notchSize.height
        switch mode {
        case .hidden:
            return h
        case .recording:
            return phase == .expanded ? h + 104 : h
        case .callPrompt:
            return h
        case .success:
            return h
        case .notice:
            return h
        }
    }

    var bottomRadius: CGFloat {
        switch mode {
        case .hidden:
            return 10
        case .recording:
            return phase == .expanded ? 24 : 10
        case .callPrompt:
            return 10
        case .success:
            return 10
        case .notice:
            return 10
        }
    }

    private var panel: NotchPanel?
    private var overlaySpace: NotchOverlaySpace?
    private var geometry: NotchGeometry?
    private var interaction = NotchInteraction()
    private var hoverTimer: Timer?
    private var pointerInside: Bool?

    private weak var appState: AppState?
    private weak var levelHistory: LevelHistory?
    private weak var discardAuth: DiscardAuthService?
    private var authPinCancellable: AnyCancellable?
    private var overlayPreferenceCancellable: AnyCancellable?
    private var onStop: (() -> Void)?
    private var onQuickSave: (() -> Void)?
    private var onDiscard: (() -> Void)?

    private var onCallStart: (() -> Void)?
    private var onCallIgnore: (() -> Void)?

    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var localMonitor: Any?
    private var globalMonitor: Any?

    private var cachedBuiltinNotch: CachedNotchSpec?
    private static let cachedNotchKey = "echovault.cachedBuiltinNotch.v1"
    private static let minValidNotchHeight: CGFloat = 24
    private static let authActiveLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)

    private var callAutoDismissWork: DispatchWorkItem?
    private var callProgressTimer: Timer?
    private var successAutoDismissWork: DispatchWorkItem?
    private var hideOrderOutWork: DispatchWorkItem?

    private var isRecordingRequested = false

    #if DEBUG
    var debugPanel: NSPanel? { panel }
    var hasOverlaySpace: Bool { overlaySpace != nil }
    private(set) var debugShowRecordingInvocationCount = 0

    func resetDebugCounters() {
        debugShowRecordingInvocationCount = 0
    }

    var debugGeometryReport: String {
        let nRect = geometry?.rect ?? .zero
        let pFrame = panel?.frame ?? .zero
        let vRect = visibleRect
        return "notch=(\(Int(nRect.origin.x)), \(Int(nRect.origin.y)), \(Int(nRect.width)), \(Int(nRect.height))) midX=\(Int(nRect.midX)) maxY=\(Int(nRect.maxY)) | panel=(\(Int(pFrame.origin.x)), \(Int(pFrame.origin.y)), \(Int(pFrame.width)), \(Int(pFrame.height))) midX=\(Int(pFrame.midX)) maxY=\(Int(pFrame.maxY)) | visible=(\(Int(vRect.origin.x)), \(Int(vRect.origin.y)), \(Int(vRect.width)), \(Int(vRect.height))) midX=\(Int(vRect.midX)) maxY=\(Int(vRect.maxY))"
    }
    #endif

    private init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.layout()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWake()
            }
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSpaceChange()
            }
        }
    }

    private func handleWake() {
        layout()
        guard mode != .hidden, isAvailable, let panel else { return }
        if !panel.isVisible {
            if panel.allowKey {
                panel.makeKeyAndOrderFront(nil)
            } else {
                panel.orderFrontRegardless()
            }
        }
        if overlaySpace == nil, appState?.disablePrivateAPIs == false {
            overlaySpace = NotchOverlaySpace(panel: panel)
        }
    }

    private func handleSpaceChange() {
        layout()
        guard mode != .hidden, isAvailable else { return }
        if overlaySpace != nil {
            pointerChanged()
            return
        }
        // Fallback path when SkyLight overlay Space is unavailable
        if panel?.allowKey == true {
            panel?.makeKeyAndOrderFront(nil)
        } else {
            panel?.orderFrontRegardless()
        }
    }

    func configure(
        appState: AppState,
        levelHistory: LevelHistory,
        discardAuth: DiscardAuthService,
        onStop: @escaping () -> Void,
        onQuickSave: @escaping () -> Void = {},
        onDiscard: @escaping () -> Void
    ) {
        self.appState = appState
        self.levelHistory = levelHistory
        self.discardAuth = discardAuth
        self.onStop = onStop
        self.onQuickSave = onQuickSave
        self.onDiscard = onDiscard
        if !appState.isDiagnosticSession,
           let data = UserDefaults.standard.data(forKey: Self.cachedNotchKey),
           let decoded = try? JSONDecoder().decode(CachedNotchSpec.self, from: data) {
            cachedBuiltinNotch = decoded
        }
        layout()
        overlayPreferenceCancellable = appState.$disablePrivateAPIs
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] disabled in
                guard let self else { return }
                if disabled {
                    self.overlaySpace = nil
                    if self.mode != .hidden { self.panel?.orderFrontRegardless() }
                } else if self.mode != .hidden, let panel = self.panel {
                    self.overlaySpace = NotchOverlaySpace(panel: panel)
                }
            }

        struct AuthWindowState: Equatable {
            let pinned: Bool
            let awaitingEmbedded: Bool
        }

        authPinCancellable?.cancel()
        authPinCancellable = discardAuth.$session
            .map { session in
                let pinned = (session?.surface == .island)
                let awaiting = pinned && (session?.stage == .awaitingTouch) && (session?.context != nil)
                return AuthWindowState(pinned: pinned, awaitingEmbedded: awaiting)
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.updateAuthWindowState(pinned: state.pinned, awaitingEmbedded: state.awaitingEmbedded)
            }
    }

    private func updateAuthWindowState(pinned: Bool, awaitingEmbedded: Bool) {
        isAuthPinned = pinned
        if pinned && mode == .recording && phase != .expanded {
            expand()
        }

        if awaitingEmbedded {
            ensurePanel()
            layout()
            if let panel {
                panel.allowKey = true
                panel.becomesKeyOnlyIfNeeded = false
                panel.styleMask.remove(.nonactivatingPanel)
                panel.level = Self.authActiveLevel
                setMousePassthrough(false)
                NSRunningApplication.current.activate(options: [.activateAllWindows])
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
                overlaySpace?.setLevel(Self.authActiveLevel)
                overlaySpace?.reattach(panel: panel)
            }
        } else if let panel {
            if panel.isKeyWindow {
                panel.resignKey()
            }
            panel.allowKey = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.styleMask.insert(.nonactivatingPanel)
            panel.level = .screenSaver
            overlaySpace?.setLevel(.screenSaver)
            overlaySpace?.reattach(panel: panel)
            if pinned {
                setMousePassthrough(false)
            } else {
                pointerChanged()
            }
        }
    }

    var prefersIsland: Bool {
        isAvailable && (appState?.indicatorStyle ?? .island) == .island
    }

    var isPrivacyModeActive: Bool {
        appState?.privacyMode ?? false
    }

    var vaultRootURL: URL {
        appState?.vaultRootURL ?? URL(fileURLWithPath: AppState.defaultVaultPath, isDirectory: true)
    }

    // MARK: - Public State Transitions

    func showRecording() {
        #if DEBUG
        debugShowRecordingInvocationCount += 1
        #endif
        isRecordingRequested = true
        layout()
        guard isAvailable else { return }
        guard mode != .recording else { return }
        cancelTransientTimers()
        interaction.reset()
        if phase != .compact {
            phase = .compact
        }
        presentMode(.recording)
    }

    func hideRecording() {
        isRecordingRequested = false
        if mode == .recording {
            transitionToHidden()
        }
    }

    func hideForPrivacy() {
        discardAuth?.cancelEmbedded(on: .island)
        cancelTransientTimers()
        onCallStart = nil
        onCallIgnore = nil
        isRecordingRequested = false
        transitionToHidden()
        panel?.orderOut(nil)
    }

    func presentCallPrompt(
        appName: String?,
        onStart: @escaping () -> Void,
        onIgnore: @escaping () -> Void
    ) {
        guard !isPrivacyModeActive else { return }
        layout()
        guard isAvailable else { return }
        cancelCallTimers()
        successAutoDismissWork?.cancel()
        successAutoDismissWork = nil

        onCallStart = onStart
        onCallIgnore = onIgnore
        callProgress = 1.0
        presentMode(.callPrompt(appName: appName))

        let totalDuration: TimeInterval = 25.0
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let ignoreHandler = self.onCallIgnore
            self.dismissCallPrompt()
            ignoreHandler?()
        }
        callAutoDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + totalDuration, execute: work)
    }

    func dismissCallPrompt() {
        cancelCallTimers()
        onCallStart = nil
        onCallIgnore = nil
        if case .callPrompt = mode {
            restoreAfterTransient()
        }
    }

    func presentSuccess(result: ArchiveResult, vaultRoot: URL) {
        let detail = ArchiveSuccessDetailFormatter.detail(for: result, vaultRoot: vaultRoot)
        presentSuccess(title: "已存储", detail: detail, fileURL: result.vaultFileURL)
    }

    func presentSuccess(title: String = "已存储", detail: String, fileURL: URL) {
        layout()
        guard isAvailable else { return }
        successAutoDismissWork?.cancel()
        presentMode(.success(title: title, detail: detail, url: fileURL))

        let work = DispatchWorkItem { [weak self] in
            self?.restoreAfterTransient()
        }
        successAutoDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    func presentNotice(symbol: String, text: String) {
        guard !isPrivacyModeActive else { return }
        layout()
        guard isAvailable else { return }
        successAutoDismissWork?.cancel()
        presentMode(.notice(symbol: symbol, text: text))

        let work = DispatchWorkItem { [weak self] in
            self?.restoreAfterTransient()
        }
        successAutoDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    // MARK: - Actions invoked from NotchIslandView

    func expand() {
        guard mode == .recording else { return }
        hoverTimer?.invalidate()
        hoverTimer = nil
        interaction.expand()
        if phase != .expanded {
            phase = .expanded
        }
        pointerChanged()
    }

    func dismissToCompact() {
        guard mode == .recording else { return }
        hoverTimer?.invalidate()
        hoverTimer = nil
        pointerInside = nil
        interaction.dismiss()
        if phase != .compact {
            phase = .compact
        }
        setMousePassthrough(true)
    }

    func triggerStopFromIsland() {
        onStop?()
    }

    func triggerQuickSaveFromIsland() {
        onQuickSave?()
    }

    func triggerDiscardFromIsland() {
        onDiscard?()
    }

    func triggerCallStartFromIsland() {
        let handler = onCallStart
        dismissCallPrompt()
        handler?()
    }

    func triggerCallIgnoreFromIsland() {
        let handler = onCallIgnore
        dismissCallPrompt()
        handler?()
    }

    func triggerRevealSuccessFromIsland(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
        successAutoDismissWork?.cancel()
        successAutoDismissWork = nil
        restoreAfterTransient()
    }

    #if DEBUG
    func showForPreview(mode previewMode: Mode, phase previewPhase: Phase = .compact) {
        layout()
        cancelTransientTimers()
        callProgress = 0.72
        interaction.reset()
        if previewPhase == .expanded {
            interaction.expand()
        }
        self.phase = previewPhase
        presentMode(previewMode, installEventMonitors: false)
    }
    #endif

    // MARK: - Layout & Panel Lifecycle

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(num.uint32Value)
        }
        return nil
    }

    private func cacheBuiltinNotchIfNeeded(screen: NSScreen, geometry g: NotchGeometry) {
        guard screen.safeAreaInsets.top >= Self.minValidNotchHeight,
              let id = Self.displayID(for: screen),
              CGDisplayIsBuiltin(id) != 0 else { return }
        let spec = CachedNotchSpec(
            displayID: id,
            notchWidth: g.rect.width,
            notchHeight: g.rect.height,
            screenWidth: screen.frame.width,
            screenHeight: screen.frame.height,
            notchOffsetX: g.rect.minX - screen.frame.minX
        )
        if cachedBuiltinNotch != spec {
            cachedBuiltinNotch = spec
            if appState?.isDiagnosticSession == false, let data = try? JSONEncoder().encode(spec) {
                UserDefaults.standard.set(data, forKey: Self.cachedNotchKey)
            }
        }
    }

    private func resolveNotchScreen() -> (NSScreen, NotchGeometry)? {
        // 1. Prefer live hardware safeAreaInsets + auxiliary areas when topInset reflects the real notch
        for screen in NSScreen.screens {
            guard screen.safeAreaInsets.top >= Self.minValidNotchHeight else { continue }
            if let g = NotchGeometry.detect(
                frame: screen.frame,
                topInset: screen.safeAreaInsets.top,
                left: screen.auxiliaryTopLeftArea,
                right: screen.auxiliaryTopRightArea
            ) {
                cacheBuiltinNotchIfNeeded(screen: screen, geometry: g)
                return (screen, g)
            }
        }

        // 2. Fullscreen Spaces (e.g. "Scale to fit below camera", exclusive fullscreen, or transient
        //    menu bar transitions) can temporarily report safeAreaInsets.top == 0 or < 24 even though
        //    the built-in notched display is still active. Reconstruct bit-for-bit identical geometry from cache.
        if let cached = cachedBuiltinNotch {
            for screen in NSScreen.screens {
                guard let id = Self.displayID(for: screen),
                      CGDisplayIsBuiltin(id) != 0,
                      id == cached.displayID else { continue }
                if cached.screenWidth == screen.frame.width,
                   let offsetX = cached.notchOffsetX {
                    let exactRect = NSRect(
                        x: screen.frame.minX + offsetX,
                        y: screen.frame.maxY - cached.notchHeight,
                        width: cached.notchWidth,
                        height: cached.notchHeight
                    )
                    return (screen, NotchGeometry(rect: exactRect))
                }
                if let g = NotchGeometry.fallback(
                    frame: screen.frame,
                    notchWidth: cached.notchWidth,
                    notchHeight: cached.notchHeight
                ) {
                    return (screen, g)
                }
            }
        }

        return nil
    }

    private func layout() {
        guard let (screen, g) = resolveNotchScreen() else {
            if isAvailable {
                isAvailable = false
            }
            geometry = nil
            removeMonitors()
            panel?.orderOut(nil)
            overlaySpace = nil
            return
        }

        let maxWings = max(
            NotchIslandLayout.combinedWingWidth,
            NotchIslandLayout.callCombinedWingWidth,
            NotchIslandLayout.successCombinedWingWidth
        )
        let canvasW = min(screen.frame.width, max(660, g.rect.width + maxWings + 48))
        let canvasH = g.rect.height + 170
        let frame = NSRect(
            x: g.rect.midX - canvasW / 2.0,
            y: screen.frame.maxY - canvasH,
            width: canvasW,
            height: canvasH
        )

        if isAvailable,
           geometry == g,
           notchSize == g.rect.size,
           let existingPanel = panel,
           existingPanel.isVisible,
           existingPanel.frame == frame {
            return
        }

        if !isAvailable {
            isAvailable = true
        }
        geometry = g
        if notchSize != g.rect.size {
            notchSize = g.rect.size
        }

        if let existingPanel = panel {
            if existingPanel.frame != frame {
                existingPanel.setFrame(frame, display: true)
            }
            if existingPanel.isVisible {
                pointerChanged()
            }
        }
    }

    private func ensurePanel() {
        guard panel == nil, let appState, let levelHistory, let discardAuth else { return }

        let newPanel = NotchPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isFloatingPanel = true
        newPanel.becomesKeyOnlyIfNeeded = true
        newPanel.hidesOnDeactivate = false
        newPanel.animationBehavior = .none
        newPanel.isReleasedWhenClosed = false
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.level = .screenSaver
        newPanel.collectionBehavior = [
            .canJoinAllSpaces,
            .canJoinAllApplications,
            .stationary,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .fullScreenDisallowsTiling
        ]
        newPanel.ignoresMouseEvents = true
        newPanel.appearance = NSAppearance(named: .darkAqua)
        newPanel.acceptsMouseMovedEvents = true

        let host = FirstMouseHostingView(
            rootView: NotchIslandView(
                controller: self,
                appState: appState,
                discardAuth: discardAuth,
                levelHistory: levelHistory
            )
        )
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.autoresizingMask = [.width, .height]
        newPanel.contentView = host

        self.panel = newPanel
    }

    private func presentMode(_ newMode: Mode, installEventMonitors: Bool = true) {
        hideOrderOutWork?.cancel()
        hideOrderOutWork = nil

        ensurePanel()
        layout()
        guard let panel else { return }

        if mode != newMode {
            mode = newMode
        }
        if !panel.isVisible || overlaySpace == nil {
            panel.orderFrontRegardless()
        }
        if overlaySpace == nil, appState?.disablePrivateAPIs == false {
            overlaySpace = NotchOverlaySpace(panel: panel)
        }
        if installEventMonitors {
            installMonitors()
            pointerChanged()
        } else {
            setMousePassthrough(newMode == .hidden)
        }
    }

    private func transitionToHidden() {
        hideOrderOutWork?.cancel()
        hideOrderOutWork = nil

        hoverTimer?.invalidate()
        hoverTimer = nil
        pointerInside = nil
        interaction.reset()
        if phase != .compact {
            phase = .compact
        }
        if mode != .hidden {
            mode = .hidden
        }
        setMousePassthrough(true)

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.mode == .hidden else { return }
            self.removeMonitors()
            self.panel?.orderOut(nil)
            self.overlaySpace = nil
        }
        hideOrderOutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.40, execute: work)
    }

    private func restoreAfterTransient() {
        if isRecordingRequested && isAvailable {
            interaction.reset()
            if phase != .compact {
                phase = .compact
            }
            presentMode(.recording)
        } else {
            transitionToHidden()
        }
    }

    // MARK: - Pointer Tracking & Dynamic Mouse Passthrough

    private var visibleRect: NSRect {
        guard let geometry else { return .zero }
        return NSRect(
            x: geometry.rect.midX - width / 2.0,
            y: geometry.rect.maxY - height,
            width: width,
            height: height
        )
    }

    private func pointerChanged() {
        guard let panel, panel.isVisible, mode != .hidden else { return }
        if isAuthPinned {
            setMousePassthrough(false)
            return
        }
        let location = NSEvent.mouseLocation

        if mode == .recording {
            let hoverRect = phase == .compact ? visibleRect.insetBy(dx: -4, dy: -4) : visibleRect
            let inside = hoverRect.contains(location)
            interaction.update(inside: inside, now: ProcessInfo.processInfo.systemUptime)
            if interaction.phase != phase {
                phase = interaction.phase
            }

            if pointerInside != inside {
                pointerInside = inside
                hoverTimer?.invalidate()
                hoverTimer = nil
                if phase != .expanded {
                    let delay = (inside ? NotchInteraction.hoverDelay : NotchInteraction.leaveDelay) + 0.01
                    let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.hoverTimer = nil
                            self?.pointerChanged()
                        }
                    }
                    RunLoop.main.add(timer, forMode: .common)
                    hoverTimer = timer
                }
            }
        }

        setMousePassthrough(!visibleRect.contains(location))
    }

    private func setMousePassthrough(_ value: Bool) {
        if let panel, panel.ignoresMouseEvents != value {
            panel.ignoresMouseEvents = value
        }
    }

    private func installMonitors() {
        guard localMonitor == nil && globalMonitor == nil else { return }

        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .rightMouseDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged
        ]

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let isMotion = event.type == .mouseMoved || event.type == .leftMouseDragged || event.type == .rightMouseDragged
            MainActor.assumeIsolated {
                guard let self else { return }
                if isMotion {
                    self.pointerChanged()
                } else if self.mode == .recording,
                          self.phase == .expanded,
                          !self.visibleRect.contains(NSEvent.mouseLocation) {
                    if !self.isAuthPinned {
                        self.dismissToCompact()
                    } else if self.discardAuth?.session(for: .island)?.stage == .awaitingTouch {
                        self.discardAuth?.cancelEmbedded(on: .island)
                        self.dismissToCompact()
                    }
                }
            }
            return event
        }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let isMotion = event.type == .mouseMoved || event.type == .leftMouseDragged || event.type == .rightMouseDragged
            MainActor.assumeIsolated {
                guard let self else { return }
                if isMotion {
                    self.pointerChanged()
                } else if self.mode == .recording,
                          self.phase == .expanded,
                          !self.visibleRect.contains(NSEvent.mouseLocation) {
                    if !self.isAuthPinned {
                        self.dismissToCompact()
                    } else if self.discardAuth?.session(for: .island)?.stage == .awaitingTouch {
                        self.discardAuth?.cancelEmbedded(on: .island)
                        self.dismissToCompact()
                    }
                }
            }
        }
    }

    private func removeMonitors() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        pointerInside = nil
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
    }

    private func cancelCallTimers() {
        callAutoDismissWork?.cancel()
        callAutoDismissWork = nil
        callProgressTimer?.invalidate()
        callProgressTimer = nil
    }

    private func cancelTransientTimers() {
        cancelCallTimers()
        successAutoDismissWork?.cancel()
        successAutoDismissWork = nil
    }
}
