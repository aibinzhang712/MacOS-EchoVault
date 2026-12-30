// Compile with -D AUDIO_INTEGRITY and the lifecycle fixtures. All media is synthesized.
import AVFoundation
import Foundation

@main
enum AudioIntegrity {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func require(_ ok: Bool, _ message: @autoclosure () -> String) throws {
        if !ok { throw Failure(message()) }
    }

    static let step = 4_800
    static let rate = 48_000.0

    // Two independent marker sequences. The pair cannot repeat within any clip.
    static func frequency(_ marker: Int, _ channel: Int) -> Double {
        let index = channel == 0 ? 9 + (marker * 7 % 47) : 60 + (marker * 11 % 53)
        return Double(index) * 50
    }

    static func wave(_ hz: Double) -> [Float] {
        let phase = 2 * Double.pi * hz / rate
        return (0..<step).map { Float(0.24 * sin(Double($0) * phase)) }
    }

    static func amplitude(_ data: UnsafeMutablePointer<Float>, _ start: Int, _ hz: Double) -> Double {
        // 20 ms gives integer cycles for all 50 Hz grid frequencies.
        let phase = 2 * Double.pi * hz / rate
        var x = 0.0, y = 0.0
        for j in 0..<960 {
            let value = Double(data[start + j])
            x += value * cos(Double(j) * phase)
            y += value * sin(Double(j) * phase)
        }
        return hypot(x, y) / 480
    }

    static func verify(_ url: URL, count: Int, lost: Int, split: Bool, holes: Set<Int>) throws {
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.channelCount == 2, file.processingFormat.sampleRate == rate,
              let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw Failure("Wrong output format")
        }
        try file.read(into: pcm)
        let n = Int(pcm.frameLength)
        try require(abs(n - count * step) < 4_096, "Unexpected decoded length \(n)")
        guard let samples = pcm.floatChannelData else { throw Failure("No decoded PCM") }
        // Allow AAC priming only once, at the very beginning. Do not realign later
        // markers independently, as that could hide dropped or duplicated audio.
        let l = samples[0], r = samples[1]
        var origin = lost * step
        while origin < n && abs(l[origin]) < 0.075 { origin += 1 }
        let delay = origin - lost * step
        try require(delay < 4_096, "Missing initial tone, delay \(delay)")
        for i in 0..<count {
            let start = delay + i * step + 1_920
            try require(start + 960 <= n, "Marker \(i) beyond decoded audio")
            let a = frequency(i, 0), b = frequency(i, 1)
            let left = amplitude(l, start, a), right = amplitude(r, start, b)
            if i < lost {
                try require(left < 0.015 && right < 0.015, "Overflow changed the timeline at marker \(i)")
            } else {
                try require(left > 0.135, "Left marker \(i) missing, amplitude \(left)")
                try require(holes.contains(i) ? right < 0.015 : right > 0.135,
                            "Wrong right marker \(i), amplitude \(right)")
            }
            try require(amplitude(l, start, b) < 0.035 && amplitude(r, start, a) < 0.035,
                        "Channel crossover at marker \(i) in \(split ? "split" : "stereo")")
        }
        print("[PASS] \(count * 100) ms, \(count) ordered marker pairs, delay \(delay), overflow \(lost * step), missing system slots \(holes.sorted())")
    }

    static func backlog(_ root: URL, count: Int, split: Bool = false, holes: Set<Int> = [],
                        blocked: Bool = false, blockTail: Bool = false) throws {
        let pipe = WriterPipelineState()
        pipe.resetForNewSession(smartAGC: false, builtInSpeaker: false)
        let archiver = AudioFileArchiver(recoveryRoot: root)
        // Calendar values many years apart must never influence the sample cursor.
        let date = Date(timeIntervalSince1970: count % 2 == 0 ? 0 : 4_102_444_800)
        let stream = try archiver.beginSession(spec: split ? .hdStereo : .naturalStereo, recordingDate: date)
        let folder = stream.deletingLastPathComponent().appendingPathComponent("Backlog")
        if blocked { try Data([7]).write(to: folder) }
        let recent = stream.deletingLastPathComponent().appendingPathComponent(CrashTail.name)
        if blockTail { try Data([3, 5, 7]).write(to: recent) }
        pipe.attachTail(to: stream)
        let anchor = CaptureClock.frame(CaptureClock.now) - Int64(count * step + 24_000)
        let silence = [Float](repeating: 0, count: step)
        for i in 0..<count {
            let time = Double(anchor + Int64(i * step)) / rate
            let a = wave(frequency(i, 0)), b = wave(frequency(i, 1))
            // Still hundreds of times faster than hardware, but leave the IO
            // worker some CPU when the synthetic backlog exceeds RAM capacity.
            if !blocked && count > 1200 && i % 10 == 0 { Thread.sleep(forTimeInterval: 0.002) }
            pipe.micRingBuffer.write(split ? a : silence, count: step, at: time)
            if !holes.contains(i) {
                pipe.systemRingBuffer.write(split ? b : a, right: b, count: step, at: time)
            }
        }
        if blocked {
            let deadline = CaptureClock.now + 3
            while !pipe.systemRingBuffer.statistics.spoolUnavailable && CaptureClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        let lost = blocked ? max(0, count - 1200) : 0
        let stats = pipe.systemRingBuffer.statistics
        if blocked {
            try require(stats.spoolUnavailable && stats.spooled == 0, "Invalid spool used")
            let bytes = try Data(contentsOf: folder)
            try require(bytes == Data([7]), "Blocked path overwritten")
            print("    disk unavailable, RAM fallback, expected lost markers \(lost)")
        } else if count > 1200 {
            print("    spooled \(stats.spooled), unavailable \(stats.spoolUnavailable), overflow \(stats.overflow)")
            try require(stats.spooled > 0, "No disk offload")
        }
        try require(stats.overflow == Int64(lost * step), "Wrong overflow \(stats.overflow)")
        try require(pipe.micRingBuffer.statistics.firstFrame == anchor, "Clock mapping changed")
        try archiver.writerQueue.sync {
            for _ in 0..<(count / 40 + 14) {
                let tick = pipe.drain(into: archiver, final: false)
                if let error = tick.error { throw error }
                try require(tick.backupUnavailable == blockTail, "Incorrect backup availability")
            }
            try require(pipe.micRingBuffer.availableToRead == 0 && pipe.systemRingBuffer.availableToRead == 0,
                        "Writer failed to catch up without final drain")
            let tail = pipe.drain(into: archiver, final: true)
            if let error = tail.error { throw error }
            pipe.finishReport(archiver)
        }
        let final = pipe.systemRingBuffer.statistics
        try require(final.padded == Int64((lost + holes.count) * step) && final.late == 0 && final.driftTrim == 0,
                    "Unexpected padding \(final.padded), late \(final.late), trim \(final.driftTrim)")
        guard let url = archiver.finalizeTempFile() else { throw Failure("Unable to finalize") }
        try require((archiver.warning(for: url) != nil) == (lost > 0), "Wrong partial-save classification \(archiver.warning(for: url) ?? "none") mic \(pipe.micRingBuffer.statistics) system \(final)")
        try verify(url, count: count, lost: lost, split: split, holes: holes)
        if blockTail {
            let existing = try Data(contentsOf: recent)
            try require(existing == Data([3, 5, 7]), "Unexpected overwrite of existing journal")
            print("[PASS] unavailable crash backup flagged, main recording intact and original preserved")
        }
        try archiver.discardFile(at: url).get()
        if !blocked { try require(!FileManager.default.fileExists(atPath: folder.path), "Spool leaked after discard") }
    }

    static func exactRing() throws {
        let rb = RingBuffer(capacity: 8_192, stereo: true)
        let base = CaptureClock.frame(CaptureClock.now) - 24_000
        var offset = 0
        for n in [2_200, 480, 7_902, 5_599] {
            let a = (0..<n).map { Float(offset + $0 + 1) }
            let b = a.map { -$0 }
            rb.write(a, right: b, count: n, at: Double(base + Int64(offset)) / rate)
            offset += n
        }
        let lost = offset - rb.capacity
        var l = [Float](repeating: 42, count: offset + 188)
        var r = l
        let count = rb.read(into: &l, right: &r, count: offset + 188, at: base)
        try require(count == rb.capacity, "Wrong stereo count")
        for i in l.indices {
            let expected = i < lost || i >= offset ? Float(0) : Float(i + 1)
            try require(l[i] == expected && r[i] == -expected, "Misaligned stereo sample \(i)")
        }
        try require(rb.statistics.padded == Int64(lost + 188), "Incorrect stereo zero padding")
        rb.reset()
        rb.noteCallback(failed: true)
        try require(rb.statistics.lastFrame == 0 && rb.statistics.lastError > 0 &&
                    rb.statistics.received == 0 && rb.statistics.failures == 1, "Invalid callback counted as audio")
        print("[PASS] exact stereo sample identity, wraparound, padding, callback errors")
    }

    static func health(_ route: AudioRouteInfo) throws {
        func attempt(_ at: Double, failed: Bool = false) -> CaptureAttempt {
            CaptureAttempt(requested: route, effective: route, started: at, error: failed ? "blocked" : nil)
        }
        var mic = InputRecovery(), tap = InputRecovery()
        var frame = RingBuffer.Statistics()
        let t = CaptureClock.now
        mic.began(attempt(t))
        tap.began(attempt(t))
        frame.lastFrame = t - 0.25
        mic.observe(frame, at: t, quiet: false)
        try require(!mic.confirmed && !tap.confirmed, "Stale frame confirmed startup")
        frame.lastFrame = t + 0.1
        mic.observe(frame, at: t + 0.1, quiet: false)
        tap.observe(frame, at: t + 0.1, quiet: false)
        try require(mic.confirmed && tap.confirmed, "Valid startup not confirmed")
        tap.observe(frame, at: t + 2, quiet: true)
        try require(tap.interruptedAt == nil && tap.retryAt.isInfinite, "Idle playback retried")
        tap.observe(frame, at: t + 2.1, quiet: false)
        try require(!tap.confirmed && tap.interruptedAt != nil && mic.confirmed, "System loss hidden by mic")
        mic.observe(frame, at: t + 2.1, quiet: false)
        try require(!mic.confirmed && mic.interruptedAt != nil, "Both sources did not enter recovery")
        for i in 0..<8 {
            tap.began(attempt(t, failed: true))
            let delay = tap.retryAt - CaptureClock.now
            try require(delay > 0 && delay <= 15.01 && tap.failures == i + 2, "Missing retry backoff \(i)")
        }
        let recovered = t + 5
        tap.began(attempt(recovered))
        tap.observe(frame, at: recovered, quiet: false)
        try require(!tap.confirmed && tap.interruptedAt != nil, "Restart call mistaken for recovery")
        frame.lastFrame = recovered + 0.05
        tap.observe(frame, at: recovered + 0.1, quiet: false)
        try require(tap.confirmed && tap.failures == 0 && !mic.confirmed, "Single-source recovery failed")
        mic.began(attempt(recovered))
        mic.observe(frame, at: recovered + 0.1, quiet: false)
        try require(mic.confirmed && mic.interruptedAt == nil && tap.interruptedAt == nil, "Recovery did not clear")
        print("[PASS] stale start, quiet system, one and two channel failures, retry backoff, independent recovery")
    }

    @MainActor static func session(_ root: URL) async throws {
        let state = AppState(root: root)
        state.deliverToInbox = false
        let recorder = RecordingCoordinator(appState: state, archiver: AudioFileArchiver(recoveryRoot: root.appendingPathComponent("Recovery")))
        try health(state.currentRoute)
        recorder.startRecording()
        try require(state.isStartingRecording && !state.phase.isRecording, "Premature recording feedback")
        let desired = AudioRouteInfo(inputDeviceID: 17, outputDeviceID: 18, inputName: "Mic 2", outputName: "Tap 2",
            inputKind: .usbAudio, outputKind: .usbAudio, inputSampleRate: rate, outputSampleRate: rate,
            inputChannelCount: 1, outputChannelCount: 2)
        recorder.deviceMonitor.onRouteChanged?(desired)
        try await LifecycleTests.wait(for: "confirmed synthetic route") {
            state.phase.isRecording && state.currentRoute == desired && state.meterPairs.count > 2
        }
        let pairs = state.meterPairs
        try require(zip(pairs, pairs.dropFirst()).allSatisfy { $0.0.2 < $0.1.2 }, "Duplicate meter pair")
        try require(pairs.contains { $0.0 > 0.1 && $0.1 > 0.1 }, "Missing paired levels")
        recorder.requestDiscardActiveRecording(from: .popover)
        try require(await recorder.prepareForTermination(), "Failed to stop after route replacement")
        try require(!state.phase.isRecording && !state.isStartingRecording, "Stale startup callback")
        print("[PASS] real coordinator, startup route replay, first-frame confirmation, \(pairs.count) paired level samples")
    }

    static func main() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("EchoVault-Audio-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try exactRing()
            for count in [3, 10, 50, 119, 120, 123, 300, 600, 603, 900, 1800] { try backlog(root, count: count) }
            try backlog(root, count: 603, blocked: true)
            try backlog(root, count: 1203, blocked: true)
            try backlog(root, count: 10, blockTail: true)
            try backlog(root, count: 10, split: true, holes: [0, 1, 5, 6])
            try backlog(root, count: 100, split: true, holes: [9, 20, 33, 34, 35, 51])
            try await session(root.appendingPathComponent("session", isDirectory: true))
            print("[PASS] audio integrity")
        } catch {
            fputs("[FAIL] audio integrity: \(error)\n", stderr)
            exit(1)
        }
    }
}
