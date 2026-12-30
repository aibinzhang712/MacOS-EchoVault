import AppKit
import Combine
import SwiftUI

// MARK: - Keyable Borderless Panel

private final class KeyableBorderlessPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Spotlight-Style Store & Classification Sheet Controller

/// Spotlight + Raycast inspired borderless floating store & classification sheet.
/// Tightly fits content height via `FloatingCardHostView`, anchors at top-center, and hands off
/// to `ArchiveSuccessHUDController` on save.
@MainActor
final class SaveNamingWindowController: NSObject, NSWindowDelegate {
    private var window: NSPanel?
    private var viewModel: SaveNamingViewModel
    private var eventMonitor: Any?
    private let onDidFinishClose: () -> Void
    private var isClosing = false
    private var lastTargetSize: CGSize = .zero

    var onSaveElsewhere: (() async -> Bool)? {
        get { viewModel.onSaveElsewhere }
        set { viewModel.onSaveElsewhere = newValue }
    }

    func configureDraft(initial: RecordingIntent, warning: String?, requiresExplicitSave: Bool,
                        onChange: @escaping (RecordingIntent) throws -> Void) {
        viewModel.configureDraft(initial: initial, warning: warning, requiresExplicitSave: requiresExplicitSave,
                                 onChange: onChange)
    }

    init(
        appState: AppState,
        discardAuth: DiscardAuthService,
        recordingDate: Date,
        durationFormatted: String,
        defaultTopic: String,
        onConfirmSave: @escaping @MainActor (String, String, String, Bool) async -> Result<ArchiveResult, Error>,
        onAuthorizeDiscard: @escaping () async -> DiscardAuthOutcome,
        onDiscard: @escaping () -> Result<Void, Error>,
        onDidFinishClose: @escaping () -> Void
    ) {
        self.onDidFinishClose = onDidFinishClose
        self.viewModel = SaveNamingViewModel(
            appState: appState,
            discardAuth: discardAuth,
            recordingDate: recordingDate,
            durationFormatted: durationFormatted,
            defaultTopic: defaultTopic,
            onConfirmSave: onConfirmSave,
            onAuthorizeDiscard: onAuthorizeDiscard,
            onDiscard: onDiscard
        )
        super.init()

        self.viewModel.onRequestSmoothClose = { [weak self] in
            self?.animateOutAndClose()
        }
        self.viewModel.onRequestHide = { [weak self] in
            self?.hideForLater()
        }
        self.viewModel.onRequestMakeKey = { [weak self] in
            guard let self, let panel = self.window else { return }
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func show(freezeCountdownAt: Double? = nil, hidden: Bool = false) {
        guard !isClosing else { return }
        if hidden {
            // Build the window only after the user requests it, so private recordings never take focus.
            viewModel.pauseCountdownDueToInteraction()
            return
        }
        if window != nil { bringToFront(); return }
        let screenFrame = NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        viewModel.availableHeight = max(280, screenFrame.height - 24)
        let contentView = SaveNamingView(viewModel: viewModel)
        let hostView = FloatingCardHostView(rootView: contentView)
        hostView.layoutSubtreeIfNeeded()
        let fitting = hostView.fittingSize
        let size = (fitting.width >= 100 && fitting.height >= 100)
            ? NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
            : NSSize(width: 520, height: 380)
        lastTargetSize = size

        let targetOrigin = NSPoint(
            x: round(screenFrame.midX - size.width / 2.0),
            y: round(max(screenFrame.minY, min(screenFrame.maxY - size.height, screenFrame.minY + screenFrame.height * 0.58 - size.height / 2.0)))
        )
        let targetFrame = NSRect(origin: targetOrigin, size: size)
        let startFrame = NSRect(
            origin: NSPoint(x: targetOrigin.x, y: targetOrigin.y + 8),
            size: size
        )

        let panel = KeyableBorderlessPanel(
            contentRect: startFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // CRITICAL: Never hide when user switches to WeChat/Feishu/other windows
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.delegate = self

        self.window = panel

        hostView.onFittingSizeChange = { [weak self] newSize in
            self?.resizePanel(to: newSize)
        }
        panel.contentView = hostView
        panel.invalidateShadow()
        panel.alphaValue = 0

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = EchoMotion.presentDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1.0
        }

        if let frozen = freezeCountdownAt {
            viewModel.countdownSeconds = frozen
            viewModel.isCountdownPaused = false
        } else {
            installInteractionMonitor(for: panel)
            viewModel.startCountdown()
        }
    }

    private func resizePanel(to size: CGSize) {
        let target = CGSize(width: ceil(size.width), height: ceil(size.height))
        guard !isClosing,
              let panel = window,
              target.width > 50,
              target.height > 50 else { return }
        guard abs(lastTargetSize.width - target.width) > 0.5
                || abs(lastTargetSize.height - target.height) > 0.5 else { return }
        guard abs(panel.frame.width - target.width) > 0.5
                || abs(panel.frame.height - target.height) > 0.5 else {
            lastTargetSize = target
            return
        }

        lastTargetSize = target
        let current = panel.frame
        let newX = round(current.midX - target.width / 2.0)
        let newY = round(current.midY - target.height / 2.0)
        var targetFrame = NSRect(x: newX, y: newY, width: target.width, height: target.height)
        if let screen = panel.screen?.visibleFrame {
            targetFrame.origin.y = max(screen.minY, min(newY, screen.maxY - target.height))
            targetFrame.origin.x = max(screen.minX, min(newX, screen.maxX - target.width))
        }

        panel.setFrame(targetFrame, display: true)
        panel.invalidateShadow()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let frame = window?.screen?.visibleFrame else { return }
        viewModel.availableHeight = max(280, frame.height - 24)
    }

    func bringToFront() {
        guard !isClosing else { return }
        guard let panel = window else { show(); return }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func hideForLater() {
        viewModel.cancelDiscardAuthentication()
        viewModel.pauseCountdownDueToInteraction()
        window?.orderOut(nil)
    }

    #if DEBUG
    var debugWindow: NSWindow? {
        window
    }

    var debugDiscardPhase: SaveNamingViewModel.DiscardPhase {
        viewModel.discardPhase
    }

    func debugTriggerDiscard() {
        viewModel.discard()
    }

    func debugShowDiscardAuthPreview(stage: DiscardAuthStage) {
        viewModel.pauseCountdownDueToInteraction()
        viewModel.discardPhase = .authenticating
        viewModel.discardAuth.showPreview(surface: .saveSheet, stage: stage)
    }
    #endif

    /// Immediately saves with current selections and closes the panel (e.g. when user starts a new recording).
    @discardableResult
    func commitImmediatelyAndClose() async -> Bool {
        guard await viewModel.commitImmediately() else { return false }
        closeImmediately()
        return true
    }

    func closeImmediately() {
        guard !isClosing else { return }
        isClosing = true
        cleanupMonitors()
        if let panel = window {
            panel.orderOut(nil)
            panel.close()
            self.window = nil
        }
        onDidFinishClose()
    }

    private func animateOutAndClose() {
        guard !isClosing else { return }
        guard let panel = window else {
            closeImmediately()
            return
        }
        isClosing = true
        cleanupMonitors()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = EchoMotion.dismissDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                panel.orderOut(nil)
                panel.close()
                self?.window = nil
                self?.onDidFinishClose()
            }
        })
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isClosing { return true }
        hideForLater()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        cleanupMonitors()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !isClosing,
              let session = viewModel.discardAuth.session(for: .saveSheet),
              session.stage == .awaitingTouch,
              session.context != nil else { return }
        viewModel.cancelDiscardAuthentication()
    }

    private func cleanupMonitors() {
        viewModel.stopCountdown()
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func installInteractionMonitor(for targetWindow: NSWindow) {
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]
        ) { [weak self, weak targetWindow] event in
            if let targetWindow, event.window == targetWindow || event.window == nil {
                Task { @MainActor in
                    self?.viewModel.pauseCountdownDueToInteraction()
                }
            }
            return event
        }
    }
}

// MARK: - ViewModel

@MainActor
final class SaveNamingViewModel: ObservableObject {
    enum DiscardPhase: Equatable {
        case idle
        case authenticating
        case discarding
    }

    let appState: AppState
    let discardAuth: DiscardAuthService
    let recordingDate: Date
    let durationFormatted: String
    let suggestedTopic: String

    @Published var selectedCategory: String {
        didSet {
            if oldValue != selectedCategory { draftChanged() }
        }
    }
    @Published var customerName: String = "" {
        didSet {
            if oldValue != customerName { draftChanged() }
        }
    }
    @Published var topic: String = "" {
        didSet {
            if oldValue != topic { draftChanged() }
        }
    }
    @Published var deliverToInbox: Bool {
        didSet {
            if oldValue != deliverToInbox { draftChanged() }
        }
    }

    @Published var editingCategoryOriginal: String?
    @Published var editingCategoryDraft = ""
    @Published var isAddingCustomCategory = false
    @Published var newCategoryDraft = ""

    @Published var countdownSeconds: Double = 15.0
    @Published var isCountdownPaused = false
    @Published var isConfirmingDiscard = false
    @Published var discardPhase: DiscardPhase = .idle
    @Published var availableHeight: CGFloat = 720
    func formHeight(contentHeight: CGFloat) -> CGFloat {
        min(contentHeight, max(90, availableHeight - 188))
    }
    @Published var archiveErrorMessage: String?
    @Published private(set) var isSaving = false
    @Published private(set) var requiresExplicitSave = false
    @Published private(set) var destinationChanged = false
    @Published private(set) var warning: String?
    @Published private(set) var draftError: String?
    @Published private(set) var previewPath = ""
    var onSaveElsewhere: (() async -> Bool)?
    private var draft: RecordingIntent?
    private var persistDraft: ((RecordingIntent) throws -> Void)?
    private var updatingDraft = false
    private var saveTask: Task<Bool, Never>?
    private var previewTask: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()
    @Published var discardErrorMessage: String?

    var onRequestSmoothClose: (() -> Void)?
    var onRequestHide: (() -> Void)?
    var onRequestMakeKey: (() -> Void)?

    private var timer: Timer?
    private var discardResetTask: Task<Void, Never>?
    private var didComplete = false
    private var discardTaskInFlight = false
    private var discardAttempt: UUID?
    private let onConfirmSave: @MainActor (String, String, String, Bool) async -> Result<ArchiveResult, Error>
    private let onAuthorizeDiscard: () async -> DiscardAuthOutcome
    private let onDiscard: () -> Result<Void, Error>

    private static let subtitleDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "M/d HH:mm"
        return df
    }()

    init(
        appState: AppState,
        discardAuth: DiscardAuthService,
        recordingDate: Date,
        durationFormatted: String,
        defaultTopic: String,
        onConfirmSave: @escaping @MainActor (String, String, String, Bool) async -> Result<ArchiveResult, Error>,
        onAuthorizeDiscard: @escaping () async -> DiscardAuthOutcome,
        onDiscard: @escaping () -> Result<Void, Error>
    ) {
        self.appState = appState
        self.discardAuth = discardAuth
        self.recordingDate = recordingDate
        self.durationFormatted = durationFormatted
        let cleanedDefault = defaultTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        self.suggestedTopic = cleanedDefault.isEmpty ? "日常沟通" : cleanedDefault
        let initialCategory = appState.allCategories.contains(appState.lastSelectedCategory)
            ? appState.lastSelectedCategory
            : (appState.allCategories.first ?? "其他")
        self.selectedCategory = initialCategory
        self.topic = ""
        self.deliverToInbox = appState.deliverToInbox
        self.onConfirmSave = onConfirmSave
        self.onAuthorizeDiscard = onAuthorizeDiscard
        self.onDiscard = onDiscard
        appState.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &subscriptions)
        appState.$deliverToInbox.removeDuplicates().dropFirst().sink { [weak self] enabled in
            if !enabled { self?.deliverToInbox = false }
        }.store(in: &subscriptions)
        appState.$privacyMode.removeDuplicates().dropFirst().sink { [weak self] enabled in
            if enabled { self?.onRequestHide?() }
        }.store(in: &subscriptions)
        Publishers.CombineLatest(appState.$vaultRootPath, appState.$inboxRootPath)
            .dropFirst()
            .sink { [weak self] _, _ in self?.invalidateDestination() }
            .store(in: &subscriptions)
        appState.$preprocessInboxAudio.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.invalidateDestination()
        }.store(in: &subscriptions)
        appState.$inboxPrepScriptPath.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.invalidateDestination()
        }.store(in: &subscriptions)
    }

    func configureDraft(initial: RecordingIntent, warning: String?, requiresExplicitSave: Bool,
                        onChange: @escaping (RecordingIntent) throws -> Void) {
        updatingDraft = true
        draft = initial
        persistDraft = onChange
        self.warning = warning
        self.requiresExplicitSave = requiresExplicitSave || initial.requiresExplicitSave == true
        selectedCategory = initial.category.isEmpty ? selectedCategory : initial.category
        customerName = initial.customer
        topic = initial.topic == suggestedTopic ? "" : initial.topic
        destinationChanged = !matchesCurrentDestination(initial)
        deliverToInbox = initial.deliverToInbox && canDeliver
        updatingDraft = false
        if self.requiresExplicitSave || destinationChanged || warning != nil { pauseCountdownDueToInteraction() }
        if deliverToInbox != initial.deliverToInbox { persistCurrentDraft() }
        refreshPreview()
    }

    private func matchesCurrentDestination(_ intent: RecordingIntent) -> Bool {
        intent.vaultRootURL.standardizedFileURL.path == appState.vaultRootURL.standardizedFileURL.path &&
        intent.inboxRootURL.standardizedFileURL.path == appState.inboxRootURL.standardizedFileURL.path &&
        intent.preprocessInboxAudio == appState.preprocessInboxAudio &&
        (intent.prepScript ?? InboxAudioPreprocessor.defaultScriptURL).standardizedFileURL.path == currentScript.standardizedFileURL.path
    }

    private var currentScript: URL {
        let path = appState.inboxPrepScriptPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? InboxAudioPreprocessor.defaultScriptURL : URL(fileURLWithPath: path)
    }

    var canDeliver: Bool {
        !requiresExplicitSave && !destinationChanged && appState.deliverToInbox && appState.hasInboxDestination
    }

    private func invalidateDestination() {
        guard !isSaving, !didComplete else { return }
        destinationChanged = true
        pauseCountdownDueToInteraction()
        if deliverToInbox { deliverToInbox = false }
        else { persistCurrentDraft() }
    }

    func adoptCurrentDestination() {
        guard !isSaving else { return }
        draft?.vaultRootURL = appState.vaultRootURL
        draft?.inboxRootURL = appState.inboxRootURL
        draft?.preprocessInboxAudio = appState.preprocessInboxAudio
        draft?.prepScript = currentScript
        destinationChanged = false
        deliverToInbox = false
        draftChanged()
    }

    private func draftChanged() {
        guard !updatingDraft, !isSaving, !didComplete else { return }
        pauseCountdownDueToInteraction()
        persistCurrentDraft()
        refreshPreview()
    }

    @discardableResult
    private func persistCurrentDraft() -> Bool {
        guard var next = draft, let persistDraft else { return true }
        next.category = selectedCategory
        next.customer = customerName
        next.topic = effectiveTopic
        next.deliverToInbox = deliverToInbox && canDeliver
        next.requiresExplicitSave = requiresExplicitSave || destinationChanged
        do {
            try persistDraft(next)
            draft = next
            draftError = nil
            return true
        } catch {
            draftError = "未能记录本次选择，请检查磁盘空间并重试。"
            pauseCountdownDueToInteraction()
            return false
        }
    }

    var filenameError: String? {
        do {
            try AudioFileArchiver.validateFilename(category: selectedCategory, customer: customerName, topic: effectiveTopic)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var effectiveTopic: String {
        let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? suggestedTopic : trimmed
    }

    var countdownProgress: Double {
        max(0, min(1, countdownSeconds / 15.0))
    }

    var formattedSubtitle: String {
        "\(Self.subtitleDateFormatter.string(from: recordingDate)) · 时长 \(durationFormatted)"
    }

    var filteredTopicSuggestions: [String] {
        let query = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            return Array(appState.recentTopics.filter { $0 != suggestedTopic }.prefix(6))
        }
        let matching = appState.recentTopics.filter { $0 != query }
        let filtered = matching.filter { $0.localizedCaseInsensitiveContains(query) }
        return Array((filtered.isEmpty ? matching : filtered).prefix(6))
    }

    var filteredCustomerSuggestions: [String] {
        let query = customerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = appState.recentCustomers
        if query.isEmpty {
            return Array(source.prefix(6))
        }
        return Array(
            source
                .filter { $0.localizedCaseInsensitiveContains(query) && $0 != query }
                .prefix(6)
        )
    }

    private var vaultURL: URL { draft?.vaultRootURL ?? appState.vaultRootURL }

    private func refreshPreview() {
        previewTask?.cancel()
        let category = selectedCategory, customer = customerName, name = effectiveTopic
        let date = recordingDate, root = vaultURL
        previewPath = AudioFileArchiver.previewVaultRelativePath(
            category: category, customer: customer, topic: name, date: date)
        guard !appState.isDiagnosticSession, filenameError == nil else { return }
        previewTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            let path = await Task.detached(priority: .utility) {
                AudioFileArchiver.previewVaultRelativePath(
                    category: category, customer: customer, topic: name, date: date, vaultRootURL: root)
            }.value
            guard !Task.isCancelled else { return }
            self?.previewPath = path
        }
    }

    var compactFilePreview: String {
        let parts = relativePath.split(separator: "/").map(String.init)
        let trimmed = parts.count > 2 ? Array(parts.dropFirst(2)) : parts
        return trimmed.joined(separator: " › ")
    }

    private var relativePath: String {
        previewPath.isEmpty ? AudioFileArchiver.previewVaultRelativePath(
            category: selectedCategory, customer: customerName, topic: effectiveTopic, date: recordingDate) : previewPath
    }

    var fullPathPreviewTooltip: String {
        vaultURL.appendingPathComponent(relativePath).path
    }

    func startCountdown() {
        guard timer == nil, !isCountdownPaused, !requiresExplicitSave, !destinationChanged else { return }
        isCountdownPaused = false
        countdownSeconds = 15.0
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isCountdownPaused, !self.didComplete else { return }
                self.countdownSeconds = max(0, self.countdownSeconds - 0.1)
                if self.countdownSeconds <= 0.01 {
                    self.confirmSave(automatic: true)
                }
            }
        }
    }

    func pauseCountdownDueToInteraction() {
        guard !isCountdownPaused else { return }
        isCountdownPaused = true
        timer?.invalidate()
        timer = nil
    }

    func stopCountdown() {
        timer?.invalidate()
        timer = nil
        resetDiscardGuard()
    }

    private func resetDiscardGuard() {
        discardResetTask?.cancel()
        discardResetTask = nil
        isConfirmingDiscard = false
    }

    func beginEditingCategory(_ category: String) {
        pauseCountdownDueToInteraction()
        isAddingCustomCategory = false
        editingCategoryOriginal = category
        editingCategoryDraft = category
    }

    func commitEditingCategory() {
        pauseCountdownDueToInteraction()
        guard let original = editingCategoryOriginal else { return }
        if let renamed = appState.renameCategory(from: original, to: editingCategoryDraft) {
            if selectedCategory == original {
                selectedCategory = renamed
            }
        }
        editingCategoryOriginal = nil
        editingCategoryDraft = ""
        objectWillChange.send()
    }

    func cancelEditingCategory() {
        editingCategoryOriginal = nil
        editingCategoryDraft = ""
    }

    func deleteCategory(_ category: String) {
        pauseCountdownDueToInteraction()
        if editingCategoryOriginal == category {
            cancelEditingCategory()
        }
        appState.removeCustomCategory(category)
        if selectedCategory == category || !appState.allCategories.contains(selectedCategory) {
            selectedCategory = appState.allCategories.first ?? "其他"
        }
        objectWillChange.send()
    }

    func commitNewCustomCategory() {
        pauseCountdownDueToInteraction()
        if let added = appState.addCustomCategory(newCategoryDraft) {
            selectedCategory = added
        }
        newCategoryDraft = ""
        isAddingCustomCategory = false
        objectWillChange.send()
    }

    func removeTopicSuggestion(_ topic: String) {
        pauseCountdownDueToInteraction()
        appState.removeRecentTopic(topic)
    }

    func removeCustomerSuggestion(_ customer: String) {
        pauseCountdownDueToInteraction()
        appState.removeRecentCustomer(customer)
    }

    func commitImmediately() async -> Bool {
        if let saveTask { return await saveTask.value }
        if didComplete { return true }
        guard !requiresExplicitSave, !destinationChanged else { return false }
        cancelDiscardAuthentication()
        guard let task = startSaving(automatic: true, elsewhere: false) else { return false }
        return await task.value
    }

    func confirmSave(automatic: Bool = false, elsewhere: Bool = false) {
        guard !didComplete, discardPhase == .idle, !discardTaskInFlight, saveTask == nil,
              let task = startSaving(automatic: automatic, elsewhere: elsewhere) else { return }
        Task { @MainActor [weak self] in
            if await task.value { self?.onRequestSmoothClose?() }
        }
    }

    // Manual save, countdown, starting a new recording and quitting all join one write.
    private func startSaving(automatic: Bool, elsewhere: Bool) -> Task<Bool, Never>? {
        guard !didComplete, !isSaving, !automatic || !requiresExplicitSave else { return nil }
        stopCountdown()
        isCountdownPaused = true
        archiveErrorMessage = nil
        discardErrorMessage = nil
        if !elsewhere {
            guard !destinationChanged else { return nil }
            if let draft, !matchesCurrentDestination(draft) {
                invalidateDestination()
                return nil
            }
            guard filenameError == nil, persistCurrentDraft() else { return nil }
        }
        let category = selectedCategory, customer = customerName, name = effectiveTopic
        let deliver = deliverToInbox && canDeliver
        isSaving = true
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            defer {
                self.isSaving = false
                self.saveTask = nil
            }
            if elsewhere {
                guard let export = self.onSaveElsewhere else { return false }
                let exported = await export()
                if !exported { self.archiveErrorMessage = self.appState.statusBannerMessage }
                self.didComplete = exported
                return exported
            }
            let result = await self.onConfirmSave(category, customer, name, deliver)
            switch result {
            case .success(let archived):
                self.didComplete = true
                guard !self.appState.isDiagnosticSession, !self.appState.privacyMode else { return true }
                if self.requiresExplicitSave {
                    ArchiveSuccessHUDController.shared.show(title: "已在本机保留", detail: archived.vaultFileURL.lastPathComponent,
                                                            fileURL: archived.vaultFileURL)
                } else {
                    ArchiveSuccessHUDController.shared.show(result: archived)
                }
                return true
            case .failure(let error):
                self.archiveErrorMessage = error.localizedDescription
                return false
            }
        }
        saveTask = task
        return task
    }

    func cancelDiscardAuthentication() {
        guard discardTaskInFlight || discardPhase != .idle else { return }
        discardAttempt = nil
        if discardAuth.session(for: .saveSheet) != nil { discardAuth.cancel() }
        discardPhase = .idle
    }

    func discard() {
        guard !didComplete, !isSaving, discardPhase == .idle, !discardTaskInFlight else { return }
        pauseCountdownDueToInteraction()
        discardErrorMessage = nil

        if appState.requireAuthToDiscard {
            resetDiscardGuard()
            discardTaskInFlight = true
            let attempt = UUID()
            discardAttempt = attempt
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.discardTaskInFlight = false; self.discardAttempt = nil }
                guard self.discardAttempt == attempt, !self.didComplete, !self.isSaving else { return }
                self.onRequestMakeKey?()
                self.discardPhase = .authenticating
                let outcome = await self.onAuthorizeDiscard()
                if self.discardAttempt != attempt || self.didComplete || self.isSaving {
                    self.discardPhase = .idle
                    return
                }
                switch outcome {
                case .authenticated:
                    self.performDiscard()
                case .cancelled:
                    self.discardPhase = .idle
                case .failed(let message):
                    self.discardPhase = .idle
                    self.discardErrorMessage = message
                }
            }
            return
        }

        if !isConfirmingDiscard {
            isConfirmingDiscard = true
            discardResetTask?.cancel()
            discardResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled {
                    self?.isConfirmingDiscard = false
                }
            }
            return
        }
        resetDiscardGuard()
        performDiscard()
    }

    private func performDiscard() {
        guard !didComplete, !isSaving else { return }
        discardPhase = .discarding
        switch onDiscard() {
        case .success:
            didComplete = true
            stopCountdown()
            onRequestSmoothClose?()
        case .failure(let error):
            discardPhase = .idle
            discardErrorMessage = "丢弃失败，录音已保留：\(error.localizedDescription)"
        }
    }
}

// MARK: - Spotlight-Style Store Sheet View

private struct SaveNamingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var viewModel: SaveNamingViewModel
    @FocusState private var focusedField: FocusTarget?
    @State private var contentHeight: CGFloat = 290

    private var isDiscardingOrAuthenticating: Bool {
        viewModel.discardPhase != .idle
    }

    private enum FocusTarget {
        case editingCategory
        case newCategory
        case topic
        case customer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            Divider()
                .padding(.horizontal, EchoSpace.xl)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    notices
                    formSection
                }
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    ceil(proxy.size.height)
                } action: { height in
                    if height > 0 { contentHeight = height }
                }
            }
            .frame(height: viewModel.formHeight(contentHeight: contentHeight))
            .scrollBounceBehavior(.basedOnSize)
            .disabled(isDiscardingOrAuthenticating || viewModel.isSaving)
            .opacity(isDiscardingOrAuthenticating || viewModel.isSaving ? 0.68 : 1.0)

            Divider()

            actionBar
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .echoFloatingSurface(cornerRadius: EchoRadius.window)
        .animation(EchoMotion.resolve(EchoMotion.authMorph, reduceMotion: reduceMotion), value: viewModel.discardPhase)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                focusedField = .topic
            }
        }
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: EchoSpace.s) {
            if let warning = viewModel.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(EchoFont.callout)
                    .foregroundStyle(EchoPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, EchoSpace.m)
            }
            if viewModel.destinationChanged {
                EchoBanner(kind: .warning, title: "存储设置已更改。本次投递已关闭。",
                           action: EchoBannerAction(title: "采用新设置") { viewModel.adoptCurrentDestination() })
                    .help(viewModel.appState.vaultRootPath)
            }
            if let error = viewModel.draftError ?? viewModel.filenameError ?? viewModel.archiveErrorMessage ?? viewModel.discardErrorMessage {
                EchoBanner(kind: .error, title: error).help(error)
            }
        }
        .padding(.horizontal, EchoSpace.xl)
    }

    // MARK: - 1. Header Section

    private var headerSection: some View {
        HStack(alignment: .center, spacing: EchoSpace.m) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text("存储录音")
                    .font(EchoFont.title)
                    .foregroundStyle(.primary)

                Text(viewModel.formattedSubtitle)
                    .font(EchoFont.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: EchoSpace.s)

            countdownPill
        }
        .padding(.horizontal, EchoSpace.xl)
        .padding(.top, EchoSpace.xl)
        .padding(.bottom, EchoSpace.l)
    }

    @ViewBuilder
    private var countdownPill: some View {
        if viewModel.isSaving {
            ProgressView("正在存储…").controlSize(.small)
        } else if viewModel.isCountdownPaused {
            HStack(spacing: 5) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 11))
                    .symbolRenderingMode(.hierarchical)
                Text("已暂停自动存储")
                    .font(EchoFont.callout)
            }
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule(style: .continuous).fill(.fill.quaternary))
        } else {
            HStack(spacing: 6) {
                ZStack {
                    Circle()
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: viewModel.countdownProgress)
                        .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.1), value: viewModel.countdownProgress)
                }
                .frame(width: 12, height: 12)

                Text("\(Int(ceil(viewModel.countdownSeconds))) 秒后自动存储")
                    .font(EchoFont.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule(style: .continuous).fill(.fill.quaternary))
            .help("任意操作即暂停自动存储")
        }
    }

    // MARK: - 2. Form Section (Title, Categories, Customer & Location)

    private var formSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Row 1: Title / Topic (auto-focused empty input with suggested placeholder)
            HStack(alignment: .firstTextBaseline, spacing: EchoSpace.m) {
                formLabel("标题")

                VStack(alignment: .leading, spacing: 8) {
                    TextField(viewModel.suggestedTopic, text: $viewModel.topic)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                        .font(.system(size: 14))
                        .focused($focusedField, equals: .topic)
                        .onSubmit { viewModel.confirmSave() }

                    if !viewModel.filteredTopicSuggestions.isEmpty {
                        recentSuggestionStrip(
                            items: viewModel.filteredTopicSuggestions,
                            onSelect: {
                                viewModel.topic = $0
                                focusedField = .topic
                            },
                            onRemove: { viewModel.removeTopicSuggestion($0) }
                        )
                    }
                }
            }

            // Row 2: Categories
            HStack(alignment: .firstTextBaseline, spacing: EchoSpace.m) {
                formLabel("分类")

                categoryFlow
                    .alignmentGuide(.firstTextBaseline) { _ in 17 }
            }

            // Row 3: Customer (Optional + recent history)
            HStack(alignment: .firstTextBaseline, spacing: EchoSpace.m) {
                formLabel("客户")

                VStack(alignment: .leading, spacing: 8) {
                    TextField("可选，填写后按客户建子文件夹", text: $viewModel.customerName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                        .font(.system(size: 14))
                        .focused($focusedField, equals: .customer)
                        .onSubmit { viewModel.confirmSave() }

                    if !viewModel.filteredCustomerSuggestions.isEmpty {
                        recentSuggestionStrip(
                            items: viewModel.filteredCustomerSuggestions,
                            onSelect: {
                                viewModel.customerName = $0
                                focusedField = .customer
                            },
                            onRemove: { viewModel.removeCustomerSuggestion($0) }
                        )
                    }
                }
            }

            // Row 4: Save Location & Inbox Delivery
            HStack(alignment: .firstTextBaseline, spacing: EchoSpace.m) {
                formLabel("位置")

                HStack(spacing: EchoSpace.s) {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.secondary)

                        Text(viewModel.compactFilePreview)
                            .font(EchoFont.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .help(viewModel.fullPathPreviewTooltip)

                    Spacer(minLength: EchoSpace.s)

                    Toggle("投递收件箱", isOn: $viewModel.deliverToInbox)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(EchoFont.callout)
                        .disabled(!viewModel.canDeliver)
                        .help(viewModel.canDeliver ? "仅本条录音 · \(viewModel.appState.inboxRootPath)" :
                                (viewModel.requiresExplicitSave ? "仅允许本地存储" : "请先在存储设置中确认收件箱目录并启用投递"))
                }
            }
            if viewModel.deliverToInbox {
                Text(viewModel.appState.preprocessInboxAudio
                     ? "收件箱仅接收单声道预处理副本，分角色转写请使用左右分轨原件。"
                     : "本次会将原始音频副本投递至所选收件箱。")
                    .font(EchoFont.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, EchoSpace.xl)
        .padding(.vertical, EchoSpace.xl)
    }

    private func formLabel(_ title: String) -> some View {
        Text(title)
            .font(EchoFont.body)
            .foregroundStyle(.secondary)
            .frame(width: 44, alignment: .trailing)
    }

    private func recentSuggestionStrip(
        items: [String],
        onSelect: @escaping (String) -> Void,
        onRemove: @escaping (String) -> Void
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    Image(systemName: "clock")
                        .font(.system(size: 11))
                    Text("最近")
                        .font(EchoFont.caption)
                }
                .foregroundStyle(.tertiary)

                ForEach(items, id: \.self) { suggestion in
                    Button {
                        onSelect(suggestion)
                    } label: {
                        SuggestionChip(title: suggestion)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("移除该历史记录", role: .destructive) {
                            onRemove(suggestion)
                        }
                    }
                }
            }
        }
    }

    private var categoryFlow: some View {
        FlowTagLayout(spacing: 6) {
            ForEach(Array(viewModel.appState.allCategories.enumerated()), id: \.element) { index, category in
                if viewModel.editingCategoryOriginal == category {
                    HStack(spacing: EchoSpace.xs) {
                        TextField("分类名", text: $viewModel.editingCategoryDraft)
                            .textFieldStyle(.plain)
                            .font(EchoFont.callout)
                            .frame(width: 74)
                            .focused($focusedField, equals: .editingCategory)
                            .onSubmit { viewModel.commitEditingCategory() }

                        Button {
                            viewModel.commitEditingCategory()
                        } label: {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("确认重命名分类")

                        Button {
                            viewModel.cancelEditingCategory()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("取消重命名分类")
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule(style: .continuous).fill(.fill.quaternary))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1.0)
                    )
                } else {
                    Button {
                        viewModel.selectedCategory = category
                    } label: {
                        EchoChip(
                            title: category,
                            isSelected: viewModel.selectedCategory == category
                        )
                    }
                    .buttonStyle(.plain)
                    .modifier(OptionalCommandDigitShortcut(digit: index < 9 ? index + 1 : nil))
                    .help(index < 9 ? "⌘\(index + 1) · 右键重命名或删除" : "右键重命名或删除")
                    .contextMenu {
                        Button("重命名") {
                            viewModel.beginEditingCategory(category)
                            focusedField = .editingCategory
                        }
                        Button("删除", role: .destructive) {
                            viewModel.deleteCategory(category)
                        }
                    }
                }
            }

            if viewModel.isAddingCustomCategory {
                HStack(spacing: EchoSpace.xs) {
                    TextField("新分类名", text: $viewModel.newCategoryDraft)
                        .textFieldStyle(.plain)
                        .font(EchoFont.callout)
                        .frame(width: 72)
                        .focused($focusedField, equals: .newCategory)
                        .onSubmit { viewModel.commitNewCustomCategory() }

                    Button {
                        viewModel.commitNewCustomCategory()
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("确认新建分类")
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Capsule(style: .continuous).fill(.fill.quaternary))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1.0)
                )
            } else {
                AddCategoryButton {
                    viewModel.pauseCountdownDueToInteraction()
                    viewModel.cancelEditingCategory()
                    viewModel.isAddingCustomCategory = true
                    focusedField = .newCategory
                }
            }
        }
    }

    // MARK: - 3. Action Bar

    private var actionBar: some View {
        Group {
            if isDiscardingOrAuthenticating {
                DiscardAuthPrompt(
                    auth: viewModel.discardAuth,
                    surface: .saveSheet,
                    layout: .bar,
                    onDark: false,
                    verb: "永久丢弃",
                    awaitingDetail: "「\(viewModel.effectiveTopic)」· 时长 \(viewModel.durationFormatted) 将被永久删除，无法恢复",
                    showsRecordingDot: false,
                    stageOverride: viewModel.discardPhase == .discarding ? .succeeded : nil
                )
                .transition(.asymmetric(
                    insertion: .offset(y: 6).combined(with: .opacity),
                    removal: .opacity
                ))
            } else {
                HStack(spacing: EchoSpace.s) {
                    if !viewModel.appState.requireAuthToDiscard && viewModel.isConfirmingDiscard {
                        Button("确认丢弃") {
                            viewModel.discard()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(EchoPalette.record)
                        .controlSize(.large)
                    } else if viewModel.appState.requireAuthToDiscard {
                        Button(role: .destructive) {
                            viewModel.discard()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "touchid")
                                    .font(.system(size: 13, weight: .medium))
                                Text("丢弃")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(viewModel.discardAuth.isAuthenticating)
                        .help("丢弃本次录音（需验证触控 ID）")
                    } else {
                        Button("丢弃", role: .destructive) {
                            viewModel.discard()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(viewModel.discardAuth.isAuthenticating)
                    }

                    Spacer()

                    if viewModel.onSaveElsewhere != nil {
                        Button("另选目录…") { viewModel.confirmSave(elsewhere: true) }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .help("仅保存到选定的目录，不投递到收件箱")
                    }

                    Button("稍后处理") {
                        viewModel.onRequestHide?()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                    .help("Esc")

                    Button(viewModel.requiresExplicitSave ? "分类存储" : "存储") {
                        viewModel.confirmSave()
                    }
                    .disabled(viewModel.destinationChanged || viewModel.filenameError != nil)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .help("↩")
                }
                .disabled(viewModel.isSaving)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, EchoSpace.xl)
        .padding(.vertical, 14)
        .frame(minHeight: 72)
        .background(isDiscardingOrAuthenticating ? Color.primary.opacity(0.055) : Color.primary.opacity(0.03))
    }
}

private struct AddCategoryButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(
                    Circle()
                        .fill(isHovered ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.fill.quaternary))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("新建分类")
        .help("新建分类")
    }
}

// MARK: - Helpers

private struct OptionalCommandDigitShortcut: ViewModifier {
    let digit: Int?

    func body(content: Content) -> some View {
        if let digit, digit >= 1, digit <= 9 {
            content.keyboardShortcut(KeyEquivalent(Character("\(digit)")), modifiers: .command)
        } else {
            content
        }
    }
}

private struct FlowTagLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 380
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let fit = subview.sizeThatFits(.unspecified)
            let size = CGSize(width: min(maxWidth, fit.width), height: fit.height)
            if x + size.width > maxWidth && x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let fit = subview.sizeThatFits(.unspecified)
            let size = CGSize(width: min(bounds.width, fit.width), height: fit.height)
            if x + size.width > bounds.maxX && x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
