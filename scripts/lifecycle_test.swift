// Run from the project root with bash or zsh. Neither capture permissions nor an app launch are needed.
// mkdir -p build
// xcrun swiftc Sources/CoreAudio/{AudioDeviceMonitor,RingBuffer,VoiceLevelBalancer}.swift \
//   Sources/Recorder/{RecordingCoordinator,AudioFileArchiver,RecordingRecovery,CrashTail,RecoverySplice,RecordingCatalog,RecordingDelivery,InboxAudioPreprocessor}.swift \
//   scripts/lifecycle_test.swift -o build/lifecycle_test && ./build/lifecycle_test
import AVFoundation
import Combine
import Foundation

// The real coordinator, writer, ring buffers and archiver run together. Never call startMonitoring(),
// which would start the device monitor and search the real system temp directory for old recordings.
#if !AUDIO_INTEGRITY
@main
#endif
@MainActor
enum LifecycleTests {
    enum Scenario: String, CaseIterable {
        case quit, sleep, stopThenQuit, stopThenSleep, sheetThenQuit, sheetThenSleep
        case quickThenQuit, quickThenSleep, blockedVault, blockedSheet, blockedInbox
        case quitAtStartup, discardThenQuit, sleepDuringPermission, noInbox, backToBack, recoveryRetry
        case quickUnavailable, lateDelivery, disabledWhileNaming
    }

    struct Failure: Error { let message: String }

    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    static func main() async {
        do {
            try await runAll()
        } catch {
            fputs("[FAIL] \(error)\n", stderr)
            exit(1)
        }
    }

    static func runAll() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("EchoVault_Lifecycle_\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        for test in Scenario.allCases {
            let directory = root.appendingPathComponent(test.rawValue)
            print("Testing \(test.rawValue)…")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await run(test, in: directory)
            let retries = try AudioFileArchiver(recoveryRoot: directory.appendingPathComponent("Recovery")).recoverRecordings()
            try require(retries.isEmpty, "Unexpected recovery after a completed action in \(test)")
            print("[PASS] \(test.rawValue)")
        }
    }

    static func wait(for message: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !ready() {
            try require(ContinuousClock.now < deadline, "Timed out waiting for \(message)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func run(_ test: Scenario, in directory: URL) async throws {
        let state = AppState(root: directory)
        let recovery = directory.appendingPathComponent("Recovery")
        let recorder = RecordingCoordinator(appState: state, archiver: AudioFileArchiver(recoveryRoot: recovery))
        if test == .quickUnavailable {
            let blocked = state.quickSaveRootURL!
            try Data().write(to: blocked)
            recorder.startRecording()
            try await wait(for: "first quick-save audio") { state.elapsedSeconds > 0 }
            recorder.stopAndQuickSave()
            try await wait(for: "blocked quick-save") { state.hasPendingArchiveWindow && !state.isFinishingRecording }
            try require(state.requiresExplicitSave && state.presentedDraft?.deliverToInbox == false, "Quick failure can auto-deliver")
            try require(!(await recorder.prepareForTermination()), "Quick failure allowed silent fallback")
            try require(recordings(in: state.vaultRootURL).isEmpty && recordings(in: state.inboxRootURL).isEmpty,
                        "Quick failure redirected")
            guard let url = recordings(in: recovery).first(where: { $0.lastPathComponent == "ready.m4a" }) else {
                throw Failure(message: "Missing quick recovery")
            }
            let session = url.deletingLastPathComponent()
            recorder.archiver.release(url)
            let next = AudioFileArchiver(recoveryRoot: recovery)
            guard let item = try next.recoverSingle(in: session) else { throw Failure(message: "No retry after relaunch") }
            try require(item.quickSaveDirectory?.path == blocked.path && item.intent == nil, "Quick destination lost")
            let saved = try next.quickSaveFile(at: url, to: directory.appendingPathComponent("new-target"),
                                               topic: "rerouted", recordingDate: item.recordingDate)
            try checkAudio(saved)
            try require(recordings(in: state.inboxRootURL).isEmpty, "Relocated clip was delivered")
            return
        }
        if test == .lateDelivery {
            try Data().write(to: URL(fileURLWithPath: state.inboxRootPath, isDirectory: false))
            recorder.startRecording()
            try await wait(for: "first audio") { state.elapsedSeconds > 0 }
            try require(await recorder.prepareForTermination(), "Could not archive first")
            try await wait(for: "first delivery failure") { recorder.deliveriesInFlight.isEmpty && recorder.deliveryJobs.count == 1 }
            let old = recorder.deliveryJobs.keys.first!
            try FileManager.default.removeItem(atPath: state.inboxRootPath)
            recorder.startRecording()
            try await wait(for: "second audio") { state.elapsedSeconds > 0 }
            try require(await recorder.prepareForTermination(), "Could not archive second")
            try await wait(for: "second delivery") { recorder.deliveriesInFlight.isEmpty && state.lastSavedInboxURL != nil }
            let latest = state.lastSavedInboxURL
            recorder.retryDelivery(old)
            try await wait(for: "previous delivery retry") { recorder.deliveriesInFlight.isEmpty }
            try require(state.lastSavedInboxURL == latest && recordings(in: state.inboxRootURL).count == 2,
                        "Older completion changed latest URL")
            return
        }
        if test == .disabledWhileNaming {
            recorder.startRecording()
            try await wait(for: "first audio") { state.elapsedSeconds > 0 }
            recorder.stopAndPresentNamingWindow()
            try await wait(for: "pending sheet") { state.hasPendingArchiveWindow }
            state.deliverToInbox = false
            try require(await recorder.prepareForTermination(), "Local-only commit failed")
            try require(!state.deliverToInbox && recordings(in: state.vaultRootURL).count == 1 &&
                        recordings(in: state.inboxRootURL).isEmpty && recorder.deliveryJobs.isEmpty, "Global veto ignored")
            return
        }
        if test == .recoveryRetry {
            // Simulate an interrupted naming sheet and a temporarily inaccessible vault.
            do {
                let old = AudioFileArchiver(recoveryRoot: recovery)
                _ = try old.beginSession(spec: .hdStereo)
                let tone = (0..<24_000).map { Float(0.25) * sinf(2 * .pi * 440 * Float($0) / 48_000) }
                _ = old.writerQueue.sync {
                    old.writeAlignedFramesOnWriterQueue(mic: tone, systemLeft: tone, systemRight: tone, frameCount: tone.count)
                }
                try require(old.finalizeTempFile() != nil, "Expected a pending recording")
            }
            try Data().write(to: state.vaultRootURL)
            recorder.recoverOrphanedTempRecordings(legacyDirectory: directory)
            try await wait(for: "recovery failure") { recorder.needsRecovery }
            try FileManager.default.removeItem(at: state.vaultRootURL)
            recorder.recoverOrphanedTempRecordings(legacyDirectory: directory)
            try await wait(for: "recovered archive") { !recorder.recoveryInProgress && state.lastSavedVaultURL != nil }
            let clips = recordings(in: state.vaultRootURL)
            try require(!recorder.needsRecovery && state.statusBannerMessage == nil, "Recovery banner did not clear")
            try require(clips.count == 1 && clips[0].path.contains("自动紧急保存"), "Wrong recovery destination")
            try checkAudio(clips[0])
            return
        }
        if test == .blockedVault || test == .blockedSheet { try Data().write(to: state.vaultRootURL) }
        if test == .blockedInbox { try Data().write(to: URL(fileURLWithPath: state.inboxRootPath, isDirectory: false)) }
        if test == .noInbox { state.deliverToInbox = false }
        if test == .sleepDuringPermission {
            state.deferPermission = true
            recorder.startRecording()
            recorder.prepareForSleep()
            guard let callback = state.deferredPermission else { throw Failure(message: "No permission request") }
            callback(true)
            try require(!state.phase.isRecording, "A stale permission response restarted the microphone")
            return
        }
        recorder.startRecording()
        if test != .quitAtStartup { try await wait(for: "the first writer tick") { state.elapsedSeconds > 0 } }

        let quick = test == .quickThenQuit || test == .quickThenSleep
        let named = test == .sheetThenQuit || test == .sheetThenSleep || test == .blockedSheet || test == .backToBack
        if test == .discardThenQuit { recorder.requestDiscardActiveRecording(from: .popover) }
        if quick { recorder.stopAndQuickSave() }
        if named || test == .stopThenQuit || test == .stopThenSleep { recorder.stopAndPresentNamingWindow() }
        if test == .backToBack {
            recorder.startRecording()
            try require(!state.phase.isRecording && state.isFinishingRecording, "Second start raced the writer")
        }
        if named { try await wait(for: "the naming sheet") { state.hasPendingArchiveWindow } }
        if test == .backToBack {
            recorder.startRecording()
            try await wait(for: "the first sheet to commit and the next capture to start") {
                !state.hasPendingArchiveWindow && state.phase.isRecording && state.elapsedSeconds > 0
            }
        }

        // Do not yield between stop and interruption. The main-thread stop callback has not run.
        switch test {
        case .sleep, .stopThenSleep, .sheetThenSleep, .quickThenSleep:
            recorder.prepareForSleep()
            try await wait(for: "sleep archive") {
                !state.phase.isRecording && !state.isStartingRecording &&
                    !state.isFinishingRecording && !state.hasPendingArchiveWindow
            }
        case .blockedVault, .blockedSheet:
            try require(!(await recorder.prepareForTermination()), "Quit proceeded despite a failed archive")
            try require(state.lastSavedVaultURL == nil && state.statusBannerMessage != nil, "No failure notice or incorrect success")
            try FileManager.default.removeItem(at: state.vaultRootURL)
            try require(await recorder.prepareForTermination(), "Retry after fixing the destination failed")
        default:
            try require(await recorder.prepareForTermination(), "Failed to finish \(test)")
        }

        try require(!state.phase.isRecording, "Still recording after \(test)")
        try require(!state.hasPendingArchiveWindow, "Still waiting for a name after \(test)")
        let remaining = try FileManager.default.contentsOfDirectory(atPath: recovery.path)
        try require(remaining.isEmpty, "A completed action left pending audio before quit or sleep")
        try await Task.sleep(for: .milliseconds(80)) // Let any queued UI callbacks run.
        try require(!state.hasPendingArchiveWindow && !state.isFinishingRecording, "A late callback changed save state")
        try require(await recorder.prepareForTermination(), "A repeated quit failed")
        try await wait(for: "delivery queue") { recorder.deliveriesInFlight.isEmpty }
        let vault = recordings(in: state.vaultRootURL)
        let inbox = recordings(in: state.inboxRootURL)
        let flat = recordings(in: state.quickSaveRootURL!)
        let catalog = try recorder.delivery.catalog.read()
        try require(catalog.entries.count == vault.count + flat.count &&
                    catalog.entries.count == state.recentRecordings.count, "Archive missing from catalog or recents")
        for item in state.recentRecordings {
            let entry = catalog.entries.first { $0.id == item.id }
            try require(entry?.vaultPath == item.path && entry?.recordingDate == item.date,
                        "Recording ID, date or path lost during publication")
            try require(entry?.kind == (quick ? .quickSave : .vault), "Archive kind mismatch")
        }
        if test == .discardThenQuit {
            try require(vault.isEmpty && inbox.isEmpty && flat.isEmpty, "A discarded recording was archived")
        } else if quick {
            try require(flat.count == 1 && vault.isEmpty && inbox.isEmpty, "Quick save lost its destination")
            try checkAudio(flat[0])
        } else {
            let count = test == .backToBack ? 2 : 1
            try require(vault.count == count && flat.isEmpty, "Expected exactly \(count) archive(s) in \(test)")
            try require(inbox.count == (test == .blockedInbox || test == .noInbox ? 0 : count), "Unexpected inbox delivery in \(test)")
            if named { try require(vault.contains { $0.lastPathComponent.contains("已编辑标题") }, "Sheet edits were lost") }
            if test == .blockedInbox {
                try require(state.statusBannerMessage != nil && recorder.deliveryJobs.count == 1,
                            "Missing failure notice or retry entry, jobs=\(recorder.deliveryJobs.count), last=\(state.lastSavedInboxURL?.lastPathComponent ?? "-")")
                try FileManager.default.removeItem(atPath: state.inboxRootPath)
                recorder.retryDelivery(recorder.deliveryJobs.keys.first!)
                try await wait(for: "retry after fixing inbox") { recorder.deliveriesInFlight.isEmpty }
                try require(recordings(in: state.inboxRootURL).count == 1 && recorder.deliveryJobs.isEmpty &&
                            state.statusBannerMessage == nil, "Retry did not resolve the failed delivery")
            }
            try vault.forEach(checkAudio)
        }
    }

    static func recordings(in directory: URL) -> [URL] {
        let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        return (entries?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "m4a" }
    }

    static func checkAudio(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let audio = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: audio)
        let frames = Int(audio.frameLength)
        try require(audio.format.channelCount == 2 && frames >= 23_000, "Truncated final ring-buffer drain")
        for channel in 0..<2 {
            let samples = UnsafeBufferPointer(start: audio.floatChannelData![channel], count: frames)
            try require(samples.suffix(4_800).contains { abs($0) > 0.1 }, "Missing final audio on channel \(channel)")
        }
    }
}

#if !CAPTURE_FAILURE
// Simulate a driver returning a final burst larger than the 8,192-frame writer scratch buffer.
private func injectTone(_ ring: RingBuffer, frequency: Float, count: Int) {
    let tone = (0..<count).map { Float(0.24) * sinf(2 * .pi * frequency * Float($0) / 48_000) }
    ring.write(tone, count: count)
}

final class MicCaptureEngine: Sendable {
    let activeDeviceUID: String? = nil
    let mic: RingBuffer
    init(ringBuffer: RingBuffer) { mic = ringBuffer }
    func start(preferBuiltInOverBluetooth: Bool) throws { injectTone(mic, frequency: 440, count: 4_800) }
    func stop() { injectTone(mic, frequency: 440, count: 24_000) }
}

final class SystemAudioTap: Sendable {
    let stereo: RingBuffer
    init(stereoRingBuffer: RingBuffer) { stereo = stereoRingBuffer }
    func start() throws { feed(count: 4_800) }
    func stop() { feed(count: 24_000) }
    private func feed(count: Int) {
        let left = (0..<count).map { Float(0.24) * sinf(2 * .pi * 660 * Float($0) / 48_000) }
        let right = (0..<count).map { Float(0.24) * sinf(2 * .pi * 880 * Float($0) / 48_000) }
        stereo.write(left, right: right, count: count)
    }
}

#endif

// In-memory settings, permissions and presentation. No UserDefaults or real app directories.
enum RecordingPhase: Equatable {
    case idle, recording, error(String)
    var isRecording: Bool { self == .recording }
}

struct RecentRecording {
    let id: UUID
    let path, topic, category, customer, durationText: String
    let date: Date
}

@MainActor final class AppState {
    @Published var phase: RecordingPhase = .idle
    @Published var autoDetectCall = false
    @Published var keepBluetoothStereo = true
    var currentRoute = AudioRouteInfo(inputDeviceID: 1, outputDeviceID: 2, inputName: "Test", outputName: "Test",
                                      inputKind: .builtInMic, outputKind: .builtInSpeaker,
                                      inputSampleRate: 48_000, outputSampleRate: 48_000,
                                      inputChannelCount: 1, outputChannelCount: 2)
    let vaultRootURL, inboxRootURL: URL
    var quickSaveRootPath: String
    var quickSaveRootURL: URL? { URL(fileURLWithPath: quickSaveRootPath) }
    var hasPendingArchiveWindow = false, isFinishingRecording = false, requireAuthToDiscard = false
    let isDiagnosticSession = false
    var isStartingRecording = false
    var captureWarning: String?
    var smartVoiceAGC = false
    @Published var privacyMode = true
    @Published var deliverToInbox = true
    @Published var preprocessInboxAudio = false
    @Published var inboxRootPath: String
    @Published var inboxPrepScriptPath = ""
    var lastSavedVaultURL, lastSavedInboxURL: URL?
    var statusBannerMessage, routeToastMessage: String?
    var lastSelectedCategory = "测试", formattedElapsedTime = "00:01"
    var outputSpec = OutputSpec.hdStereo
    var elapsedSeconds: TimeInterval = 0
    var micLevel: Float = 0, systemLevel: Float = 0
    var activeInboxPreprocessCount = 0
    init(root: URL) {
        vaultRootURL = root.appendingPathComponent("Vault")
        inboxRootURL = root.appendingPathComponent("Inbox", isDirectory: true)
        inboxRootPath = root.appendingPathComponent("Inbox", isDirectory: true).path
        quickSaveRootPath = root.appendingPathComponent("Quick").path
    }
    var presentedDraft: RecordingIntent?
    var presentedWarning: String?
    var requiresExplicitSave = false
    var deferPermission = false
    var deferredPermission: (@MainActor (Bool) -> Void)?
    func requestPermissionsIfNeeded(completion: @escaping @MainActor (Bool) -> Void) {
        if deferPermission { deferredPermission = completion } else { completion(true) }
    }
    var meterPairs: [(Float, Float, TimeInterval)] = []
    func trackAudibility(mic: Float, system: Float, elapsed: TimeInterval) { meterPairs.append((mic, system, elapsed)) }
    func resetAudibility() {}
    func recordTopicUsage(_ value: String) {}
    func recordCustomerUsage(_ value: String) {}
    var recentRecordings: [RecentRecording] = []
    func addRecentRecording(_ item: RecentRecording) { recentRecordings.append(item) }
}

@MainActor final class SaveNamingWindowController {
    private let state: AppState
    var onSaveElsewhere: (() async -> Bool)?
    let commit: () async -> Bool
    init(appState: AppState, discardAuth: DiscardAuthService, recordingDate: Date, durationFormatted: String,
         defaultTopic: String, onConfirmSave: @escaping (String, String, String, Bool) async -> Result<ArchiveResult, Error>,
         onAuthorizeDiscard: @escaping () async -> DiscardAuthOutcome, onDiscard: @escaping () -> Result<Void, Error>,
         onDidFinishClose: @escaping () -> Void) {
        state = appState
        commit = {
            guard !appState.requiresExplicitSave else { return false }
            guard case .success = await onConfirmSave("测试", "示例", "已编辑标题", appState.deliverToInbox) else { return false }
            onDidFinishClose()
            return true
        }
    }
    func configureDraft(initial: RecordingIntent, warning: String?, requiresExplicitSave: Bool,
                        onChange: @escaping (RecordingIntent) throws -> Void) {
        state.presentedDraft = initial
        state.presentedWarning = warning
        state.requiresExplicitSave = requiresExplicitSave
    }
    func show(hidden: Bool = false) {}
    func bringToFront() {}
    func hideForLater() {}
    @discardableResult func commitImmediatelyAndClose() async -> Bool { await commit() }
}

@MainActor final class PendingRecordingsPanel {
    init(coordinator: RecordingCoordinator) {}
    func show() {}
}

enum DiscardAuthSurface { case popover, island, settings, saveSheet }
enum DiscardAuthOutcome: Equatable { case authenticated, cancelled, failed(String) }
#if !CAPTURE_FAILURE
final class DiscardAuthService {
    let isAuthenticating = false
    func authenticate(surface: DiscardAuthSurface, reason: String) async -> DiscardAuthOutcome { .cancelled }
    func cancel() {}
}
#endif
final class CallDetectedHUDPanelController {
    init(onStartRecording: @escaping (String?) -> Void, onIgnore: @escaping () -> Void) {}
    func dismiss() {}
    func show(detectedAppName: String?) {}
}
final class ArchiveSuccessHUDController {
    static let shared = ArchiveSuccessHUDController()
    func show(title: String, detail: String, fileURL: URL) {}
}
