// Compile with -D AUDIO_INTEGRITY -D CAPTURE_FAILURE and scripts/lifecycle_test.swift.
// No device monitor is started. All input, authentication and UI actions are simulated.
import AVFoundation
import Foundation
import os

private enum Source: CaseIterable, Hashable, Sendable { case mic, system }

private enum SyntheticCapture {
    enum Failure: Error { case disconnected }
    enum Mode: Sendable { case signal, silence, disconnected }
    struct Input: Sendable {
        var mode = Mode.signal
        var attempts = 0
        var failuresRemaining = 0
        var ring: RingBuffer?
        var cursor: Int64 = 0
    }
    static let inputs = OSAllocatedUnfairLock(initialState: [Source: Input]())

    static func reset() { inputs.withLock { $0.removeAll() } }
    static func attempts(_ key: Source) -> Int { inputs.withLock { $0[key]?.attempts ?? 0 } }
    static func configure(_ key: Source, _ mode: Mode, failNext: Int = 0) {
        inputs.withLock { storage in
            storage[key, default: Input()].mode = mode
            storage[key, default: Input()].failuresRemaining = failNext
        }
    }

    static func start(_ key: Source, ring: RingBuffer) throws {
        try inputs.withLock { storage in
            var input = storage[key] ?? Input()
            defer { storage[key] = input }
            input.attempts += 1
            if input.failuresRemaining > 0 {
                input.failuresRemaining -= 1
                throw Failure.disconnected
            }
            input.cursor = CaptureClock.frame(CaptureClock.now)
            input.ring = ring
        }
    }

    static func stop(_ key: Source, ring: RingBuffer) {
        inputs.withLock { storage in
            if storage[key]?.ring === ring { storage[key]?.ring = nil }
        }
    }

    // The caller is the only producer. No free-running callbacks survive a scenario.
    static func pulse() {
        let frame = CaptureClock.frame(CaptureClock.now)
        inputs.withLock { storage in
            for key in Source.allCases {
                guard var input = storage[key], let ring = input.ring, input.mode != .disconnected else { continue }
                let count = Int(frame - input.cursor)
                guard count > 0 else { continue }
                let start = Double(input.cursor) / CaptureClock.sampleRate
                let frequency = key == .mic ? 440.0 : 660.0
                var samples = [Float](repeating: 0, count: count)
                if input.mode == .signal {
                    let phase = 2 * Double.pi * frequency / CaptureClock.sampleRate
                    let offset = Int(input.cursor % 48_000)
                    for i in samples.indices { samples[i] = Float(sin(Double(i + offset) * phase) * 0.2) }
                }
                if key == .mic { ring.write(samples, count: count, at: start) }
                else { ring.write(samples, right: samples, count: count, at: start) }
                input.cursor = frame
                storage[key] = input
            }
        }
    }
}

final class MicCaptureEngine: Sendable {
    let activeDeviceUID: String? = nil
    private let ring: RingBuffer
    init(ringBuffer: RingBuffer) { ring = ringBuffer }
    func start(preferBuiltInOverBluetooth: Bool) throws { try SyntheticCapture.start(.mic, ring: ring) }
    func stop() { SyntheticCapture.stop(.mic, ring: ring) }
}

final class SystemAudioTap: Sendable {
    private let ring: RingBuffer
    init(stereoRingBuffer: RingBuffer) { ring = stereoRingBuffer }
    func start() throws { try SyntheticCapture.start(.system, ring: ring) }
    func stop() { SyntheticCapture.stop(.system, ring: ring) }
}

/// Deliberately deliver an approval even after cancellation to exercise session identity checks.
@MainActor final class DiscardAuthService {
    private var reply: CheckedContinuation<DiscardAuthOutcome, Never>?
    private(set) var cancellations = 0
    var isAuthenticating: Bool { reply != nil }
    func authenticate(surface: DiscardAuthSurface, reason: String) async -> DiscardAuthOutcome {
        await withCheckedContinuation { reply = $0 }
    }
    func cancel() { if isAuthenticating { cancellations += 1 } }
    func resolve(_ result: DiscardAuthOutcome) {
        let pending = reply
        reply = nil
        pending?.resume(returning: result)
    }
}

@main @MainActor
enum CaptureFailureTests {
    static func require(_ ok: Bool, _ message: String) throws { try LifecycleTests.require(ok, message) }

    static func drive(_ description: String, timeout: Double = 5, until ready: () -> Bool) async throws {
        let deadline = CaptureClock.now + timeout
        while !ready() {
            try require(CaptureClock.now < deadline, "Timeout waiting for \(description)")
            SyntheticCapture.pulse()
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    static func feed(_ seconds: Double) async throws {
        let deadline = CaptureClock.now + seconds
        try await drive("simulated samples") { CaptureClock.now >= deadline }
    }

    static func fixture(_ folder: URL) async throws -> (AppState, RecordingCoordinator) {
        SyntheticCapture.reset()
        let legacy = folder.appendingPathComponent("legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let state = AppState(root: folder)
        let archiver = AudioFileArchiver(recoveryRoot: folder.appendingPathComponent("Recovery", isDirectory: true))
        let recorder = RecordingCoordinator(appState: state, archiver: archiver)
        recorder.recoverOrphanedTempRecordings(legacyDirectory: legacy)
        try await drive("isolated recovery scan") { !recorder.recoveryInProgress }
        try require(!recorder.needsRecovery, "Nonempty recovery fixture")
        return (state, recorder)
    }

    static func partial(_ state: AppState, _ recorder: RecordingCoordinator) throws -> URL {
        try require(state.hasPendingArchiveWindow && state.requiresExplicitSave, "Partial clip accepted automatically")
        try require(state.presentedWarning != nil && state.presentedDraft?.deliverToInbox == false,
                    "Missing partial warning or delivery enabled")
        try require(state.lastSavedVaultURL == nil && recorder.deliveryJobs.isEmpty &&
                    LifecycleTests.recordings(in: state.inboxRootURL).isEmpty, "Unexpected delivery")
        let ready = LifecycleTests.recordings(in: recorder.archiver.recoveryRoot).filter { $0.lastPathComponent == "ready.m4a" }
        guard ready.count == 1, let url = ready.first else { throw LifecycleTests.Failure(message: "Missing partial media") }
        return url
    }

    static func silentInput(_ root: URL) async throws {
        let (state, recorder) = try await fixture(root)
        for input in Source.allCases { SyntheticCapture.configure(input, .silence) }
        recorder.startRecording()
        try await LifecycleTests.wait(for: "both input starts") { SyntheticCapture.attempts(.system) == 1 }
        try await Task.sleep(for: .milliseconds(220))
        try require(state.isStartingRecording && !state.phase.isRecording && state.meterPairs.isEmpty,
                    "No samples were mistaken for a started recording")
        try await feed(2.5)
        try require(state.phase.isRecording && state.captureWarning == nil && state.elapsedSeconds > 2,
                    "Zero-valued frames were treated as a device failure")
        try require(SyntheticCapture.attempts(.mic) == 1 && SyntheticCapture.attempts(.system) == 1,
                    "Legitimate silence caused a device restart")
        try require(!state.meterPairs.isEmpty && state.meterPairs.allSatisfy { $0.0 == 0 && $0.1 == 0 },
                    "Nonzero meter for silent input")
        recorder.requestDiscardActiveRecording(from: .popover)
        try require(await recorder.prepareForTermination(), "Synthetic discard failed")
        print("[PASS] withheld startup frames, 2.5 s zero-valued PCM without retries")
    }

    private static func sourceFailure(_ root: URL, failed: Source) async throws {
        let good: Source = failed == .mic ? .system : .mic
        let label = failed == .mic ? "麦克风" : "系统音频"
        let healthy = failed == .mic ? 1 : 0
        let (state, recorder) = try await fixture(root)
        recorder.startRecording()
        try await drive("two audible channels") { state.micLevel > 0.1 && state.systemLevel > 0.1 }
        try await feed(0.45)
        SyntheticCapture.configure(failed, .disconnected, failNext: 2)
        try await drive("isolated loss") { state.captureWarning?.contains(label) == true }
        func level(_ source: Source) -> Float { source == .mic ? state.micLevel : state.systemLevel }
        try require(state.phase.isRecording && level(good) > 0.1 && level(failed) < 0.02,
                    "Dropout masked or other source stopped")
        try await drive("two failed retries") { SyntheticCapture.attempts(failed) >= 3 }
        try require(state.captureWarning != nil && SyntheticCapture.attempts(good) == 1, "Healthy source restarted")
        SyntheticCapture.configure(failed, .signal)
        try await drive("recovery after failed restarts") {
            SyntheticCapture.attempts(failed) >= 4 && state.captureWarning == nil && level(failed) > 0.1
        }
        try await feed(0.4)
        try require(SyntheticCapture.attempts(good) == 1 && state.phase.isRecording, "Healthy source replaced")
        recorder.stopAndPresentNamingWindow()
        try await drive("interrupted recording retained") { !state.isFinishingRecording }
        let url = try partial(state, recorder)
        let file = try AVAudioFile(forReading: url)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw LifecycleTests.Failure(message: "No decode buffer")
        }
        try file.read(into: pcm)
        let n = Int(pcm.frameLength)
        guard n > 4 * 48_000, pcm.format.channelCount == 2, let channels = pcm.floatChannelData else {
            throw LifecycleTests.Failure(message: "Truncated partial recording")
        }
        func peak(_ channel: Int, at start: Int) -> Float {
            (start..<(start + 4800)).reduce(Float(0)) { max($0, abs(channels[channel][$1])) }
        }
        for frame in [9_600, n - 14_400] {
            try require(peak(0, at: frame) > 0.1 && peak(1, at: frame) > 0.1, "Lost beginning or recovered tail")
        }
        try require(peak(healthy, at: n / 2) > 0.1 && peak(1 - healthy, at: n / 2) < 0.02, "Wrong mid-call tracks")
        for sample in stride(from: 4800, to: n - 9600, by: 4800) {
            try require(peak(healthy, at: sample) > 0.1, "Healthy track gap at \(sample)")
        }
        print("[PASS] \(failed) dropout, two failed retries, fourth start restored \(failed), decoded \(good) continuity")
    }

    static func authorization(_ root: URL) async throws {
        let (state, recorder) = try await fixture(root)
        state.requireAuthToDiscard = true
        var discards = 0
        recorder.onDidDiscardRecording = { discards += 1 }
        recorder.startRecording()
        try await drive("first account-free session") { state.micLevel > 0.1 && state.systemLevel > 0.1 }
        recorder.requestDiscardActiveRecording(from: .popover)
        try await drive("deferred approval") { recorder.discardAuth.isAuthenticating }
        try await feed(0.15)
        recorder.stopAndQuickSave()
        try await drive("first quick save") { !state.isFinishingRecording }
        try require(recorder.discardAuth.cancellations > 0, "Stop did not cancel pending approval")
        let previous = LifecycleTests.recordings(in: state.quickSaveRootURL!)
        try require(previous.count == 1, "First recording was lost")
        recorder.startRecording()
        try await drive("second session") { state.phase.isRecording && state.micLevel > 0.1 }
        recorder.discardAuth.resolve(.authenticated)
        try await drive("late approval rejected") { state.routeToastMessage?.contains("状态已变更") == true }
        try require(state.phase.isRecording && discards == 0, "Old approval discarded new session")
        for outcome in [DiscardAuthOutcome.cancelled, .failed("fixture error"), .authenticated] {
            recorder.requestDiscardActiveRecording(from: .island)
            try await drive("auth request") { recorder.discardAuth.isAuthenticating }
            recorder.discardAuth.resolve(outcome)
            try await feed(0.08)
            if outcome != .authenticated { try require(state.phase.isRecording && discards == 0, "Discarded without approval") }
        }
        try await drive("authorized discard") { !state.isFinishingRecording && discards == 1 }
        try require(!state.phase.isRecording && FileManager.default.fileExists(atPath: previous[0].path),
                    "Authorization affected another clip")
        print("[PASS] late approval scoped to original session, cancellation, failed and successful approval")
    }

    static func dualFailure(_ root: URL) async throws {
        let (state, recorder) = try await fixture(root)
        recorder.startRecording()
        try await drive("audible pre-disconnect interval") { state.micLevel > 0.1 && state.systemLevel > 0.1 }
        try await feed(0.48)
        let disconnectedAt = CaptureClock.now
        for input in Source.allCases { SyntheticCapture.configure(input, .disconnected, failNext: 99) }
        try await drive("both sources interrupted") { state.captureWarning?.contains("麦克风和系统音频") == true }
        try require(state.phase.isRecording, "Double failure skipped grace period")
        try await drive("watchdog stop", timeout: 13) { !state.phase.isRecording && !state.isFinishingRecording }
        let elapsed = CaptureClock.now - disconnectedAt
        try require(elapsed >= 9.6 && SyntheticCapture.attempts(.mic) >= 3 && SyntheticCapture.attempts(.system) >= 3,
                    "Insufficient grace or no retry")
        let url = try partial(state, recorder)
        let duration = try RecordingRecovery.verify(url)
        try require(duration > 0.4 && duration < 2, "Double dropout created a long silent tail of \(duration)s")
        print("[PASS] lost both sources, stopped after \(elapsed)s, playable partial duration \(duration)s")
    }

    static func main() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("EchoVault-Failure-\(UUID())", isDirectory: true)
        defer {
            SyntheticCapture.reset()
            try? FileManager.default.removeItem(at: root)
        }
        do {
            try await silentInput(root.appendingPathComponent("silent"))
            try await sourceFailure(root.appendingPathComponent("system"), failed: .system)
            try await sourceFailure(root.appendingPathComponent("mic"), failed: .mic)
            try await authorization(root.appendingPathComponent("authorization"))
            try await dualFailure(root.appendingPathComponent("dual"))
        } catch {
            fputs("[FAIL] capture failure simulation: \(error)\n", stderr)
            exit(1)
        }
    }
}
