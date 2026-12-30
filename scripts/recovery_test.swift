// xcrun swiftc Sources/Recorder/{AudioFileArchiver,RecordingRecovery,CrashTail,RecoverySplice,RecordingCatalog}.swift scripts/recovery_test.swift -o build/recovery_test
// Only synthetic audio, isolated directories and child processes of this executable are used.
import AVFoundation
import Darwin
import Foundation

@main
enum RecoveryTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static let recordingDate = Date(timeIntervalSince1970: 1_793_175_411)
    private static let framesPerTick = 2_400 // 50 ms at 48 kHz
    private static let ticks = 83
    private enum Interruption: String { case live, stopped, quickSave }

    private static func writeTones(_ archiver: AudioFileArchiver, spec: OutputSpec, count: Int) throws {
        func signal(_ frequency: Float, _ amplitude: Float) -> [Float] {
            (0..<framesPerTick).map { amplitude * sinf(2 * .pi * frequency * Float($0) / 48_000) }
        }
        // Each signal has a whole number of cycles per tick. The louder system left channel
        // also makes it possible to distinguish a recovered split track from a stereo mix.
        let mic = signal(440, 0.12)
        let left = signal(660, 0.4)
        let right = signal(880, 0.04)
        _ = try archiver.beginSession(spec: spec, recordingDate: recordingDate)
        try archiver.writerQueue.sync {
            for _ in 0..<count {
                if let error = archiver.writeAlignedFramesOnWriterQueue(
                    mic: mic, systemLeft: left, systemRight: right, frameCount: framesPerTick
                ) { throw error }
            }
        }
    }

    private static func verifyAudio(_ url: URL, spec: OutputSpec, count: Int, truncated: Bool = false) throws {
        let file = try AVAudioFile(forReading: url)
        let sampleRate: Double = spec == .compactMono ? 24_000 : 48_000
        let expected = count * framesPerTick / (spec == .compactMono ? 2 : 1)
        let channels = spec == .compactMono ? 1 : 2
        guard file.fileFormat.sampleRate == sampleRate,
              file.fileFormat.channelCount == channels,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(expected + 8_192)) else {
            throw Failure("Wrong recovered format for \(spec): \(file.fileFormat)")
        }
        try file.read(into: buffer)
        let decoded = Int(buffer.frameLength)
        // SIGKILL skips flushing the AAC encoder. Allow priming plus one incomplete packet,
        // a small resampling delay and, only in the truncation case, the deliberately damaged packet.
        let tolerance = count == ticks ? 2_112 + 1_024 + 256 + (truncated ? 1_024 : 0) : 1_024
        guard let samples = buffer.floatChannelData,
              decoded > 0, abs(decoded - expected) <= tolerance else {
            throw Failure("\(spec) decoded \(decoded) frames, expected about \(expected)")
        }
        let rms = (0..<channels).map { index -> Float in
            let channel = UnsafeBufferPointer<Float>(start: samples[index], count: decoded)
            return sqrtf(channel.reduce(Float.zero) { $0 + $1 * $1 } / Float(decoded))
        }
        guard rms.allSatisfy({ $0 > 0.035 && $0 < 0.45 }),
              spec != .naturalStereo || rms[0] > 2 * rms[1],
              spec != .hdStereo || rms[1] > 1.2 * rms[0] else {
            throw Failure("Missing or incorrect \(spec) audio, RMS \(rms)")
        }
        print("    Decoded \(spec.rawValue) · \(decoded) frames at \(Int(sampleRate)) Hz · RMS \(rms)")
    }

    private static func requireEmpty(_ root: URL) throws {
        var failure: Error?
        let recordings = try AudioFileArchiver(recoveryRoot: root).recoverRecordings { failure = $0 }
        if let failure { throw failure }
        guard recordings.isEmpty else { throw Failure("Unexpected recovery of an active, saved or discarded recording") }
    }

    private static func interruptWriter(_ root: URL, spec: OutputSpec, at point: Interruption = .live) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--interrupt", root.path, spec.rawValue, point.rawValue]
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGKILL else {
            throw Failure("Child failed to reach simulated interruption (status \(process.terminationStatus))")
        }
    }

    private static func soleStream(_ root: URL) throws -> URL {
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        let streams = (files?.allObjects as? [URL] ?? []).filter {
            let parent = $0.deletingLastPathComponent()
            return UUID(uuidString: parent.lastPathComponent) != nil &&
                parent.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path &&
                ["aac", "adts"].contains($0.pathExtension)
        }
        guard streams.count == 1, let url = streams.first else { throw Failure("Missing or duplicate ADTS stream") }
        return url
    }

    private static func truncateLastPacket(_ root: URL) throws {
        let handle = try FileHandle(forWritingTo: soleStream(root))
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 7 else { throw Failure("ADTS stream is empty") }
        try handle.truncate(atOffset: size - 1)
    }

    private static func recover(
        _ root: URL, spec: OutputSpec, count: Int, blockVault: Bool = false, truncated: Bool = false
    ) throws {
        let archiver = AudioFileArchiver(recoveryRoot: root)
        let recordings = try archiver.recoverRecordings()
        guard recordings.count == 1, let clip = recordings.first,
              clip.spec == spec, clip.recordingDate == recordingDate else {
            throw Failure("Expected one \(spec) recording with the original timestamp, found \(recordings.count)")
        }
        if count == ticks && clip.warning == nil {
            throw Failure("An interrupted live capture must carry an incomplete-recording warning")
        }
        let vault = root.deletingLastPathComponent().appendingPathComponent(blockVault ? "blocked" : "vault")
        if blockVault { try Data().write(to: vault) }
        let request = ArchiveRequest(
            category: "恢复测试", customer: "", topic: spec.rawValue, deliverToInbox: false,
            vaultRootURL: vault, inboxRootURL: vault.appendingPathComponent("inbox"),
            recordingDate: clip.recordingDate, spec: clip.spec
        )
        let result: ArchiveResult
        do {
            result = try archiver.archiveFile(at: clip.url, request: request)
        } catch where blockVault {
            // The next launch must still find this recording and successfully archive its audio.
            return
        }
        guard !blockVault else { throw Failure("Archive unexpectedly succeeded using a file as the vault") }
        if clip.warning != nil {
            let retained = root.appendingPathComponent("原始录音保留")
                .appendingPathComponent(clip.url.deletingLastPathComponent().lastPathComponent + ".aac")
            guard FileManager.default.fileExists(atPath: retained.path) else {
                throw Failure("Archiving a partial recording removed its original stream")
            }
        }
        try verifyAudio(result.vaultFileURL, spec: spec, count: count, truncated: truncated)
    }

    private static func testDraftAndDestination(_ root: URL) throws {
        let archiver = AudioFileArchiver(recoveryRoot: root)
        try writeTones(archiver, spec: .naturalStereo, count: 8)
        guard let url = archiver.finalizeTempFile() else { throw Failure("Missing draft audio") }
        let parent = root.deletingLastPathComponent()
        let draft = RecordingIntent(category: "测试", customer: "示例", topic: "仅存本机",
                                    deliverToInbox: false, preprocessInboxAudio: false,
                                    vaultRootURL: parent.appendingPathComponent("vault"),
                                    inboxRootURL: parent.appendingPathComponent("inbox"),
                                    requiresExplicitSave: true)
        try archiver.saveIntent(draft, for: url)
        let folder = url.deletingLastPathComponent()
        do {
            _ = try archiver.quickSaveFile(at: url, to: folder.appendingPathComponent("不可保存"),
                                          topic: "示例", recordingDate: recordingDate)
            throw Failure("Allowed the session directory to be selected for publication")
        } catch RecoveryError.unsafeDestination {}
        archiver.release(url)
        guard let item = try archiver.recoverSingle(in: folder), item.intent == draft else {
            throw Failure("The local-only draft was lost on recovery")
        }
        try archiver.discardFile(at: item.url).get()
        try requireEmpty(root)
    }

    private static func testRescuedTail(_ root: URL) throws {
        let archiver = AudioFileArchiver(recoveryRoot: root)
        for discard in [true, false] {
            try writeTones(archiver, spec: .naturalStereo, count: 8)
            let channels = [Float](repeating: 0.1, count: framesPerTick)
            let rescued = archiver.writerQueue.sync {
                archiver.markIncomplete("Synthetic interrupted write")
                return archiver.rescueFramesOnWriterQueue(mic: channels, systemLeft: channels,
                                                           systemRight: channels, frameCount: channels.count)
            }
            guard let url = archiver.finalizeTempFile() else { throw Failure("No main audio") }
            let warning = archiver.warning(for: url) ?? "(missing)"
            guard rescued, warning.contains("CAF") else {
                throw Failure("Tail recovery failed, rescued=\(rescued), warning=\(warning)")
            }
            let session = url.deletingLastPathComponent()
            let preserved = root.appendingPathComponent("原始录音保留")
                .appendingPathComponent(session.lastPathComponent + ".caf")
            if discard {
                try archiver.discardFile(at: url).get()
                guard !FileManager.default.fileExists(atPath: preserved.path),
                      !FileManager.default.fileExists(atPath: session.path) else {
                    throw Failure("Explicit discard retained the rescued tail")
                }
            } else {
                _ = try archiver.quickSaveFile(at: url, to: root.deletingLastPathComponent().appendingPathComponent("local"),
                                              topic: "部分保全", recordingDate: recordingDate)
                let tail = try AVAudioFile(forReading: preserved)
                guard tail.fileFormat.channelCount == 3, tail.fileFormat.sampleRate == 48_000,
                      tail.length == Int64(framesPerTick) else { throw Failure("Incorrect rescued tail") }
            }
            try requireEmpty(root)
        }
    }

    private static func testExplicitActions(_ root: URL) throws {
        let archiver = AudioFileArchiver(recoveryRoot: root)
        try writeTones(archiver, spec: .hdStereo, count: ticks)
        try requireEmpty(root) // Another instance must not take over a live writer.
        try archiver.discardTempFile().get()
        try requireEmpty(root)
        try writeTones(archiver, spec: .compactMono, count: ticks)
        guard let pending = archiver.finalizeTempFile() else { throw Failure("Failed to finalize before discard") }
        try requireEmpty(root) // A pending naming window also owns its recording.
        try archiver.discardFile(at: pending).get()
    }

    private static func testQuickSave(_ root: URL) throws {
        try interruptWriter(root, spec: .naturalStereo, at: .quickSave)
        let archiver = AudioFileArchiver(recoveryRoot: root)
        let clips = try archiver.recoverRecordings()
        let expected = root.deletingLastPathComponent().appendingPathComponent("随手存")
        guard clips.count == 1, let clip = clips.first, let directory = clip.quickSaveDirectory,
              directory.path == expected.path else { throw Failure("Lost quick-save destination") }
        let saved = try archiver.quickSaveFile(
            at: clip.url, to: directory, topic: "短录音", recordingDate: clip.recordingDate
        )
        guard saved.deletingLastPathComponent().path == expected.path else { throw Failure("Wrong quick-save folder") }
        try verifyAudio(saved, spec: .naturalStereo, count: 2)
    }

    private static func testInboxFailure(_ root: URL) throws {
        let archiver = AudioFileArchiver(recoveryRoot: root)
        try writeTones(archiver, spec: .hdStereo, count: 2)
        let sandbox = root.deletingLastPathComponent()
        let blockedInbox = sandbox.appendingPathComponent("inbox-file")
        try Data().write(to: blockedInbox)
        let result = try archiver.archive(request: ArchiveRequest(
            category: "恢复测试", customer: "", topic: "投递失败", deliverToInbox: true,
            vaultRootURL: sandbox.appendingPathComponent("vault"), inboxRootURL: blockedInbox,
            recordingDate: recordingDate, spec: .hdStereo
        ))
        guard result.inboxFileURL == nil, result.inboxErrorMessage?.isEmpty == false else {
            throw Failure("Failed inbox delivery was not reported")
        }
        try verifyAudio(result.vaultFileURL, spec: .hdStereo, count: 2)
    }

    private static func testDamagedSessions(_ root: URL) throws {
        // One valid interrupted stream with a broken container, alongside two unusable streams.
        try interruptWriter(root, spec: .naturalStereo)
        let badContainer = try soleStream(root).deletingLastPathComponent().appendingPathComponent("ready.m4a")
        try Data("broken container".utf8).write(to: badContainer)
        let damaged = try [Data(), Data("not an AAC packet".utf8)].map { bytes -> (URL, Data) in
            let session = try RecordingRecovery.create(in: root, date: recordingDate, spec: .compactMono)
            try bytes.write(to: session.stream)
            return (session.stream, bytes)
        }
        let archiver = AudioFileArchiver(recoveryRoot: root)
        var failureCount = 0
        print("    Testing two deliberately unreadable AAC files. Decoder errors are expected here.")
        fflush(stdout)
        let recovered = try archiver.recoverRecordings { _ in failureCount += 1 }
        guard failureCount == damaged.count, recovered.count == 1, let clip = recovered.first else {
            throw Failure("Expected one repaired session and two failures, got \(recovered.count) and \(failureCount)")
        }
        try verifyAudio(clip.url, spec: .naturalStereo, count: ticks)
        for (url, bytes) in damaged {
            guard try Data(contentsOf: url) == bytes else { throw Failure("Damaged stream was modified") }
        }
    }

    static func main() {
        do {
            try run()
        } catch {
            fputs("Recovery test failed: \(error)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        let args = CommandLine.arguments
        if args.count == 5, args[1] == "--interrupt", let spec = OutputSpec(rawValue: args[3]),
           let point = Interruption(rawValue: args[4]) {
            let root = URL(fileURLWithPath: args[2], isDirectory: true)
            let archiver = AudioFileArchiver(recoveryRoot: root)
            try writeTones(archiver, spec: spec, count: point == .live ? ticks : 2)
            if point == .quickSave {
                try archiver.markQuickSave(to: root.deletingLastPathComponent().appendingPathComponent("随手存"))
            }
            if point != .live, archiver.finalizeTempFile() == nil { throw Failure("Failed to finalize pending clip") }
            // Keep the writer alive through SIGKILL, even in optimized test builds.
            _ = withExtendedLifetime(archiver) { kill(getpid(), SIGKILL) }
            throw Failure("Child survived SIGKILL")
        }

        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("EchoVaultRecovery-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: sandbox) }
        let root = sandbox.appendingPathComponent("recovery", isDirectory: true)

        for spec in OutputSpec.allCases {
            try interruptWriter(root, spec: spec)
            try recover(root, spec: spec, count: ticks, blockVault: true)
            try recover(root, spec: spec, count: ticks)
            try requireEmpty(root)
            print("[PASS] SIGKILL, archive failure, retry and no duplicate · \(spec.rawValue)")
        }
        try interruptWriter(root, spec: .hdStereo)
        try truncateLastPacket(root)
        try recover(root, spec: .hdStereo, count: ticks, truncated: true)
        try requireEmpty(root)
        print("[PASS] Truncated final ADTS packet preserves all preceding audio")
        try interruptWriter(root, spec: .naturalStereo, at: .stopped)
        try recover(root, spec: .naturalStereo, count: 2)
        try requireEmpty(root)
        print("[PASS] SIGKILL after stop, before naming a 100 ms clip")
        try testExplicitActions(root)
        try requireEmpty(root)
        print("[PASS] Exclusive ownership, active discard and pending discard")
        try testDraftAndDestination(root)
        print("[PASS] Local-only draft and recovery directory exclusion")
        try testRescuedTail(root)
        print("[PASS] Separate PCM tail retention, warning and explicit discard")
        try testQuickSave(root)
        try requireEmpty(root)
        print("[PASS] SIGKILL after stop preserves the quick-save destination")
        try testInboxFailure(root)
        try requireEmpty(root)
        print("[PASS] Inbox failure keeps the vault archive and reports a warning")
        try testDamagedSessions(root)
        print("[PASS] Broken container rebuilt, empty and corrupt streams retained unchanged")
    }
}
