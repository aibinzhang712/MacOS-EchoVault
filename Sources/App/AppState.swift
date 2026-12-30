import AppKit
import AVFoundation
import Foundation
import ServiceManagement
import SwiftUI

enum IndicatorStyle: String, CaseIterable, Identifiable {
    case island
    case pill
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .island: return "灵动岛"
        case .pill: return "悬浮胶囊"
        case .off: return "关闭"
        }
    }
}

struct RecentRecording: Codable, Identifiable, Equatable {
    let id: UUID
    let path: String
    let topic: String
    let category: String
    let customer: String
    let durationText: String
    let date: Date
}

enum RecordingPhase: Equatable {
    case idle
    case recording
    case error(String)

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

/// Global observable state persisted in `UserDefaults`, driving the Menu Bar, HUD, and Save Naming Window.
@MainActor
final class AppState: ObservableObject {
    static let defaultVaultPath = URL.documentsDirectory.appendingPathComponent("MeetingAudioArchive", isDirectory: true).path
    static let legacyInboxPath = URL.documentsDirectory.appendingPathComponent("EchoVault Inbox", isDirectory: true).path
    // A nil preference store keeps diagnostic sessions completely in memory.
    private let preferences: UserDefaults?
    let isDiagnosticSession: Bool
    static let defaultCategories = RecordingCatalogStore.defaultCategories
    private let catalogStore: RecordingCatalogStore?
    private let catalogQueue = DispatchQueue(label: "com.aibinzhang.EchoVault.catalogSync", qos: .userInitiated)
    private var catalogObserver: NSObjectProtocol?
    private var catalogIdentity: RecordingFileIdentity?
    private var mergingCatalog = false

    private enum Keys {
        static let outputSpec = "echovault.outputSpec.v2"
        static let deliverToInbox = "echovault.deliverToInbox"
        static let preprocessInboxAudio = "echovault.preprocessInboxAudio"
        static let inboxPrepScriptPath = "echovault.inboxPrepScriptPath"
        static let disablePrivateAPIs = "echovault.disablePrivateAPIs"
        static let autoDetectCall = "echovault.autoDetectCall"
        static let legacyShowFloatingIndicator = "echovault.showFloatingIndicator"
        static let indicatorStyle = "echovault.indicatorStyle"
        static let privacyMode = "echovault.privacyMode"
        static let privacyTint = "echovault.privacyTint"
        static let menuBarIconStyle = "echovault.menuBarIconStyle"
        static let hoverToOpen = "echovault.hoverToOpen"
        static let hoverOpenDelay = "echovault.hoverOpenDelay"
        static let playFeedbackSounds = "echovault.playFeedbackSounds"
        static let smartVoiceAGC = "echovault.smartVoiceAGC"
        static let keepBluetoothStereo = "echovault.keepBluetoothStereo"
        static let requireAuthToDiscard = "echovault.requireAuthToDiscard"
        static let vaultRootPath = "echovault.vaultRootPath"
        static let inboxRootPath = "echovault.inboxRootPath"
        static let quickSaveRootPath = "echovault.quickSaveRootPath"
        static let customCategories = "echovault.customCategories"
        static let categoriesV2 = "echovault.categories.v2"
        static let lastSelectedCategory = "echovault.lastSelectedCategory"
        static let recentCustomers = "echovault.recentCustomers"
        static let recentTopics = "echovault.recentTopics"
        static let recentRecordingsV1 = "echovault.recentRecordings.v1"
        static let lastSavedVaultPath = "echovault.lastSavedVaultPath"
        static let catalogCustomerDate = "echovault.catalogCustomerDate"
        static let catalogCategories = "echovault.catalogCategories"
        static let hotKeyDisplay = "echovault.hotkey.display"
    }

    // MARK: - Live Session State
    @Published var phase: RecordingPhase = .idle
    @Published var isStartingRecording = false
    @Published var captureWarning: String?
    @Published var hotKeyError: String?
    @Published private(set) var displayedSeconds = 0
    var elapsedSeconds: TimeInterval = 0 {
        didSet {
            let second = max(0, Int(elapsedSeconds))
            if second != displayedSeconds { displayedSeconds = second }
        }
    }
    var micLevel: Float = 0
    var systemLevel: Float = 0
    var onMeterLevels: ((Float, Float) -> Void)?
    var recordingWarning: String? {
        captureWarning ?? (isSilenceWarning ? "30 秒未检测到声音，请检查麦克风和系统音频" : nil)
    }
    @Published var currentRoute: AudioRouteInfo = AudioRouteInfo(
        inputDeviceID: 0,
        outputDeviceID: 0,
        inputName: "检测中…",
        outputName: "检测中…",
        inputKind: .builtInMic,
        outputKind: .builtInSpeaker,
        inputSampleRate: 48_000,
        outputSampleRate: 48_000,
        inputChannelCount: 1,
        outputChannelCount: 2
    )

    @Published var statusBannerMessage: String?
    @Published var routeToastMessage: String?
    @Published var isFinishingRecording = false
    @Published var hasPendingArchiveWindow: Bool = false
    @Published var lastSavedVaultURL: URL? {
        didSet { preferences?.set(lastSavedVaultURL?.path, forKey: Keys.lastSavedVaultPath) }
    }
    @Published var lastSavedInboxURL: URL?
    @Published var activeInboxPreprocessCount: Int = 0
    @Published private(set) var isSilenceWarning = false
    private var lastAudibleElapsed: TimeInterval = 0

    // MARK: - Permissions
    @Published var micAuthStatus: AVAuthorizationStatus = .notDetermined
    @Published var systemAudioPermissionStatus: AudioCapturePermissionStatus = .unknown

    private var activeObserver: NSObjectProtocol?

    var micPermissionGranted: Bool {
        micAuthStatus == .authorized
    }

    var isMicDenied: Bool {
        micAuthStatus == .denied || micAuthStatus == .restricted
    }

    var isSystemAudioDenied: Bool {
        systemAudioPermissionStatus == .denied
    }

    var hasPermissionIssue: Bool {
        isMicDenied || isSystemAudioDenied
    }

    var needsPermissionOnboarding: Bool {
        micAuthStatus == .notDetermined
    }

    // MARK: - Persisted Preferences
    @Published var disablePrivateAPIs: Bool {
        didSet {
            preferences?.set(disablePrivateAPIs, forKey: Keys.disablePrivateAPIs)
            refreshPermissions()
        }
    }

    @Published var outputSpec: OutputSpec {
        didSet { preferences?.set(outputSpec.rawValue, forKey: Keys.outputSpec) }
    }

    @Published var deliverToInbox: Bool {
        didSet { preferences?.set(deliverToInbox, forKey: Keys.deliverToInbox) }
    }

    @Published var preprocessInboxAudio: Bool {
        didSet { preferences?.set(preprocessInboxAudio, forKey: Keys.preprocessInboxAudio) }
    }

    @Published var inboxPrepScriptPath: String {
        didSet { preferences?.set(inboxPrepScriptPath, forKey: Keys.inboxPrepScriptPath) }
    }

    @Published var autoDetectCall: Bool {
        didSet { preferences?.set(autoDetectCall, forKey: Keys.autoDetectCall) }
    }

    @Published var indicatorStyle: IndicatorStyle {
        didSet { preferences?.set(indicatorStyle.rawValue, forKey: Keys.indicatorStyle) }
    }

    @Published var privacyMode: Bool {
        didSet { preferences?.set(privacyMode, forKey: Keys.privacyMode) }
    }

    @Published var privacyTint: PrivacyTint {
        didSet { preferences?.set(privacyTint.rawValue, forKey: Keys.privacyTint) }
    }

    var isPrivateRecording: Bool {
        privacyMode && phase.isRecording
    }

    @Published var hotKeyDisplay: String {
        didSet { preferences?.set(hotKeyDisplay, forKey: Keys.hotKeyDisplay) }
    }

    @Published private(set) var recentRecordings: [RecentRecording] = []

    @Published var menuBarIconStyle: MenuBarIconStyle {
        didSet { preferences?.set(menuBarIconStyle.rawValue, forKey: Keys.menuBarIconStyle) }
    }

    @Published var hoverToOpen: Bool {
        didSet { preferences?.set(hoverToOpen, forKey: Keys.hoverToOpen) }
    }

    @Published var hoverOpenDelay: Double {
        didSet { preferences?.set(hoverOpenDelay, forKey: Keys.hoverOpenDelay) }
    }

    @Published var playFeedbackSounds: Bool {
        didSet { preferences?.set(playFeedbackSounds, forKey: Keys.playFeedbackSounds) }
    }

    @Published var smartVoiceAGC: Bool {
        didSet { preferences?.set(smartVoiceAGC, forKey: Keys.smartVoiceAGC) }
    }

    @Published var keepBluetoothStereo: Bool {
        didSet { preferences?.set(keepBluetoothStereo, forKey: Keys.keepBluetoothStereo) }
    }

    @Published var requireAuthToDiscard: Bool {
        didSet {
            #if DEBUG
            if isPreviewMode { return }
            #endif
            preferences?.set(requireAuthToDiscard, forKey: Keys.requireAuthToDiscard)
        }
    }

    @Published var vaultRootPath: String {
        didSet {
            preferences?.set(vaultRootPath, forKey: Keys.vaultRootPath)
            if vaultRootPath != oldValue { publishCatalogConfiguration() }
        }
    }

    @Published var inboxRootPath: String {
        didSet { preferences?.set(inboxRootPath, forKey: Keys.inboxRootPath) }
    }

    @Published var quickSaveRootPath: String {
        didSet { preferences?.set(quickSaveRootPath, forKey: Keys.quickSaveRootPath) }
    }

    @Published var categories: [String] {
        didSet {
            preferences?.set(categories, forKey: Keys.categoriesV2)
            if !mergingCatalog && categories != oldValue { publishCatalogConfiguration(previous: oldValue) }
        }
    }

    @Published var lastSelectedCategory: String {
        didSet { preferences?.set(lastSelectedCategory, forKey: Keys.lastSelectedCategory) }
    }

    @Published var recentCustomers: [String] {
        didSet {
            #if DEBUG
            if isPreviewMode { return }
            #endif
            preferences?.set(recentCustomers, forKey: Keys.recentCustomers)
        }
    }

    @Published var recentTopics: [String] {
        didSet {
            #if DEBUG
            if isPreviewMode { return }
            #endif
            preferences?.set(recentTopics, forKey: Keys.recentTopics)
        }
    }

    @Published var launchAtLogin: Bool = false

    var allCategories: [String] {
        categories
    }

    var vaultRootURL: URL {
        URL(fileURLWithPath: vaultRootPath, isDirectory: true)
    }

    var hasInboxDestination: Bool { !inboxRootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var inboxRootURL: URL {
        // Do not let an empty URL become the process working directory.
        if !hasInboxDestination { return URL.documentsDirectory.appendingPathComponent("EchoVault Inbox", isDirectory: true) }
        return URL(fileURLWithPath: inboxRootPath, isDirectory: true)
    }

    var quickSaveRootURL: URL? {
        let trimmed = quickSaveRootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    var quickSaveFolderName: String? {
        guard let name = quickSaveRootURL?.lastPathComponent, !name.isEmpty else { return nil }
        return name
    }

    #if ECHOVAULT_UI_TEST
    static var testPreferences: UserDefaults?
    #endif

    private static func defaultPreferences(isDiagnosticSession: Bool) -> UserDefaults? {
        #if ECHOVAULT_UI_TEST
        return Self.testPreferences
        #else
        let ud: UserDefaults? = isDiagnosticSession ? nil : .standard
        return ud
        #endif
    }

    init(isDiagnosticSession: Bool = false, preferences: UserDefaults? = nil,
         catalogStore: RecordingCatalogStore = RecordingCatalogStore()) {
        self.isDiagnosticSession = isDiagnosticSession
        let ud = preferences ?? Self.defaultPreferences(isDiagnosticSession: isDiagnosticSession)
        self.preferences = ud
        self.catalogStore = isDiagnosticSession || ud == nil ? nil : catalogStore
        let upgrading = ud?.object(forKey: Keys.categoriesV2) != nil || ud?.object(forKey: Keys.inboxRootPath) != nil
        let inboxPath = ud?.string(forKey: Keys.inboxRootPath) ?? (upgrading ? Self.legacyInboxPath : "")
        if !upgrading {
            // Persist the unconfigured state before seeding categories to distinguish future launches.
            ud?.set("", forKey: Keys.inboxRootPath)
            ud?.set(false, forKey: Keys.deliverToInbox)
        }
        self.disablePrivateAPIs = (ud?.bool(forKey: Keys.disablePrivateAPIs) ?? false)
        if let rawSpec = ud?.string(forKey: Keys.outputSpec),
           let spec = OutputSpec(rawValue: rawSpec) {
            self.outputSpec = spec
        } else {
            self.outputSpec = .naturalStereo
        }

        let previousDelivery = ud?.object(forKey: Keys.deliverToInbox) as? Bool ?? upgrading
        self.deliverToInbox = !inboxPath.isEmpty && previousDelivery

        if ud?.object(forKey: Keys.preprocessInboxAudio) != nil {
            self.preprocessInboxAudio = (ud?.bool(forKey: Keys.preprocessInboxAudio) ?? false)
        } else {
            self.preprocessInboxAudio = true
        }

        self.inboxPrepScriptPath = ud?.string(forKey: Keys.inboxPrepScriptPath) ?? InboxAudioPreprocessor.defaultScriptURL.path

        if ud?.object(forKey: Keys.autoDetectCall) != nil {
            self.autoDetectCall = (ud?.bool(forKey: Keys.autoDetectCall) ?? false)
        } else {
            self.autoDetectCall = true
        }

        if let rawIndicator = ud?.string(forKey: Keys.indicatorStyle),
           let parsedStyle = IndicatorStyle(rawValue: rawIndicator) {
            self.indicatorStyle = parsedStyle
        } else if ud?.object(forKey: Keys.legacyShowFloatingIndicator) != nil,
                  !(ud?.bool(forKey: Keys.legacyShowFloatingIndicator) ?? false) {
            self.indicatorStyle = .off
        } else {
            self.indicatorStyle = .island
        }

        if ud?.object(forKey: Keys.privacyMode) != nil {
            self.privacyMode = (ud?.bool(forKey: Keys.privacyMode) ?? false)
        } else {
            self.privacyMode = false
        }

        if let rawTint = ud?.string(forKey: Keys.privacyTint),
           let parsedTint = PrivacyTint(rawValue: rawTint) {
            self.privacyTint = parsedTint
        } else {
            self.privacyTint = .green
        }

        self.hotKeyDisplay = ud?.string(forKey: Keys.hotKeyDisplay) ?? HotKeyManager.defaultDisplay

        let loadedRecentRecordings: [RecentRecording]
        if let data = ud?.data(forKey: Keys.recentRecordingsV1),
           let decoded = try? JSONDecoder().decode([RecentRecording].self, from: data) {
            loadedRecentRecordings = decoded
        } else {
            loadedRecentRecordings = []
        }
        self.recentRecordings = loadedRecentRecordings
        if let path = ud?.string(forKey: Keys.lastSavedVaultPath) {
            self.lastSavedVaultURL = URL(fileURLWithPath: path, isDirectory: false)
        }

        if let rawIconStyle = ud?.string(forKey: Keys.menuBarIconStyle),
           let style = MenuBarIconStyle(rawValue: rawIconStyle) {
            self.menuBarIconStyle = style
        } else {
            self.menuBarIconStyle = .waveform
        }

        if ud?.object(forKey: Keys.hoverToOpen) != nil {
            self.hoverToOpen = (ud?.bool(forKey: Keys.hoverToOpen) ?? false)
        } else {
            self.hoverToOpen = true
        }

        let validDelays: [Double] = [0.3, 0.6, 1.0, 1.5]
        if ud?.object(forKey: Keys.hoverOpenDelay) != nil {
            let savedDelay = ud?.double(forKey: Keys.hoverOpenDelay) ?? 0.6
            self.hoverOpenDelay = validDelays.contains(savedDelay) ? savedDelay : 0.6
        } else {
            self.hoverOpenDelay = 0.6
        }

        if ud?.object(forKey: Keys.playFeedbackSounds) != nil {
            self.playFeedbackSounds = (ud?.bool(forKey: Keys.playFeedbackSounds) ?? false)
        } else {
            self.playFeedbackSounds = true
        }

        if ud?.object(forKey: Keys.smartVoiceAGC) != nil {
            self.smartVoiceAGC = (ud?.bool(forKey: Keys.smartVoiceAGC) ?? false)
        } else {
            self.smartVoiceAGC = true
        }

        if ud?.object(forKey: Keys.keepBluetoothStereo) != nil {
            self.keepBluetoothStereo = (ud?.bool(forKey: Keys.keepBluetoothStereo) ?? false)
        } else {
            self.keepBluetoothStereo = true
        }

        if ud?.object(forKey: Keys.requireAuthToDiscard) != nil {
            self.requireAuthToDiscard = (ud?.bool(forKey: Keys.requireAuthToDiscard) ?? false)
        } else {
            self.requireAuthToDiscard = true
        }

        self.vaultRootPath = ud?.string(forKey: Keys.vaultRootPath) ?? Self.defaultVaultPath
        self.inboxRootPath = inboxPath
        self.quickSaveRootPath = ud?.string(forKey: Keys.quickSaveRootPath) ?? ""

        let initialCategories: [String]
        if let savedCategories = ud?.stringArray(forKey: Keys.categoriesV2), !savedCategories.isEmpty {
            initialCategories = savedCategories
        } else {
            var seeded = Self.defaultCategories
            for legacy in ud?.stringArray(forKey: Keys.customCategories) ?? [] where !seeded.contains(legacy) {
                seeded.append(legacy)
            }
            initialCategories = seeded
            ud?.set(seeded, forKey: Keys.categoriesV2)
        }
        self.categories = initialCategories
        self.lastSelectedCategory = ud?.string(forKey: Keys.lastSelectedCategory) ?? (initialCategories.first ?? "客户沟通")
        self.recentCustomers = ud?.stringArray(forKey: Keys.recentCustomers) ?? []
        if let savedTopics = ud?.stringArray(forKey: Keys.recentTopics) {
            self.recentTopics = savedTopics
        } else {
            var seededTopics: [String] = []
            for rec in loadedRecentRecordings {
                let clean = AudioFileArchiver.sanitizePathComponent(rec.topic, fallback: "")
                if !clean.isEmpty && clean != "自动恢复录音" && !seededTopics.contains(clean) {
                    seededTopics.append(clean)
                }
            }
            self.recentTopics = Array(seededTopics.prefix(12))
        }

        if isDiagnosticSession {
            micAuthStatus = .authorized
            systemAudioPermissionStatus = .authorized
            return
        }
        startCatalogSync()
        #if !ECHOVAULT_UI_TEST
        startSystemObservers()
        #endif
    }

    private func startSystemObservers() {
        refreshLaunchAtLoginStatus()
        refreshPermissions()

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissions()
            }
        }
    }

    deinit {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
        if let catalogObserver {
            DistributedNotificationCenter.default().removeObserver(catalogObserver)
        }
    }

    // MARK: - Catalog

    private func startCatalogSync() {
        guard let store = catalogStore else { return }
        catalogObserver = DistributedNotificationCenter.default().addObserver(
            forName: RecordingCatalogStore.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Notifications are hints only. No external metadata enters UI or preferences.
            Task { @MainActor [weak self] in self?.refreshCatalogIfNeeded() }
        }
        // Reconcile offline edits before publishing settings. If a writer is busy,
        // the queued configuration update will pick up its changes under the lock.
        let previous = preferences?.stringArray(forKey: Keys.catalogCategories)
        if let stamp = try? RecordingFileIdentity(store.fileURL),
           let document = try? store.readIfAvailable() {
            syncFromCatalog(document, stamp: stamp)
        }
        publishCatalogConfiguration(previous: previous)
    }

    private func publishCatalogConfiguration(previous: [String]? = nil) {
        guard let store = catalogStore else { return }
        let previous = previous ?? preferences?.stringArray(forKey: Keys.catalogCategories)
        let root = vaultRootPath, names = categories
        catalogQueue.async { [weak self] in
            do {
                _ = try store.syncConfiguration(vaultRootPath: root, categories: names, previousCategories: previous)
                DispatchQueue.main.async { [weak self] in self?.refreshCatalogIfNeeded() }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.statusBannerMessage = "录音台账配置未同步，请检查本机存储空间和目录权限。"
                }
            }
        }
    }

    /// Explicit synchronization also drains pending configuration edits. Interactive
    /// callers use the file identity check below and never wait for a catalog lock.
    func syncFromCatalog(_ store: RecordingCatalogStore) {
        guard !isDiagnosticSession else { return }
        guard let document = try? catalogQueue.sync(execute: { try store.read() }) else { return }
        syncFromCatalog(document, stamp: nil)
    }

    func refreshCatalogIfNeeded(then action: @escaping @MainActor @Sendable () -> Void = {}) {
        guard let store = catalogStore, let stamp = try? RecordingFileIdentity(store.fileURL),
              stamp != catalogIdentity else { action(); return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let document = try? store.readIfAvailable()
            DispatchQueue.main.async { [weak self] in
                if let document { self?.syncFromCatalog(document, stamp: stamp) }
                action()
            }
            if document == nil, let pending = try? store.read() {
                DispatchQueue.main.async { [weak self] in self?.syncFromCatalog(pending, stamp: stamp) }
            }
        }
    }

    private func syncFromCatalog(_ document: RecordingCatalogDocument, stamp: RecordingFileIdentity?) {
        if let stamp, let store = catalogStore {
            guard stamp != catalogIdentity else { return }
            // An atomic replacement during an asynchronous read invalidates its result.
            guard stamp.matches(store.fileURL) else { refreshCatalogIfNeeded(); return }
        }
        catalogIdentity = stamp

        // Import CLI additions, without undoing a local rename or deletion whose
        // settings write is still in flight (including across a restart).
        let previousNames = preferences?.stringArray(forKey: Keys.catalogCategories) ?? []
        let previous = Set(previousNames)
        var merged = categories
        for name in document.knownCategories where !previous.contains(name) && !merged.contains(name) {
            merged.append(name)
        }
        if merged != categories {
            mergingCatalog = true
            categories = merged
            mergingCatalog = false
        }
        if previousNames != document.knownCategories {
            preferences?.set(document.knownCategories, forKey: Keys.catalogCategories)
        }

        let cutoff = preferences?.object(forKey: Keys.catalogCustomerDate) as? Date ?? .distantPast
        var customers: [(Date, String)] = []
        var byID: [UUID: RecordingCatalogEntry] = [:]
        var byPath: [String: RecordingCatalogEntry] = [:]
        var ambiguous: Set<String> = []
        let ids = Set(recentRecordings.map(\.id))
        let recentPaths = recentRecordings.map { URL(fileURLWithPath: $0.path, isDirectory: false).standardizedFileURL.path }
        let lastPath = lastSavedVaultURL?.standardizedFileURL.path
        var paths = Set(recentPaths)
        if let lastPath { paths.insert(lastPath) }
        func remember(_ path: String, entry: RecordingCatalogEntry) {
            guard paths.contains(path) else { return }
            if let other = byPath[path], other.id != entry.id { ambiguous.insert(path) }
            byPath[path] = entry
        }
        for entry in document.entries {
            if ids.contains(entry.id) { byID[entry.id] = entry }
            remember(entry.vaultPath, entry: entry)
            for change in entry.retitleHistory { remember(change.previousPath, entry: entry) }
            if !entry.customer.isEmpty, let change = entry.retitleHistory.last(where: {
                $0.previousCustomer != $0.newCustomer
            }), change.changedAt > cutoff {
                customers.append((change.changedAt, entry.customer))
            }
        }
        for path in ambiguous { byPath.removeValue(forKey: path) }
        let lastID = recentPaths.firstIndex { $0 == lastPath }.map { recentRecordings[$0].id }
        let latest = lastID.flatMap { byID[$0] } ?? lastPath.flatMap { byPath[$0] }
        let refreshed = zip(recentRecordings, recentPaths).map { item, path -> RecentRecording in
            guard let entry = byID[item.id] ?? byPath[path] else { return item }
            return RecentRecording(id: entry.id, path: entry.vaultPath, topic: entry.topic,
                                   category: entry.category, customer: entry.customer,
                                   durationText: item.durationText, date: item.date)
        }
        if let latest, latest.vaultPath != lastPath {
            lastSavedVaultURL = URL(fileURLWithPath: latest.vaultPath, isDirectory: false)
        }
        if refreshed != recentRecordings { persistRecentRecordings(refreshed) }
        if !customers.isEmpty {
            customers.sort { $0.0 > $1.0 }
            var seen = Set<String>()
            let names = (customers.map { $0.1 } + recentCustomers).filter { seen.insert($0).inserted }
            recentCustomers = Array(names.prefix(20))
            preferences?.set(customers[0].0, forKey: Keys.catalogCustomerDate)
        }
    }

    func refreshPermissions() {
        guard !isDiagnosticSession else { return }
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        let system = SystemAudioPermissionHelper.currentStatus(usePrivateAPI: !disablePrivateAPIs)
        if micAuthStatus != mic { micAuthStatus = mic }
        if systemAudioPermissionStatus != system { systemAudioPermissionStatus = system }
    }

    /// Triggers native macOS Microphone + System Audio authorization dialogs on first launch
    /// so EchoVault is registered into System Settings -> Privacy & Security -> Microphone immediately.
    func requestInitialPermissionsOnLaunch() {
        guard !isDiagnosticSession else { return }
        refreshPermissions()
        if micAuthStatus == .notDetermined {
            NSApp.activate(ignoringOtherApps: true)
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                    if self.systemAudioPermissionStatus == .unknown {
                        SystemAudioPermissionHelper.requestIfNeeded(usePrivateAPI: !self.disablePrivateAPIs) { [weak self] newStatus in
                            Task { @MainActor [weak self] in
                                self?.systemAudioPermissionStatus = newStatus
                            }
                        }
                    }
                }
            }
        } else if systemAudioPermissionStatus == .unknown {
            SystemAudioPermissionHelper.requestIfNeeded(usePrivateAPI: !self.disablePrivateAPIs) { [weak self] newStatus in
                Task { @MainActor [weak self] in
                    self?.systemAudioPermissionStatus = newStatus
                }
            }
        }
    }

    func requestPermissionsIfNeeded(completion: @escaping @MainActor (Bool) -> Void) {
        guard !isDiagnosticSession else { completion(false); return }
        let currentMic = AVCaptureDevice.authorizationStatus(for: .audio)
        self.micAuthStatus = currentMic
        switch currentMic {
        case .authorized:
            checkSystemAudioPermission(completion: completion)
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                    if granted {
                        self.checkSystemAudioPermission(completion: completion)
                    } else {
                        completion(false)
                    }
                }
            }
        default:
            completion(false)
        }
    }

    private func checkSystemAudioPermission(completion: @escaping @MainActor (Bool) -> Void) {
        let sysStatus = SystemAudioPermissionHelper.currentStatus(usePrivateAPI: !disablePrivateAPIs)
        self.systemAudioPermissionStatus = sysStatus
        if sysStatus == .denied {
            completion(false)
            return
        }
        if sysStatus == .unknown {
            SystemAudioPermissionHelper.requestIfNeeded(usePrivateAPI: !self.disablePrivateAPIs) { [weak self] newStatus in
                Task { @MainActor [weak self] in
                    self?.systemAudioPermissionStatus = newStatus
                    completion(newStatus != .denied)
                }
            }
        } else {
            completion(true)
        }
    }

    func addCustomCategory(_ name: String) -> String? {
        let clean = AudioFileArchiver.sanitizePathComponent(name, fallback: "")
        guard !clean.isEmpty else { return nil }
        if !categories.contains(clean) {
            categories.append(clean)
        }
        lastSelectedCategory = clean
        return clean
    }

    @discardableResult
    func renameCategory(from oldName: String, to newName: String) -> String? {
        let clean = AudioFileArchiver.sanitizePathComponent(newName, fallback: "")
        guard !clean.isEmpty else { return nil }
        guard let idx = categories.firstIndex(of: oldName) else { return nil }
        if oldName == clean { return clean }

        var updated = categories
        if updated.contains(clean) {
            updated.remove(at: idx)
        } else {
            updated[idx] = clean
        }
        categories = updated
        if lastSelectedCategory == oldName {
            lastSelectedCategory = clean
        }
        return clean
    }

    func removeCustomCategory(_ name: String) {
        var updated = categories.filter { $0 != name }
        if updated.isEmpty {
            updated = ["其他"]
        }
        categories = updated
        if lastSelectedCategory == name {
            lastSelectedCategory = updated.first ?? "其他"
        }
    }

    @discardableResult
    func renameRecentCustomer(from oldName: String, to newName: String) -> String? {
        let clean = AudioFileArchiver.sanitizePathComponent(newName, fallback: "")
        guard !clean.isEmpty else { return nil }
        var updated = recentCustomers
        if let idx = updated.firstIndex(of: oldName) {
            if updated.contains(clean) && clean != oldName {
                updated.remove(at: idx)
            } else {
                updated[idx] = clean
            }
            recentCustomers = updated
        }
        return clean
    }

    func removeRecentCustomer(_ name: String) {
        recentCustomers.removeAll { $0 == name }
    }

    func recordTopicUsage(_ topic: String) {
        let clean = AudioFileArchiver.sanitizePathComponent(topic, fallback: "")
        guard !clean.isEmpty, clean != "自动恢复录音" else { return }
        var updated = recentTopics.filter { $0 != clean }
        updated.insert(clean, at: 0)
        if updated.count > 12 {
            updated = Array(updated.prefix(12))
        }
        recentTopics = updated
    }

    func removeRecentTopic(_ topic: String) {
        recentTopics.removeAll { $0 == topic }
    }

    var visibleRecentRecordings: [RecentRecording] {
        #if DEBUG
        if isPreviewMode {
            return Array(recentRecordings.prefix(3))
        }
        #endif
        return Array(
            recentRecordings
                .filter { FileManager.default.fileExists(atPath: $0.path) }
                .prefix(3)
        )
    }

    #if DEBUG
    var isPreviewMode = false
    func setPreviewRecentRecordings(_ items: [RecentRecording]) {
        recentRecordings = items
    }
    #endif

    func addRecentRecording(_ recording: RecentRecording) {
        refreshCatalogIfNeeded()
        // A new recording can reuse a recently vacated path before the
        // asynchronous read above has had a chance to update the old item.
        var list = recentRecordings.filter { $0.id != recording.id }
        list.insert(recording, at: 0)
        persistRecentRecordings(Array(list.prefix(20)))
    }

    private func persistRecentRecordings(_ list: [RecentRecording]) {
        recentRecordings = list
        if let data = try? JSONEncoder().encode(list) {
            preferences?.set(data, forKey: Keys.recentRecordingsV1)
        }
    }

    func recordCustomerUsage(_ customer: String) {
        let clean = AudioFileArchiver.sanitizePathComponent(customer, fallback: "")
        guard !clean.isEmpty else { return }
        var updated = recentCustomers.filter { $0 != clean }
        updated.insert(clean, at: 0)
        if updated.count > 20 {
            updated = Array(updated.prefix(20))
        }
        recentCustomers = updated
    }

    /// Returns user-managed recent customers (single source of truth shared with Settings -> 分类与客户).
    func discoverCustomerSuggestions() -> [String] {
        recentCustomers
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard !isDiagnosticSession else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = enabled
        } catch {
            refreshLaunchAtLoginStatus()
            statusBannerMessage = "设置开机自启失败：\(error.localizedDescription)"
        }
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func trackAudibility(mic: Float, system: Float, elapsed: TimeInterval) {
        onMeterLevels?(mic, system)
        if max(mic, system) > 0.12 { lastAudibleElapsed = elapsed }
        let warn = elapsed - lastAudibleElapsed >= 30
        if warn != isSilenceWarning { isSilenceWarning = warn }
    }

    func resetAudibility() {
        lastAudibleElapsed = 0
        if isSilenceWarning { isSilenceWarning = false }
    }

    var formattedElapsedTime: String {
        let total = displayedSeconds
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }
}
