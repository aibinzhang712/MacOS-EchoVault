import AppKit
import AVFoundation
import Accelerate
import Combine
import Foundation
import OSLog
import os

/// The writer queue owns the sample cursor, scratch buffers and AGC. The control
/// queue only resets them between sessions. UI preferences cross a short-held lock.
final class WriterPipelineState: @unchecked Sendable {
    let micRingBuffer = RingBuffer(measureLevels: false)
    let systemRingBuffer = RingBuffer(stereo: true, measureLevels: false)
    private let voiceBalancer = VoiceLevelBalancer()
    private let maxWriterBlock = 8192
    private let mic: UnsafeMutablePointer<Float>
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private var cursor: Int64?
    private var writeFailed = false
    private var backupMic: Int64?
    private var backupSystem: Int64?
    private var journal: CrashTail?

    func attachTail(to stream: URL) {
        let directory = stream.deletingLastPathComponent()
        micRingBuffer.beginSpooling(in: directory)
        systemRingBuffer.beginSpooling(in: directory)
        journal = CrashTail(directory: directory)
    }

    private func captureTail(_ ring: RingBuffer, end: Int64?, cursor: Int64?,
                             stereo: Bool) -> Int64? {
        guard let end, let journal, cursor != end else { return cursor }
        var waterMark = cursor
        // Bounded to the last second. Never let secondary IO starve the encoder.
        for _ in 0..<12 {
            let other = stereo ? right : nil
            guard let (start, n) = ring.snapshot(from: waterMark, through: end, into: left,
                                                right: other, maxCount: CrashTail.maxBlock) else { break }
            guard journal.save(start: start, count: n, first: left, second: other) else {
                self.journal = nil
                break
            }
            waterMark = start + Int64(n)
            if waterMark == end { break }
        }
        return waterMark
    }

    func closeTail(discard: Bool = false) {
        journal = nil
        micRingBuffer.endSpooling(discard: discard)
        systemRingBuffer.endSpooling(discard: discard)
    }

    private struct Settings {
        var agc = true
        var speaker = true
        var playbackIdle = false
        var interruption: String?
    }
    private let settings = OSAllocatedUnfairLock(initialState: Settings())

    init() {
        mic = .allocate(capacity: maxWriterBlock)
        left = .allocate(capacity: maxWriterBlock)
        right = .allocate(capacity: maxWriterBlock)
        mic.initialize(repeating: 0, count: maxWriterBlock)
        left.initialize(repeating: 0, count: maxWriterBlock)
        right.initialize(repeating: 0, count: maxWriterBlock)
    }

    deinit {
        for pointer in [mic, left, right] {
            pointer.deinitialize(count: maxWriterBlock)
            pointer.deallocate()
        }
    }

    func resetForNewSession(smartAGC: Bool, builtInSpeaker: Bool) {
        micRingBuffer.reset()
        systemRingBuffer.reset()
        voiceBalancer.reset()
        cursor = nil
        writeFailed = false
        journal = nil
        backupMic = nil
        backupSystem = nil
        settings.withLock { $0 = Settings(agc: smartAGC, speaker: builtInSpeaker) }
    }

    func updateFlags(smartAGC: Bool, builtInSpeaker: Bool) {
        settings.withLock { $0.agc = smartAGC; $0.speaker = builtInSpeaker }
    }

    func setPlaybackIdle(_ idle: Bool) {
        settings.withLock { $0.playbackIdle = idle }
    }

    func rememberInterruption(_ reason: String) {
        settings.withLock { if $0.interruption == nil { $0.interruption = reason } }
    }

    struct Update {
        let microphone: RingBuffer.Statistics
        let system: RingBuffer.Statistics
        var elapsed: TimeInterval = 0
        var micLevel: Float = 0
        var systemLevel: Float = 0
        var error: Error?
        var backupUnavailable = false
    }

    /// Never generate a long tail of silence when both sources have stopped.
    /// A short grace interval lets a later callback supply its real samples.
    func drain(into archiver: AudioFileArchiver, final: Bool) -> Update {
        let m = micRingBuffer.statistics
        let s = systemRingBuffer.statistics
        var result = Update(microphone: m, system: s)
        guard let first = [m.firstFrame, s.firstFrame].compactMap({ $0 }).min(),
              let last = [m.endFrame, s.endFrame].compactMap({ $0 }).max() else { return result }
        if !writeFailed {
            if let journal, journal.begin(at: first) {
                backupMic = captureTail(micRingBuffer, end: m.endFrame, cursor: backupMic, stereo: false)
                backupSystem = captureTail(systemRingBuffer, end: s.endFrame, cursor: backupSystem, stereo: true)
                if !journal.checkpoint() { self.journal = nil }
            } else {
                result.backupUnavailable = true
            }
            if journal == nil { result.backupUnavailable = true }
        }
        let now = CaptureClock.now
        result.elapsed = max(0, now - Double(first) / CaptureClock.sampleRate)
        let flags = settings.withLock { $0 }
        let end = final ? last : min(last, CaptureClock.frame(now - 0.12))
        var position = cursor ?? first
        // Normally one block. After a slow checkpoint, catch up from the earliest
        // unread sample. Limit work per tick, not the amount retained in the rings.
        var budget = final ? Int.max : 32
        while position < end && budget > 0 {
            let count = min(maxWriterBlock, Int(end - position))
            micRingBuffer.read(into: mic, count: count, at: position)
            systemRingBuffer.read(into: left, right: right, count: count, at: position)
            if flags.agc {
                let levels = voiceBalancer.processInPlace(mic: mic, systemLeft: left, systemRight: right,
                    frameCount: count, isUsingBuiltInSpeaker: flags.speaker)
                result.micLevel = levels.micRMS
                result.systemLevel = levels.systemRMS
            } else {
                var l: Float = 0, r: Float = 0
                vDSP_rmsqv(mic, 1, &result.micLevel, vDSP_Length(count))
                vDSP_rmsqv(left, 1, &l, vDSP_Length(count))
                vDSP_rmsqv(right, 1, &r, vDSP_Length(count))
                result.systemLevel = max(l, r)
            }
            if !writeFailed, let error = archiver.writeAlignedFramesOnWriterQueue(mic: mic, systemLeft: left,
                                                                    systemRight: right, frameCount: count) {
                writeFailed = true
                micRingBuffer.preserveBacklog()
                systemRingBuffer.preserveBacklog()
                result.error = error
            }
            if writeFailed {
                // The encoder can fail after accepting a partial block. Save the
                // whole block separately so an overlap never becomes a missing tail.
                if !archiver.rescueFramesOnWriterQueue(mic: mic, systemLeft: left,
                                                       systemRight: right, frameCount: count) {
                    archiver.markIncomplete("尾段备用写入也失败，请检查磁盘及恢复目录。")
                }
            }
            position += Int64(count)
            cursor = position
            budget -= 1
        }
        return result
    }

    func finishReport(_ archiver: AudioFileArchiver) {
        let m = micRingBuffer.statistics
        let s = systemRingBuffer.statistics
        closeTail()
        let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "Writer")
        for (name, stats) in [("mic", m), ("system", s)] {
            logger.info("\(name, privacy: .public) frames=\(stats.received) padded=\(stats.padded) late=\(stats.late) overflow=\(stats.overflow) drift=\(stats.driftTrim) errors=\(stats.failures)")
        }
        if let reason = settings.withLock({ $0.interruption }) {
            archiver.markIncomplete(reason)
        } else if m.overflow + s.overflow + m.late + s.late > 0 {
            archiver.markIncomplete("采集缓冲溢出或音频到达过晚，麦克风缺少 \(m.overflow + m.late) 帧，系统音频缺少 \(s.overflow + s.late) 帧。")
        } else if m.failures + s.failures > 0 {
            archiver.markIncomplete("采集或转换遇到错误，请核对麦克风与系统音频。")
        } else if m.received == 0 {
            archiver.markIncomplete("没有收到麦克风音频。")
        } else if s.received == 0 && !settings.withLock({ $0.playbackIdle }) {
            archiver.markIncomplete("停录前未收到系统音频，也未能确认系统没有播放声音，请核对录音。")
        }
    }
}

struct CaptureAttempt {
    let requested: AudioRouteInfo
    let effective: AudioRouteInfo
    let started: TimeInterval
    let error: String?
}

/// Recovery is tracked independently for each source. A successful start call is
/// provisional until the new generation has actually submitted valid audio.
struct InputRecovery {
    var attempt: CaptureAttempt?
    var confirmed = false
    var interruptedAt: TimeInterval?
    var failures = 0
    var retryAt: TimeInterval = 0
    var awaitingSamples = false

    mutating func began(_ attempt: CaptureAttempt) {
        self.attempt = attempt
        confirmed = false
        awaitingSamples = attempt.error == nil
        if awaitingSamples {
            // A retry cannot be queued again until this generation has had a
            // full first-packet interval to settle.
            retryAt = .infinity
        } else {
            noteFailure(now: CaptureClock.now)
        }
    }

    mutating func noteFailure(now: TimeInterval) {
        if interruptedAt == nil { interruptedAt = now }
        failures += 1
        retryAt = now + min(15, 0.5 * pow(2.0, Double(min(failures - 1, 5))))
    }

    mutating func observe(_ stats: RingBuffer.Statistics, at now: TimeInterval, quiet: Bool) {
        guard let attempt, attempt.error == nil else { return }
        if stats.lastFrame >= attempt.started && now - stats.lastFrame <= 1.8 {
            confirmed = true
            awaitingSamples = false
            failures = 0
            retryAt = 0
            interruptedAt = nil
        } else if now - max(attempt.started, stats.lastFrame) > 1.8 {
            if quiet {
                retryAt = .infinity
                interruptedAt = nil
            } else if interruptedAt == nil || awaitingSamples {
                awaitingSamples = false
                confirmed = false
                noteFailure(now: now)
            }
        }
    }
}

/// The session queue produces the URL, then the main actor consumes it once.
/// A sleep/quit barrier can claim it before the normal UI callback runs.
private final class PendingStop: @unchecked Sendable {
    let date: Date
    let duration: String
    let topic: String
    let quickDirectory: URL?
    let quickTopic: String
    let spec: OutputSpec
    var interruption: String?

    init(date: Date, duration: String, app: String?, quickDirectory: URL?, spec: OutputSpec) {
        self.date = date
        self.duration = duration
        self.topic = app.map { "\($0)会议沟通" } ?? "日常沟通"
        self.quickDirectory = quickDirectory
        self.quickTopic = app.map { "\($0)通话" } ?? "随手存"
        self.spec = spec
    }
}

/// Coordinates dual-track audio capture (Mic + True Stereo System Output),
/// 50ms background AAC encoding with monotonic clock alignment & zero-filling,
/// Bluetooth A2DP stereo preservation, 350ms hot-swap routing, 3s call-detection HUD,
/// non-hiding Save Naming Window flow, orphaned temp recording recovery, and termination archival.
@MainActor
final class RecordingCoordinator: ObservableObject {
    private let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "RecordingCoordinator")

    let appState: AppState
    let deviceMonitor = AudioDeviceMonitor()
    let archiver: AudioFileArchiver
    let delivery: RecordingDelivery
    let discardAuth = DiscardAuthService()

    private let sessionQueue = DispatchQueue(label: "com.aibinzhang.EchoVault.sessionControl", qos: .userInteractive)
    private let pipeline = WriterPipelineState()
    private var micCapture: MicCaptureEngine?
    private var systemTap: SystemAudioTap?
    private var activeRecordingSessionID: UUID?
    private var permissionRequest: UUID?
    private var pendingStop: PendingStop?
    private var sessionSpec: OutputSpec = .naturalStereo
    private var sleeping = false
    @Published private(set) var needsRecovery = false
    @Published private(set) var recoveryIssues: [URL: String] = [:]
    @Published private(set) var deliveryJobs: [UUID: DeliveryJob] = [:]
    @Published private(set) var deliveriesInFlight = Set<UUID>()
    @Published private(set) var recoveryInProgress = false
    private var pendingPanel: PendingRecordingsPanel?
    private var stopTask: Task<Bool, Never>?
    private var discardTask: Task<Bool, Never>?
    private var terminating = false
    private var activeDraft: RecordingIntent?
    private var draftID: UUID?
    private var rescanNeeded = false
    private var restoreAfterScan = false
    private var pendingLegacyDirectory = FileManager.default.temporaryDirectory

    var pendingItemCount: Int {
        recoveryIssues.count + deliveryJobs.count + (appState.hasPendingArchiveWindow ? 1 : 0)
    }

    func showPendingItems() {
        onRequestDismissPopover?()
        if pendingPanel == nil { pendingPanel = PendingRecordingsPanel(coordinator: self) }
        pendingPanel?.show()
    }

    private var writerTimer: DispatchSourceTimer?
    private var recordingStartDate: Date = Date()
    private var isRebuildingAudioGraph = false
    private var desiredRoute: AudioRouteInfo?
    private var microphoneHealth = InputRecovery()
    private var systemHealth = InputRecovery()
    private var lastGraphChange: TimeInterval = 0
    private var lastPlaybackCheck: TimeInterval = 0
    private var playbackActive: Bool?
    private var bothMissingSince: TimeInterval?
    private var lastTransitionWallTime: CFAbsoluteTime = 0

    private var routeToastDismissTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    var onRequestDismissPopover: (() -> Void)?
    var onDidDiscardRecording: (() -> Void)?

    private var callHUDController: CallDetectedHUDPanelController?
    private var presentedCallID: UUID?

    func dismissCallReminder() {
        presentedCallID = nil
        callHUDController?.dismiss()
        callHUDController = nil
    }

    private var saveWindowController: SaveNamingWindowController?
    private var pendingSuggestedAppName: String?

    init(appState: AppState, archiver: AudioFileArchiver = AudioFileArchiver()) {
        self.appState = appState
        self.archiver = archiver
        self.delivery = RecordingDelivery(recovery: archiver.recoveryRoot)
        guard !appState.isDiagnosticSession else { return }
        Publishers.CombineLatest4(appState.$deliverToInbox, appState.$inboxRootPath,
                                    appState.$preprocessInboxAudio, appState.$inboxPrepScriptPath)
            .sink { [weak self] enabled, path, prep, script in
                self?.delivery.updatePolicy(Self.policy(enabled, path, prep, script))
            }.store(in: &cancellables)
        bindDeviceMonitorFlags()
        configureMonitorCallbacks()
        registerTerminationProtection()
    }

    private func bindDeviceMonitorFlags() {
        deviceMonitor.updateFlags(
            isRecording: appState.phase.isRecording,
            isCallDetectionEnabled: appState.autoDetectCall && !appState.privacyMode,
            preferBuiltInMicForBluetooth: appState.keepBluetoothStereo
        )

        appState.$phase
            .sink { [weak self] phase in
                self?.deviceMonitor.updateFlags(isRecording: phase.isRecording)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest(appState.$autoDetectCall, appState.$privacyMode)
            .sink { [weak self] enabled, isPrivate in
                self?.deviceMonitor.updateFlags(isCallDetectionEnabled: enabled && !isPrivate)
                if !enabled || isPrivate { self?.dismissCallReminder() }
            }
            .store(in: &cancellables)

        appState.$keepBluetoothStereo
            .sink { [weak self] preferBuiltIn in
                self?.deviceMonitor.updateFlags(preferBuiltInMicForBluetooth: preferBuiltIn)
            }
            .store(in: &cancellables)
    }

    deinit {
        writerTimer?.cancel()
    }

    func startMonitoring() {
        guard !appState.isDiagnosticSession else { return }
        restoreAfterScan = true
        recoverOrphanedTempRecordings()
        deviceMonitor.updateFlags(
            isRecording: appState.phase.isRecording,
            isCallDetectionEnabled: appState.autoDetectCall && !appState.privacyMode,
            preferBuiltInMicForBluetooth: appState.keepBluetoothStereo
        )
        appState.currentRoute = deviceMonitor.currentRouteInfo()
        deviceMonitor.start(
            isRecording: appState.phase.isRecording,
            isCallDetectionEnabled: appState.autoDetectCall && !appState.privacyMode,
            preferBuiltInMicForBluetooth: appState.keepBluetoothStereo
        )
    }

    func refreshRouteForPreferenceChange() {
        deviceMonitor.updateFlags(preferBuiltInMicForBluetooth: appState.keepBluetoothStereo)
        deviceMonitor.refreshRouteNow()
    }

    func bringPendingSaveWindowToFront() {
        onRequestDismissPopover?()
        saveWindowController?.bringToFront()
    }

    func toggleRecording() {
        let now = CaptureClock.now
        guard now - lastTransitionWallTime > 0.18 else { return }
        lastTransitionWallTime = now
        if activeRecordingSessionID != nil {
            stopAndPresentNamingWindow()
        } else if permissionRequest != nil {
            permissionRequest = nil
            appState.isStartingRecording = false
        } else {
            startRecording()
        }
    }

    func startRecording(suggestedTopicApp: String? = nil) {
        guard !appState.isDiagnosticSession, !sleeping, !terminating,
              activeRecordingSessionID == nil, !appState.phase.isRecording,
              !appState.isFinishingRecording, permissionRequest == nil else { return }
        lastTransitionWallTime = CaptureClock.now
        discardAuth.cancel()
        dismissCallReminder()
        let request = UUID()
        permissionRequest = request
        if let existing = saveWindowController {
            Task { [weak self] in
                let saved = await existing.commitImmediatelyAndClose()
                guard let self, self.permissionRequest == request else { return }
                guard saved else {
                    self.permissionRequest = nil
                    if self.appState.privacyMode {
                        self.appState.statusBannerMessage = "上一段录音待确认，请从待处理中继续保存。"
                    } else { existing.bringToFront() }
                    return
                }
                self.requestStart(request, suggestedTopicApp)
            }
        } else {
            requestStart(request, suggestedTopicApp)
        }
    }

    private func requestStart(_ request: UUID, _ app: String?) {
        appState.isStartingRecording = true
        appState.requestPermissionsIfNeeded { [weak self] allowed in
            guard let self, self.permissionRequest == request else { return }
            self.permissionRequest = nil
            guard !self.sleeping, !self.terminating, self.activeRecordingSessionID == nil else { return }
            guard allowed else {
                self.appState.isStartingRecording = false
                self.appState.statusBannerMessage = "录音权限尚未就绪，请检查麦克风和系统音频权限。"
                return
            }
            self.beginCapturePipeline(suggestedTopicApp: app)
        }
    }

    private func beginCapturePipeline(suggestedTopicApp: String?) {
        let spec = appState.outputSpec
        let agc = appState.smartVoiceAGC
        let route = appState.currentRoute
        let preferBuiltIn = appState.keepBluetoothStereo
        let date = Date()
        recordingStartDate = date
        sessionSpec = spec
        pendingSuggestedAppName = suggestedTopicApp
        let id = UUID()
        activeRecordingSessionID = id
        appState.isStartingRecording = true
        appState.captureWarning = nil
        appState.elapsedSeconds = 0
        appState.micLevel = 0
        appState.systemLevel = 0
        appState.resetAudibility()
        deviceMonitor.updateFlags(isRecording: true)
        desiredRoute = route
        microphoneHealth = InputRecovery()
        systemHealth = InputRecovery()
        lastGraphChange = 0
        lastPlaybackCheck = 0
        playbackActive = nil
        bothMissingSince = nil
        isRebuildingAudioGraph = false

        let pipe = pipeline
        let fileArchiver = archiver
        let monitor = deviceMonitor
        let mic = MicCaptureEngine(ringBuffer: pipe.micRingBuffer)
        let tap = SystemAudioTap(stereoRingBuffer: pipe.systemRingBuffer)
        micCapture = mic
        systemTap = tap

        sessionQueue.async { [weak self] in
            pipe.resetForNewSession(smartAGC: agc, builtInSpeaker: route.outputKind == .builtInSpeaker)
            do {
                let stream = try fileArchiver.beginSession(spec: spec, recordingDate: date)
                pipe.attachTail(to: stream)
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.activeRecordingSessionID == id else { return }
                    self.micCapture = nil
                    self.systemTap = nil
                    self.activeRecordingSessionID = nil
                    self.appState.isStartingRecording = false
                    self.deviceMonitor.updateFlags(isRecording: false)
                    self.appState.phase = .error(error.localizedDescription)
                    self.appState.statusBannerMessage = error.localizedDescription
                    self.logger.error("Could not initialize recording storage")
                }
                return
            }
            // A slow second device must not prevent the first input from
            // draining to the recovery stream during startup.
            Task { @MainActor [weak self] in
                guard let self, self.activeRecordingSessionID == id, self.writerTimer == nil else { return }
                self.startWriterTimer(sessionID: id)
            }
            let results = Self.startSources(mic: mic, tap: tap, preferBuiltIn: preferBuiltIn,
                                            target: route, monitor: monitor)
            if results.mic?.error != nil || results.system?.error != nil {
                pipe.rememberInterruption("启动时有音频设备未能正常采集，请核对录音开头。")
            }
            Task { @MainActor [weak self] in
                guard let self, self.activeRecordingSessionID == id else { return }
                self.didStartSources(results)
                if self.writerTimer == nil { self.startWriterTimer(sessionID: id) }
                self.deviceMonitor.refreshRouteNow()
            }
        }
    }

    private struct CaptureAttempts {
        var mic: CaptureAttempt?
        var system: CaptureAttempt?
    }

    /// Only sessionQueue may start, replace or stop the capture devices. Restarting
    /// an input does not interrupt the other one or recreate the recording file.
    nonisolated private static func startSources(mic: MicCaptureEngine?, tap: SystemAudioTap?,
                                                preferBuiltIn: Bool, target: AudioRouteInfo,
                                                monitor: AudioDeviceMonitor, restarting: Bool = false) -> CaptureAttempts {
        var results = CaptureAttempts()
        if let mic {
            if restarting { mic.stop() }
            let start = CaptureClock.now
            var message: String?
            do { try mic.start(preferBuiltInOverBluetooth: preferBuiltIn) }
            catch { mic.stop(); message = error.localizedDescription }
            let actual = monitor.captureRoute(fallback: target, microphoneUID: mic.activeDeviceUID)
            results.mic = CaptureAttempt(requested: target, effective: actual, started: start, error: message)
        }
        if let tap {
            if restarting { tap.stop() }
            let start = CaptureClock.now
            var message: String?
            do { try tap.start() }
            catch { tap.stop(); message = error.localizedDescription }
            results.system = CaptureAttempt(requested: target, effective: monitor.captureRoute(fallback: target),
                                            started: start, error: message)
        }
        return results
    }

    private func didStartSources(_ results: CaptureAttempts) {
        if let attempt = results.mic { microphoneHealth.began(attempt) }
        if let attempt = results.system {
            playbackActive = nil
            lastPlaybackCheck = 0
            pipeline.setPlaybackIdle(false)
            systemHealth.began(attempt)
        }
        isRebuildingAudioGraph = false
        lastGraphChange = CaptureClock.now
    }

    func stopAndPresentNamingWindow() {
        if permissionRequest != nil { permissionRequest = nil; appState.isStartingRecording = false }
        stopRecording()
    }

    func stopAndQuickSave() {
        guard let id = activeRecordingSessionID, appState.phase.isRecording else { return }

        let targetDirURL: URL
        if let configuredURL = appState.quickSaveRootURL {
            targetDirURL = configuredURL
        } else {
            onRequestDismissPopover?()
            let panel = NSOpenPanel()
            panel.title = "选择随手存目录"
            panel.prompt = "选择并立即保存"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Desktop", isDirectory: true)
            NSApp.activate(ignoringOtherApps: true)
            let response = panel.runModal()
            guard activeRecordingSessionID == id, appState.phase.isRecording else { return }
            guard response == .OK, let pickedURL = panel.url else {
                showRouteToast("未选择随手存目录，录音继续")
                return
            }
            do { try AudioFileArchiver.validateDestination(pickedURL, recoveryRoot: archiver.recoveryRoot) }
            catch { showRouteToast(error.localizedDescription); return }
            appState.quickSaveRootPath = pickedURL.path
            targetDirURL = pickedURL
        }

        stopRecording(quickDirectory: targetDirURL)
    }

    private func stopRecording(quickDirectory: URL? = nil) {
        guard activeRecordingSessionID != nil, pendingStop == nil else { return }
        lastTransitionWallTime = CaptureClock.now
        discardAuth.cancel()
        activeRecordingSessionID = nil
        let stop = PendingStop(date: recordingStartDate, duration: appState.formattedElapsedTime,
                               app: pendingSuggestedAppName, quickDirectory: quickDirectory, spec: sessionSpec)
        pendingStop = stop
        appState.isFinishingRecording = true
        pendingSuggestedAppName = nil
        let capturedMic = micCapture
        let capturedTap = systemTap
        let activeTimer = writerTimer
        micCapture = nil
        systemTap = nil
        writerTimer = nil
        activeTimer?.cancel()
        if quickDirectory != nil { onRequestDismissPopover?() }
        resetIdleUI()

        let agcOn = appState.smartVoiceAGC
        let builtInSpk = appState.currentRoute.outputKind == .builtInSpeaker
        let pipe = pipeline
        let fileArchiver = archiver
        let (results, continuation) = AsyncStream<(URL?, String?, String?)>.makeStream()
        sessionQueue.async {
            var warning: String?
            if let quickDirectory {
                do { try fileArchiver.markQuickSave(to: quickDirectory) }
                catch {
                    warning = "随手存目标尚未写入恢复记录，请手动选定位置。"
                    fileArchiver.markIncomplete(warning!)
                }
            }
            let url = Self.stopEnginesAndFlush(
                mic: capturedMic, tap: capturedTap, pipeline: pipe, archiver: fileArchiver,
                agcOn: agcOn, builtInSpk: builtInSpk, quickDirectory: quickDirectory
            )
            if let url { warning = fileArchiver.warning(for: url) ?? warning }
            let duration = url.flatMap { try? RecordingRecovery.verify($0) }.map(Self.durationText)
            continuation.yield((url, warning, duration))
            continuation.finish()
        }
        stopTask = Task {
            defer {
                pendingStop = nil
                stopTask = nil
                appState.isFinishingRecording = false
            }
            for await (url, warning, duration) in results {
                guard let url else {
                    needsRecovery = true
                    appState.statusBannerMessage = "录音未能封装，请在待处理列表中检查恢复文件和磁盘空间。"
                    recoverOrphanedTempRecordings(legacyDirectory: pendingLegacyDirectory)
                    return false
                }
                return await completeStop(stop, url: url, warning: warning, duration: duration ?? stop.duration)
            }
            return false
        }
    }

    nonisolated private static func durationText(_ duration: Double) -> String {
        let seconds = Int(duration.rounded())
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func completeStop(_ stop: PendingStop, url: URL, warning: String?, duration: String) async -> Bool {
        var message = warning
        var draft = makeDraft(topic: stop.topic)
        if let directory = stop.quickDirectory, warning == nil {
            do {
                let saved = try await quickSave(url, to: directory, date: stop.date, topic: stop.quickTopic,
                                                duration: duration, spec: stop.spec)
                if stop.interruption == nil && !appState.privacyMode {
                    ArchiveSuccessHUDController.shared.show(title: "已随手存",
                        detail: "\(directory.lastPathComponent) › \(saved.lastPathComponent)", fileURL: saved)
                    showRouteToast("已随手存至 \(directory.lastPathComponent)")
                }
                return true
            } catch {
                message = "随手存失败（\(directory.path)），原件已保留。请改选目录或明确选择存档。\n\(error.localizedDescription)"
            }
        } else if let interruption = stop.interruption, warning == nil {
            draft.category = "自动紧急保存"
            draft.topic = interruption
            let result = await performArchive(url: url, draft: draft, date: stop.date,
                                               duration: duration, spec: stop.spec, automatic: true)
            if case .success = result { return true }
        }
        if let message { appState.statusBannerMessage = message }
        let explicit = message != nil || stop.quickDirectory != nil
        if explicit { draft.deliverToInbox = false }
        draft.requiresExplicitSave = explicit
        presentSaveNamingWindow(finalizedTempURL: url, recordingDate: stop.date, durationFormatted: duration,
                                draft: draft, spec: stop.spec, warning: message, quick: stop.quickDirectory != nil)
        return stop.interruption == nil
    }

    private func quickSave(_ url: URL, to directory: URL, date: Date, topic: String,
                           duration: String, spec: OutputSpec) async throws -> URL {
        let recordingID = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent) ?? UUID()
        let catalog = appState.isDiagnosticSession ? nil : delivery.catalog
        let (saved, registered) = try await Task.detached(priority: .userInitiated) { [archiver] in
            let file = try archiver.quickSaveFile(at: url, to: directory, topic: topic, recordingDate: date)
            let request = ArchiveRequest(category: "", customer: "", topic: topic, deliverToInbox: false,
                vaultRootURL: directory, inboxRootURL: directory, recordingDate: date, spec: spec)
            let entry = try? catalog?.register(id: recordingID, kind: .quickSave, url: file,
                                              request: request, duration: duration)
            return (file, entry != nil)
        }.value
        if catalog != nil && !registered { reportCatalogFailure() }
        appState.lastSavedVaultURL = saved
        appState.lastSavedInboxURL = nil
        appState.addRecentRecording(RecentRecording(id: recordingID, path: saved.path, topic: topic, category: "",
            customer: "", durationText: duration, date: date))
        return saved
    }

    private func reportCatalogFailure() {
        // Publication has committed. Never retry a save against its moved input.
        appState.statusBannerMessage = "录音已保存，台账登记失败。请检查本机存储空间和目录权限，可通过原件路径补登。"
        logger.error("Recording catalog registration failed after publication")
    }

    func requestDiscardActiveRecording(from surface: DiscardAuthSurface) {
        guard appState.phase.isRecording, let targetSessionID = activeRecordingSessionID else { return }

        guard appState.requireAuthToDiscard else {
            executeCancelAndDiscardActiveRecording(expectedSessionID: targetSessionID)
            return
        }

        guard !discardAuth.isAuthenticating else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.discardAuth.authenticate(
                surface: surface,
                reason: "丢弃当前正在进行的录音"
            )
            switch outcome {
            case .authenticated:
                guard self.appState.phase.isRecording,
                      self.activeRecordingSessionID == targetSessionID else {
                    self.showRouteToast("录音状态已变更，未执行丢弃")
                    return
                }
                self.executeCancelAndDiscardActiveRecording(expectedSessionID: targetSessionID)
            case .cancelled:
                break
            case .failed(let message):
                self.showRouteToast(message)
            }
        }
    }

    @discardableResult
    func setDiscardProtectionEnabled(_ enabled: Bool) async -> DiscardAuthOutcome {
        if enabled {
            appState.requireAuthToDiscard = true
            return .authenticated
        }
        guard appState.requireAuthToDiscard else {
            return .authenticated
        }
        let outcome = await discardAuth.authenticate(
            surface: .settings,
            reason: "关闭丢弃录音保护"
        )
        if outcome == .authenticated {
            appState.requireAuthToDiscard = false
        }
        return outcome
    }

    private func executeCancelAndDiscardActiveRecording(expectedSessionID: UUID) {
        guard appState.phase.isRecording, activeRecordingSessionID == expectedSessionID else { return }
        lastTransitionWallTime = CaptureClock.now
        activeRecordingSessionID = nil

        let capturedMic = micCapture
        let capturedTap = systemTap
        let activeTimer = writerTimer
        micCapture = nil
        systemTap = nil
        writerTimer = nil
        pendingSuggestedAppName = nil
        appState.isFinishingRecording = true
        resetIdleUI()

        let fileArchiver = archiver
        activeTimer?.cancel()
        let pipe = pipeline
        discardTask = Task {
            defer {
                discardTask = nil
                appState.isFinishingRecording = false
            }
            let result: Result<Void, Error> = await withCheckedContinuation { reply in
                sessionQueue.async {
                    capturedMic?.stop()
                    capturedTap?.stop()
                    fileArchiver.writerQueue.sync { pipe.closeTail(discard: true) }
                    reply.resume(returning: fileArchiver.discardTempFile())
                }
            }
            switch result {
            case .success:
                showRouteToast("已丢弃本次录音")
                onDidDiscardRecording?()
                return true
            case .failure(let error):
                appState.statusBannerMessage = "丢弃未完成，已保留恢复文件。\(error.localizedDescription)"
                needsRecovery = true
                return false
            }
        }
    }

    // MARK: - Private Pipeline Mechanics

    nonisolated private static func stopEnginesAndFlush(
        mic: MicCaptureEngine?,
        tap: SystemAudioTap?,
        pipeline: WriterPipelineState,
        archiver: AudioFileArchiver,
        agcOn: Bool,
        builtInSpk: Bool,
        quickDirectory: URL?
    ) -> URL? {
        mic?.stop()
        tap?.stop()

        archiver.writerQueue.sync {
            pipeline.updateFlags(smartAGC: agcOn, builtInSpeaker: builtInSpk)
            let tail = pipeline.drain(into: archiver, final: true)
            if tail.error != nil { archiver.markIncomplete("停止时尾段写入失败，请核对录音。") }
            pipeline.finishReport(archiver)
        }
        return archiver.finalizeTempFile()
    }

    private func startWriterTimer(sessionID: UUID) {
        writerTimer?.cancel()
        let pipe = pipeline
        let fileArchiver = archiver
        let timer = DispatchSource.makeTimerSource(queue: fileArchiver.writerQueue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            Self.writerTickOnQueue(coordinator: self, pipeline: pipe, archiver: fileArchiver, sessionID: sessionID)
        }
        writerTimer = timer
        timer.resume()
    }

    nonisolated private static func writerTickOnQueue(
        coordinator: RecordingCoordinator?,
        pipeline: WriterPipelineState,
        archiver: AudioFileArchiver,
        sessionID: UUID
    ) {
        let update = pipeline.drain(into: archiver, final: false)
        Task { @MainActor [weak coordinator] in
            guard let coordinator, coordinator.activeRecordingSessionID == sessionID else { return }
            if let error = update.error {
                coordinator.appState.statusBannerMessage = "写盘中断，正在保全已录部分：\(error.localizedDescription)"
                coordinator.stopAndPresentNamingWindow()
                return
            }
            coordinator.consumeAudioUpdate(update, sessionID: sessionID)
        }
    }

    private func consumeAudioUpdate(_ update: WriterPipelineState.Update, sessionID: UUID) {
        let now = CaptureClock.now
        let m = update.microphone
        let s = update.system
        if !isRebuildingAudioGraph {
            if now - s.lastFrame > 1, now - lastPlaybackCheck > 0.8 {
                lastPlaybackCheck = now
                let attempt = systemHealth.attempt?.started
                deviceMonitor.checkPlaybackActivity { [weak self] active in
                    guard let self, self.activeRecordingSessionID == sessionID,
                          self.systemHealth.attempt?.started == attempt else { return }
                    self.playbackActive = active
                    self.pipeline.setPlaybackIdle(active == false)
                }
            }
            let micConfirmed = microphoneHealth.confirmed
            let systemConfirmed = systemHealth.confirmed
            microphoneHealth.observe(m, at: now, quiet: false)
            systemHealth.observe(s, at: now, quiet: playbackActive == false && s.lastError <= s.lastFrame)
            if (!micConfirmed && microphoneHealth.confirmed) || (!systemConfirmed && systemHealth.confirmed) {
                publishEffectiveRoute()
            }
            if appState.isStartingRecording && (microphoneHealth.confirmed || systemHealth.confirmed) {
                appState.isStartingRecording = false
                appState.phase = .recording
            }
            let noMic = microphoneHealth.interruptedAt != nil
            let noSystem = systemHealth.interruptedAt != nil
            if noMic && (noSystem || now - s.lastFrame > 1.8) {
                if bothMissingSince == nil { bothMissingSince = now }
                if let since = bothMissingSince, now - since >= 8 {
                    let message = "两路采集均中断，已停止录音并尝试保全可用部分。"
                    pipeline.rememberInterruption(message)
                    appState.statusBannerMessage = message
                    stopAndPresentNamingWindow()
                    return
                }
            } else {
                bothMissingSince = nil
            }

            var warning: String?
            if noMic || noSystem {
                let source = noMic && noSystem ? "麦克风和系统音频" : (noMic ? "麦克风" : "系统音频")
                let error = microphoneHealth.attempt?.error ?? systemHealth.attempt?.error
                warning = error.map { "\(source)恢复中：\($0)" } ?? "\(source)暂无有效音频，正在尝试恢复。"
                let first = [microphoneHealth.interruptedAt, systemHealth.interruptedAt].compactMap { $0 }.min() ?? now
                let seconds = max(0, Int(update.elapsed - (now - first)))
                pipeline.rememberInterruption("\(source)在第 \(seconds) 秒附近中断，请核对录音。")
            } else if m.overflow + s.overflow + m.late + s.late > 0 {
                warning = "部分音频到达过晚或缓冲已满，请核对录音。"
            } else if (m.spoolUnavailable && m.buffered >= 192_000) ||
                        (s.spoolUnavailable && s.buffered >= 192_000) {
                warning = "写入积压且临时存储不可用，正在使用内存保护，请检查磁盘空间。"
            } else if m.failures + s.failures > 0 {
                warning = "采集或转换曾出错，请核对录音。"
            } else if appState.phase.isRecording && !microphoneHealth.confirmed {
                warning = "等待麦克风音频"
            } else if appState.phase.isRecording && !systemHealth.confirmed && playbackActive != false {
                warning = "等待系统音频"
            } else if update.backupUnavailable {
                warning = "主录音仍在继续，末段备份暂不可用，请检查磁盘空间并正常结束录音。"
            }
            if appState.captureWarning != warning { appState.captureWarning = warning }
            scheduleSourceRecovery(now: now, sessionID: sessionID)
        }
        pipeline.updateFlags(smartAGC: appState.smartVoiceAGC, builtInSpeaker: appState.currentRoute.outputKind == .builtInSpeaker)
        guard appState.phase.isRecording else { return }
        appState.elapsedSeconds = update.elapsed
        let micLevel = appState.micLevel * 0.45 + Self.rmsToMeterLevel(update.micLevel) * 0.55
        let systemLevel = appState.systemLevel * 0.45 + Self.rmsToMeterLevel(update.systemLevel) * 0.55
        appState.micLevel = micLevel
        appState.systemLevel = systemLevel
        appState.trackAudibility(mic: micLevel, system: systemLevel, elapsed: update.elapsed)
    }

    nonisolated private static func rmsToMeterLevel(_ rms: Float) -> Float {
        guard rms > 0.00001 else { return 0 }
        let db = 20.0 * log10(rms)
        let clamped = max(-54.0, min(-3.0, db))
        return (clamped + 54.0) / 51.0
    }

    // MARK: - Device Hot-Swap & Call Detection

    private func configureMonitorCallbacks() {
        deviceMonitor.onRouteChanged = { [weak self] route in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeRecordingSessionID == nil {
                    self.appState.currentRoute = route
                } else {
                    // Keep the most recent target through startup, cooldown and in-flight
                    // rebuilds. Each writer tick compares it to the last attempted inputs.
                    self.desiredRoute = route
                }
            }
        }
        deviceMonitor.onCallEnded = { [weak self] id in
            Task { @MainActor [weak self] in
                guard let self, self.presentedCallID == id else { return }
                self.dismissCallReminder()
            }
        }
        deviceMonitor.onCallDetected = { [weak self] call in
            Task { @MainActor [weak self] in
                guard let self, self.appState.autoDetectCall, !self.appState.privacyMode,
                      !self.appState.phase.isRecording, !self.appState.isStartingRecording,
                      !self.appState.isFinishingRecording, self.permissionRequest == nil,
                      self.saveWindowController == nil, !self.sleeping else { return }
                self.dismissCallReminder()
                self.presentedCallID = call.id
                let controller = CallDetectedHUDPanelController(
                    onStartRecording: { [weak self] name in
                        guard let self, self.presentedCallID == call.id else { return }
                        self.deviceMonitor.confirmCall(call.id) { [weak self] current in
                            guard let self, self.presentedCallID == call.id else { return }
                            self.dismissCallReminder()
                            guard current, self.appState.autoDetectCall, !self.appState.privacyMode else { return }
                            self.startRecording(suggestedTopicApp: name)
                        }
                    },
                    onIgnore: { [weak self] in
                        guard let self, self.presentedCallID == call.id else { return }
                        self.deviceMonitor.ignoreCall(call.id)
                        self.dismissCallReminder()
                    })
                self.callHUDController = controller
                controller.show(detectedAppName: call.appName)
            }
        }
    }

    private func publishEffectiveRoute() {
        let current = appState.currentRoute
        let input = microphoneHealth.confirmed ? (microphoneHealth.attempt?.effective ?? current) : current
        let output = systemHealth.confirmed ? (systemHealth.attempt?.effective ?? current) : current
        let route = AudioRouteInfo(inputDeviceID: input.inputDeviceID, outputDeviceID: output.outputDeviceID,
            inputName: input.inputName, outputName: output.outputName, inputKind: input.inputKind, outputKind: output.outputKind,
            inputSampleRate: input.inputSampleRate, outputSampleRate: output.outputSampleRate,
            inputChannelCount: input.inputChannelCount, outputChannelCount: output.outputChannelCount)
        if route != current {
            appState.currentRoute = route
            if appState.phase.isRecording && !appState.privacyMode { showRouteToast("已切换至 \(route.inputName) / \(route.outputName)") }
        }
    }

    private func scheduleSourceRecovery(now: TimeInterval, sessionID: UUID) {
        guard now - lastGraphChange >= 0.5, let route = desiredRoute,
              let input = microphoneHealth.attempt?.requested,
              let output = systemHealth.attempt?.requested else { return }
        let newMic = route.inputDeviceID != input.inputDeviceID ||
            abs(route.inputSampleRate - input.inputSampleRate) > 1 ||
            route.inputChannelCount != input.inputChannelCount
        let newSystem = route.outputDeviceID != output.outputDeviceID ||
            abs(route.outputSampleRate - output.outputSampleRate) > 1 ||
            route.outputChannelCount != output.outputChannelCount
        let retryMic = microphoneHealth.interruptedAt != nil && now >= microphoneHealth.retryAt
        let retrySystem = systemHealth.interruptedAt != nil && now >= systemHealth.retryAt
        let mic = newMic || retryMic ? micCapture : nil
        let tap = newSystem || retrySystem ? systemTap : nil
        guard mic != nil || tap != nil else { return }
        isRebuildingAudioGraph = true
        let preferBuiltIn = appState.keepBluetoothStereo
        let monitor = deviceMonitor
        let pipe = pipeline
        sessionQueue.async { [weak self] in
            let results = Self.startSources(mic: mic, tap: tap, preferBuiltIn: preferBuiltIn,
                                            target: route, monitor: monitor, restarting: true)
            if results.mic?.error != nil || results.system?.error != nil {
                pipe.rememberInterruption("切换音频设备时有一路未能正常采集，请核对录音。")
            }
            Task { @MainActor [weak self] in
                guard let self, self.activeRecordingSessionID == sessionID else { return }
                self.didStartSources(results)
                monitor.refreshRouteNow()
            }
        }
    }

    // MARK: - Save Naming Window, Orphan Recovery & Archival

    private static func policy(_ enabled: Bool, _ path: String, _ preprocess: Bool, _ script: String) -> DeliveryPolicy {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        return DeliveryPolicy(enabled: enabled && !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                              root: URL(fileURLWithPath: path, isDirectory: true), preprocess: preprocess,
                              script: trimmed.isEmpty ? InboxAudioPreprocessor.defaultScriptURL : URL(fileURLWithPath: trimmed))
    }

    private var currentPolicy: DeliveryPolicy {
        Self.policy(appState.deliverToInbox, appState.inboxRootPath,
                    appState.preprocessInboxAudio, appState.inboxPrepScriptPath)
    }

    private func makeDraft(topic: String) -> RecordingIntent {
        RecordingIntent(category: appState.lastSelectedCategory, customer: "", topic: topic,
                        deliverToInbox: currentPolicy.enabled, preprocessInboxAudio: appState.preprocessInboxAudio,
                        vaultRootURL: appState.vaultRootURL, inboxRootURL: appState.inboxRootURL,
                        prepScript: currentPolicy.script)
    }

    private func presentSaveNamingWindow(finalizedTempURL url: URL, recordingDate date: Date,
                                         durationFormatted duration: String, draft: RecordingIntent,
                                         spec: OutputSpec, warning: String?, quick: Bool) {
        onRequestDismissPopover?()
        let id = UUID()
        draftID = id
        activeDraft = draft
        var notice = warning
        // Unconfirmed drafts can restore their text and local folder. A crash
        // during editing must never re-enable a delivery the user just unchecked.
        let persist: (RecordingIntent) throws -> Void = { [weak self] input in
            guard let self, self.draftID == id else { throw ArchiverError.noActiveTempFile }
            var local = input
            local.deliverToInbox = false
            if !quick { try self.archiver.saveIntent(local, for: url) }
            self.activeDraft = input
        }
        do { try persist(draft) }
        catch { notice = "未写入保存选择，请检查可用空间。\(error.localizedDescription)" }
        let controller = SaveNamingWindowController(
            appState: appState, discardAuth: discardAuth, recordingDate: date,
            durationFormatted: duration, defaultTopic: draft.topic,
            onConfirmSave: { [weak self] category, customer, topic, deliver in
                guard let self, self.draftID == id, var selected = self.activeDraft else {
                    return .failure(ArchiverError.noActiveTempFile)
                }
                selected.category = category
                selected.customer = customer
                selected.topic = topic
                selected.deliverToInbox = deliver && !quick && warning == nil && selected.deliverToInbox
                selected.requiresExplicitSave = false
                return await self.performArchive(url: url, draft: selected, date: date,
                                                 duration: duration, spec: spec, automatic: false)
            },
            onAuthorizeDiscard: { [weak self] in
                guard let self, self.draftID == id else { return .cancelled }
                return await self.discardAuth.authenticate(surface: .saveSheet, reason: "永久丢弃这段待存储的录音")
            },
            onDiscard: { [weak self] in
                guard let self, self.draftID == id else { return .failure(ArchiverError.noActiveTempFile) }
                let result = self.archiver.discardFile(at: url)
                switch result {
                case .success:
                    self.showRouteToast("已丢弃本次录音")
                    self.onDidDiscardRecording?()
                case .failure(let error):
                    self.appState.statusBannerMessage = "丢弃失败，录音已保留。\(error.localizedDescription)"
                }
                return result
            },
            onDidFinishClose: { [weak self] in
                guard let self, self.draftID == id else { return }
                self.draftID = nil
                self.activeDraft = nil
                self.saveWindowController = nil
                self.appState.hasPendingArchiveWindow = false
            }
        )
        controller.configureDraft(initial: draft, warning: notice, requiresExplicitSave: notice != nil || quick,
                                  onChange: persist)
        controller.onSaveElsewhere = { [weak self] in
            guard let self, self.draftID == id, let directory = self.chooseDestination(),
                  self.draftID == id else { return false }
            do {
                let saved = try await self.quickSave(url, to: directory, date: date,
                                                     topic: self.activeDraft?.topic ?? draft.topic,
                                                     duration: duration, spec: spec)
                self.appState.statusBannerMessage = warning.map { "已保全可读部分，请核对。 \($0)" }
                self.showRouteToast("已在本机保留 \(saved.lastPathComponent)")
                return true
            } catch {
                self.reportError(error)
                return false
            }
        }
        saveWindowController = controller
        appState.hasPendingArchiveWindow = true
        controller.show(hidden: appState.privacyMode || sleeping || terminating)
    }

    private func performArchive(url: URL, draft: RecordingIntent, date: Date, duration: String,
                                spec: OutputSpec, automatic: Bool, recovered: Bool = false) async -> Result<ArchiveResult, Error> {
        let policy = currentPolicy
        let send = draft.deliverToInbox && policy.enabled &&
            draft.inboxRootURL.standardizedFileURL.path == policy.root.standardizedFileURL.path &&
            draft.preprocessInboxAudio == policy.preprocess && (!policy.preprocess || draft.prepScript == policy.script)
        let request = ArchiveRequest(category: draft.category, customer: draft.customer, topic: draft.topic,
            deliverToInbox: false, preprocessInboxAudio: draft.preprocessInboxAudio, vaultRootURL: draft.vaultRootURL,
            inboxRootURL: draft.inboxRootURL, recordingDate: date, spec: spec)
        do {
            let recordingID = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent) ?? UUID()
            let catalog = appState.isDiagnosticSession ? nil : delivery.catalog
            let (result, job, registered) = try await Task.detached(priority: .userInitiated) { [archiver, delivery] in
                var job: DeliveryJob?
                // Store an affirmative decision only at commit. Keep the source
                // recoverable if creating either the receipt or the target fails.
                if !recovered {
                    var committed = draft
                    committed.deliverToInbox = send
                    try archiver.saveIntent(committed, for: url)
                }
                do {
                    let result = try archiver.archiveFile(at: url, request: request) { destination in
                        if send {
                            job = try delivery.prepare(source: url, vault: destination, request: request,
                                                       script: policy.script, recordingID: recordingID)
                        }
                    }
                    let entry = try? catalog?.register(id: recordingID, kind: .vault, url: result.vaultFileURL,
                                                      request: request, duration: duration, digest: job?.digest)
                    return (result, job, entry != nil)
                } catch {
                    if let job { try? delivery.forget(job.id) }
                    throw error
                }
            }.value
            if catalog != nil && !registered { reportCatalogFailure() }
            let customer = draft.customer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !automatic {
                appState.lastSelectedCategory = draft.category
                appState.recordTopicUsage(draft.topic)
                if !customer.isEmpty { appState.recordCustomerUsage(customer) }
            }
            if !recovered || appState.lastSavedVaultURL == nil {
                appState.lastSavedVaultURL = result.vaultFileURL
                appState.lastSavedInboxURL = nil
            }
            appState.addRecentRecording(RecentRecording(id: recordingID, path: result.vaultFileURL.path,
                topic: draft.topic, category: draft.category, customer: customer, durationText: duration, date: date))
            if let job { schedule(job) }
            if !recovered {
                if appState.statusBannerMessage?.hasPrefix("存储失败") == true { appState.statusBannerMessage = nil }
                showRouteToast(job == nil ? "已保存在本机" : "已存入存档库，正在后台投递")
            }
            return .success(result)
        } catch {
            appState.statusBannerMessage = "存储失败，原件已保留。\(error.localizedDescription)"
            logger.error("Archive deferred (\((error as NSError).code, privacy: .public))")
            return .failure(error)
        }
    }

    private func restoreDeliveries() {
        Task {
            do {
                let (jobs, unreadable) = try await Task.detached(priority: .utility) { [delivery] in try delivery.pending() }.value
                recoveryIssues[delivery.root] = unreadable == 0 ? nil : "有 \(unreadable) 份投递清单无法读取，其他任务可继续。"
                needsRecovery = !recoveryIssues.isEmpty
                for job in jobs where deliveryJobs[job.id] == nil {
                    deliveryJobs[job.id] = job
                    if job.failure == nil && currentPolicy.allows(job) { schedule(job) }
                }
            } catch {
                recoveryIssues[delivery.root] = "投递清单读取失败。\(error.localizedDescription)"
                needsRecovery = true
            }
        }
    }

    func retryDelivery(_ id: UUID) {
        guard let job = deliveryJobs[id] else { return }
        guard currentPolicy.allows(job) else {
            deliveryJobs[id]?.failure = "请先开启投递，并将收件箱和处理设置恢复为原任务的配置。"
            return
        }
        schedule(job, explicit: true)
    }

    func cancelDelivery(_ id: UUID) {
        guard !deliveriesInFlight.contains(id), deliveryJobs[id] != nil else { return }
        do {
            try delivery.forget(id)
            deliveryJobs[id] = nil
            clearDeliveryNoticeIfResolved()
        } catch { reportError(error) }
    }

    private func clearDeliveryNoticeIfResolved() {
        if deliveryJobs.isEmpty, appState.statusBannerMessage?.hasPrefix("存档已保留，投递暂停") == true {
            appState.statusBannerMessage = nil
        }
    }

    private func schedule(_ job: DeliveryJob, explicit: Bool = false) {
        guard deliveriesInFlight.insert(job.id).inserted else { return }
        deliveryJobs[job.id] = job
        appState.activeInboxPreprocessCount += 1
        Task {
            defer {
                deliveriesInFlight.remove(job.id)
                appState.activeInboxPreprocessCount = max(0, appState.activeInboxPreprocessCount - 1)
            }
            switch await delivery.submit(job, explicit: explicit) {
            case .success(let urls):
                deliveryJobs[job.id] = nil
                clearDeliveryNoticeIfResolved()
                if appState.lastSavedVaultURL == job.vault {
                    appState.lastSavedInboxURL = urls.first
                    if !urls.isEmpty { showRouteToast("已投递 \(urls.count) 个音频文件") }
                }
            case .failure(let error):
                deliveryJobs[job.id]?.failure = error.localizedDescription
                if appState.lastSavedVaultURL == job.vault {
                    appState.statusBannerMessage = "存档已保留，投递暂停。请在待处理中查看原因。"
                }
            }
        }
    }

    func retryRecovery() {
        if recoveryIssues[delivery.root] != nil { restoreDeliveries() }
        recoverOrphanedTempRecordings(legacyDirectory: pendingLegacyDirectory)
    }

    func recoverOrphanedTempRecordings(legacyDirectory: URL = FileManager.default.temporaryDirectory) {
        guard !appState.isDiagnosticSession else { return }
        pendingLegacyDirectory = legacyDirectory
        guard !recoveryInProgress else { rescanNeeded = true; return }
        recoveryInProgress = true
        let spec = appState.outputSpec
        Task {
            defer { finishRecovery() }
            let (clips, failures) = await Task.detached(priority: .utility) { [archiver] in
                var issues: [URL: String] = [:]
                var recovered: [(RecoveredRecording, String)] = []
                do {
                    let items = try archiver.recoverRecordings(onIssue: { directory, error in
                        issues[directory] = error.localizedDescription
                    })
                    for clip in items {
                        do {
                            let duration = Self.durationText(try RecordingRecovery.verify(clip.url))
                            recovered.append((clip, duration))
                        } catch {
                            archiver.release(clip.url)
                            issues[clip.url.deletingLastPathComponent()] = error.localizedDescription
                        }
                    }
                } catch { issues[archiver.recoveryRoot] = error.localizedDescription }
                let fm = FileManager.default
                do {
                    let legacy = try fm.contentsOfDirectory(at: legacyDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
                    for url in legacy where url.lastPathComponent.hasPrefix("EchoVault_Temp_") && url.pathExtension == "m4a" {
                        do {
                            let duration = Self.durationText(try RecordingRecovery.verify(url, fullDecode: true))
                            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
                            recovered.append((RecoveredRecording(url: url, recordingDate: date, spec: spec,
                                                                 quickSaveDirectory: nil), duration))
                        } catch { issues[url] = "旧版录音无法确认完整性。\(error.localizedDescription)" }
                    }
                } catch { issues[legacyDirectory] = error.localizedDescription }
                return (recovered, issues)
            }.value
            var issues = failures
            var saved = 0
            for (clip, duration) in clips {
                let legacy = clip.url.lastPathComponent.hasPrefix("EchoVault_Temp_")
                let key = legacy ? clip.url : clip.url.deletingLastPathComponent()
                let original = clip.quickSaveDirectory ?? clip.intent?.vaultRootURL
                let target = original.map { "\n原目标  \($0.path)" } ?? ""
                if let warning = clip.warning {
                    issues[key] = "可读时长 \(duration) · \(warning)" + target
                    archiver.release(clip.url)
                    continue
                }
                if clip.intent?.requiresExplicitSave == true {
                    issues[key] = "可读时长 \(duration) · 等待手动确认保存位置" + target
                    archiver.release(clip.url)
                    continue
                }
                do {
                    if let directory = clip.quickSaveDirectory {
                        _ = try await quickSave(clip.url, to: directory, date: clip.recordingDate, topic: "随手存",
                                                duration: duration, spec: clip.spec)
                    } else {
                        var draft = makeDraft(topic: "自动恢复录音")
                        draft.category = "自动紧急保存"
                        draft.deliverToInbox = false
                        if let intent = clip.intent {
                            draft = intent
                            guard draft.vaultRootURL.standardizedFileURL.path == appState.vaultRootURL.standardizedFileURL.path else {
                                throw DeliveryFailure("存档位置已变化，请手动选择位置。")
                            }
                        }
                        _ = try await performArchive(url: clip.url, draft: draft, date: clip.recordingDate,
                                                     duration: duration, spec: clip.spec, automatic: true, recovered: true).get()
                    }
                    saved += 1
                } catch {
                    archiver.release(clip.url)
                    issues[key] = "可读时长 \(duration) · \(error.localizedDescription)" + target
                }
            }
            recoveryIssues = issues.merging(recoveryIssues.filter { $0.key == delivery.root }) { first, _ in first }
            if saved > 0 { showRouteToast("已自动找回并存储 \(saved) 段录音") }
        }
    }

    private func finishRecovery() {
        recoveryInProgress = false
        needsRecovery = !recoveryIssues.isEmpty
        if needsRecovery {
            appState.statusBannerMessage = "有 \(recoveryIssues.count) 项待恢复，请查看待处理列表。"
        } else if appState.statusBannerMessage?.contains("项待恢复") == true {
            appState.statusBannerMessage = nil
        }
        if rescanNeeded { rescanNeeded = false; retryRecovery() }
        else if restoreAfterScan {
            restoreAfterScan = false
            restoreDeliveries()
        }
    }

    private func chooseDestination() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "选择保存位置"
        panel.prompt = "仅在本机保存"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func reportError(_ error: Error) {
        appState.statusBannerMessage = error.localizedDescription
        guard !sleeping, !terminating else { return }
        let alert = NSAlert(error: error)
        alert.runModal()
    }

    func canRelocate(_ key: URL) -> Bool {
        key.deletingLastPathComponent().standardizedFileURL.path == archiver.recoveryRoot.standardizedFileURL.path &&
            UUID(uuidString: key.lastPathComponent) != nil
    }

    func relocateRecording(_ key: URL) {
        guard !recoveryInProgress, canRelocate(key), let directory = chooseDestination(),
              recoveryIssues[key] != nil, !recoveryInProgress else { return }
        recoveryInProgress = true
        Task {
            defer { finishRecovery() }
            do {
                let (recording, exports) = try await Task.detached(priority: .userInitiated) { [archiver] () throws -> (RecoveredRecording?, [URL]) in
                    try AudioFileArchiver.validateDestination(directory, recoveryRoot: archiver.recoveryRoot)
                    do {
                        guard let item = try archiver.recoverSingle(in: key) else { throw RecoveryError.alreadyRecording }
                        return (item, [])
                    } catch RecoveryError.missingMetadata, RecoveryError.tailOnly {
                        return (nil, try RecordingRecovery.exportFiles(key, to: directory))
                    } catch DecodingError.dataCorrupted, DecodingError.keyNotFound,
                            DecodingError.typeMismatch, DecodingError.valueNotFound {
                        return (nil, try RecordingRecovery.exportFiles(key, to: directory))
                    }
                }.value
                let files: [URL]
                if let item = recording {
                    defer { archiver.release(item.url) }
                    let duration = await Task.detached { (try? RecordingRecovery.verify(item.url)).map(Self.durationText) }.value
                    files = [try await quickSave(item.url, to: directory, date: item.recordingDate,
                        topic: item.warning == nil ? "手动恢复" : "部分保全", duration: duration ?? "", spec: item.spec)]
                    recoveryIssues[key] = nil
                } else {
                    files = exports
                    let list = files.map(\.lastPathComponent).joined(separator: "、")
                    recoveryIssues[key] = "已导出 \(list)。原始文件仍保留，请核对内容，备用片段可能重叠或不完整。"
                }
                NSWorkspace.shared.activateFileViewerSelecting(files)
            } catch {
                recoveryIssues[key] = error.localizedDescription
                reportError(error)
            }
        }
    }

    private func resetIdleUI() {
        appState.isStartingRecording = false
        appState.captureWarning = nil
        isRebuildingAudioGraph = false
        deviceMonitor.updateFlags(isRecording: false)
        appState.phase = .idle
        appState.elapsedSeconds = 0
        appState.micLevel = 0
        appState.systemLevel = 0
        appState.resetAudibility()
        deviceMonitor.refreshRouteNow()
    }

    private func showRouteToast(_ message: String) {
        appState.routeToastMessage = message
        routeToastDismissTask?.cancel()
        routeToastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled {
                self?.appState.routeToastMessage = nil
            }
        }
    }

    // MARK: - Sleep, logout and termination

    private func registerTerminationProtection() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in self?.prepareForSleep() }
            .store(in: &cancellables)
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.sleeping = false }
            .store(in: &cancellables)
        workspace.publisher(for: NSWorkspace.willPowerOffNotification)
            .sink { [weak self] _ in self?.beginInterruption("关机自动保存") }
            .store(in: &cancellables)
    }

    func prepareForSleep() {
        sleeping = true
        beginInterruption("睡眠自动保存")
    }

    private func beginInterruption(_ topic: String) {
        cancelStartAndStop(topic)
        // No main-thread joins. The audio session queue has already received
        // the stop request, even if the system suspends before this task runs.
        if let sheet = saveWindowController {
            Task { _ = await sheet.commitImmediatelyAndClose() }
        }
    }

    private func cancelStartAndStop(_ topic: String) {
        permissionRequest = nil
        appState.isStartingRecording = false
        discardAuth.cancel()
        if activeRecordingSessionID != nil { stopRecording() }
        if pendingStop?.interruption == nil { pendingStop?.interruption = topic }
    }

    func requestTermination(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !appState.isDiagnosticSession else { return .terminateNow }
        guard !terminating else { return .terminateLater }
        terminating = true
        cancelStartAndStop("退出自动保存")
        guard stopTask != nil || discardTask != nil || saveWindowController != nil else { return .terminateNow }
        let request = UUID()
        terminationID = request
        Task {
            let saved = await prepareForTermination()
            guard terminationID == request else { return }
            terminationID = nil
            terminating = saved
            if !saved { appState.statusBannerMessage = "录音仍需确认，已取消退出。请打开待处理列表。" }
            sender.reply(toApplicationShouldTerminate: saved)
            if !saved && !sleeping && !appState.privacyMode {
                if let sheet = saveWindowController { sheet.bringToFront() }
                else { showPendingItems() }
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(25))
            guard terminationID == request else { return }
            terminationID = nil
            terminating = false
            appState.statusBannerMessage = "录音仍在保存，本次退出已取消。"
            sender.reply(toApplicationShouldTerminate: false)
        }
        return .terminateLater
    }

    private var terminationID: UUID?

    func prepareForTermination() async -> Bool {
        cancelStartAndStop("退出自动保存")
        if let task = stopTask { return await task.value }
        if let task = discardTask { return await task.value }
        if let sheet = saveWindowController { return await sheet.commitImmediatelyAndClose() }
        return true
    }
}
