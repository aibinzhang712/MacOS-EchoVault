// Synthetic files only. All fake Python scripts and job records live in our own temporary tree.
// Optional EV_TEST_SECOND_VOLUME must be a disposable mounted test area supplied by the caller.
import AVFoundation
import Darwin
import Foundation

@main
enum DeliveryFaultTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static let fm = FileManager.default
    static func check(_ value: Bool, _ why: String) throws {
        if !value { throw Failure(why) }
    }
    static func rejected(_ result: Result<[URL], Error>, _ message: String) throws {
        if case .success = result { throw Failure(message) }
    }
    static func directory(_ parent: URL, _ name: String) throws -> URL {
        let dir = parent.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return dir
    }
    static func visible(_ dir: URL) throws -> [URL] {
        try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    }

    static func fixture(_ dir: URL, seconds: Int, name: String) throws -> URL {
        let url = dir.appendingPathComponent(name + ".m4a")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 24_000.0, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]
        let writer = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                      interleaved: false)
        guard let buf = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 24_000),
              let channel = buf.floatChannelData?[0] else { throw Failure("PCM allocation") }
        buf.frameLength = 24_000
        for i in 0..<24_000 { channel[i] = 0.2 * sinf(Float(i) * 440 * 2 * .pi / 24_000) }
        for _ in 0..<seconds { try writer.write(from: buf) }
        writer.close()
        _ = try RecordingRecovery.verify(url, fullDecode: true)
        return url
    }

    static func malformedOutputs(_ root: URL, source: URL) throws {
        let inbox = try directory(root, "invalid-output")
        let original = try Data(contentsOf: source)
        let script = root.appendingPathComponent("fixture.py")
        let logToken = "EV-PRIVATE-" + UUID().uuidString
        let body = """
        from pathlib import Path
        import sys, shutil
        work = Path(__file__).parent
        output = Path(sys.argv[sys.argv.index('--outdir')+1])
        print('\(logToken)')
        print('\(logToken)', file=sys.stderr)
        (work/'invoked').write_text('yes')
        """
        let examples = [
            ("empty", "pass"),
            ("log-only", "(output/'notes.txt').write_text('log')"),
            ("corrupt", "(output/'invalid.m4a').write_bytes(b'not audio')"),
            ("short", "shutil.copyfile(work/'short.m4a', output/'clip.m4a')"),
            ("missing-part", "for n in [1, 3]: shutil.copyfile(work/'half.m4a', output/f'clip_part{n:02d}_x.m4a')"),
            ("nonzero", "sys.exit(37)")
        ]
        for (name, operation) in examples {
            try (body + "\n" + operation + "\n").write(to: script, atomically: true, encoding: .utf8)
            let invoked = root.appendingPathComponent("invoked")
            do {
                _ = try InboxAudioPreprocessor().preprocessSync(inboxSourceURL: source, inboxRootURL: inbox,
                                                                 scriptURL: script, jobID: UUID())
                throw Failure("Malformed output accepted: " + name)
            } catch let error as Failure {
                throw error
            } catch {
                try check(!error.localizedDescription.contains(logToken), "Script output leaked into diagnostic text")
                if name == "nonzero" {
                    guard case InboxPreprocessError.scriptExecutionFailed(let status) = error, status == 37
                    else { throw Failure("Missing script exit code") }
                }
            }
            try check(fm.fileExists(atPath: invoked.path), "Synthetic script did not run: " + name)
            try fm.removeItem(at: invoked)
            try check(try visible(inbox).isEmpty, "Invalid data published: " + name)
            try check(try Data(contentsOf: source) == original, "Input changed: " + name)
            print("[PASS] Rejected script output · " + name)
        }
        let before = ProcessInfo.processInfo.systemUptime
        do {
            _ = try AudioSubprocess.run("/bin/sleep", arguments: ["8"], timeout: 0.15)
            throw Failure("Subprocess ignored timeout")
        } catch RecoveryError.timedOut {}
        try check(ProcessInfo.processInfo.systemUptime - before < 5, "Shutdown exceeded bounded grace period")
        print("[PASS] Child timeout and redacted diagnostics")
    }

    static func splitReplay(_ root: URL, source: URL) throws {
        let inbox = try directory(root, "native")
        let native = root.appendingPathComponent("no-script-here")
        let id = UUID()
        let marker = inbox.appendingPathComponent(".echovault_complete_\(id.uuidString).json")
        var checks = 0
        do {
            _ = try InboxAudioPreprocessor().preprocessSync(inboxSourceURL: source, inboxRootURL: inbox,
                scriptURL: native, segmentMinutes: 0.035, jobID: id, shouldPublish: {
                    checks += 1
                    return checks <= 2
                })
            throw Failure("Mid-publication policy change ignored")
        } catch InboxPreprocessError.paused {}
        let first = try visible(inbox)
        try check(first.count == 1 && !fm.fileExists(atPath: marker.path), "Incomplete batch marked complete")
        let workspace = inbox.appendingPathComponent(".echovault_prep_" + id.uuidString)
        let staged = try fm.subpathsOfDirectory(atPath: workspace.path)
        try check(!staged.contains(where: { $0.hasSuffix(".wav") }), "Intermediate WAV retained")
        try fm.moveItem(at: first[0], to: root.appendingPathComponent("downstream.m4a"))
        let result = try InboxAudioPreprocessor().preprocessSync(inboxSourceURL: source, inboxRootURL: inbox,
            scriptURL: native, segmentMinutes: 0.035, jobID: id)
        try check(result.outputFiles.count >= 2 && fm.fileExists(atPath: marker.path), "Replay incomplete")
        let finalFiles = try visible(inbox)
        try check(finalFiles.count == result.outputFiles.count - 1, "Consumed part published twice")
        var duration = try RecordingRecovery.verify(root.appendingPathComponent("downstream.m4a"), fullDecode: true)
        for file in finalFiles { duration += try RecordingRecovery.verify(file, fullDecode: true) }
        try check(abs(duration - 6) < 0.4, "Unexpected total duration")
        let replay = try InboxAudioPreprocessor().preprocessSync(inboxSourceURL: source, inboxRootURL: inbox,
            scriptURL: native, jobID: id)
        try check(replay.outputFiles == result.outputFiles, "Completed job changed output identity")
        try check(try visible(inbox).count == finalFiles.count, "Completed batch replayed")
        print("[PASS] Partial publish pause, resume, duration, consumer handoff and idempotent retry")
    }

    static func durableJobs(_ root: URL, source: URL) async throws {
        let recovery = try directory(root, "Recovery")
        let vault = try directory(root, "Vault")
        let inbox = try directory(root, "Inbox")
        let script = root.appendingPathComponent("native-only")
        let original = try Data(contentsOf: source)
        let policy = DeliveryPolicy(enabled: true, root: inbox, preprocess: true, script: script)
        let delivery = RecordingDelivery(recovery: recovery)
        let archiver = AudioFileArchiver(recoveryRoot: recovery)
        let request = ArchiveRequest(category: "合成", customer: "", topic: "恢复", deliverToInbox: false,
            preprocessInboxAudio: true, vaultRootURL: vault, inboxRootURL: inbox, recordingDate: Date(), spec: .compactMono)
        let local = root.appendingPathComponent("pending.m4a")
        try fm.copyItem(at: source, to: local)
        let result = try archiver.archiveFile(at: local, request: request) { destination in
            try check(!fm.fileExists(atPath: destination.path), "Journal written after archive")
            _ = try delivery.prepare(source: local, vault: destination, request: request, script: script)
        }
        let restarted = RecordingDelivery(recovery: recovery)
        let bad = restarted.root.appendingPathComponent(UUID().uuidString + ".json")
        try Data("bad".utf8).write(to: bad)
        let scan = try restarted.pending()
        try check(scan.jobs.count == 1 && scan.unreadable == 1, "Faulty ticket masked a valid job")
        let job = scan.jobs[0]
        restarted.updatePolicy(DeliveryPolicy(enabled: true, root: vault, preprocess: true, script: script))
        try rejected(await restarted.submit(job), "Changed inbox authorized")
        restarted.updatePolicy(DeliveryPolicy(enabled: false, root: inbox, preprocess: true, script: script))
        try rejected(await restarted.submit(job, explicit: true), "Explicit retry ignored revoked policy")
        restarted.updatePolicy(policy)
        try rejected(await restarted.submit(job), "Failed job silently retried")
        try check(try visible(inbox).isEmpty, "Paused job wrote to inbox")
        let sent = try await restarted.submit(job, explicit: true).get()
        try check(sent.count == 1, "Explicit retry failed")
        try check(try restarted.pending().jobs.isEmpty, "Committed ticket retained as active")
        try check(try await restarted.submit(job).get().isEmpty, "Removed ticket was replayed")
        try check(try Data(contentsOf: result.vaultFileURL) == original, "Vault changed during retry")
        print("[PASS] Archive-first journal, corrupt ticket isolation, policy pause, retry and durable completion")

        let changed = root.appendingPathComponent("replaced.m4a")
        try fm.copyItem(at: source, to: changed)
        let stale = try restarted.prepare(source: changed, vault: changed, request: request, script: script)
        let replacement = Data("different".utf8)
        try replacement.write(to: changed, options: .atomic)
        try rejected(await restarted.submit(stale), "Replacement at vault path was delivered")
        try check(try Data(contentsOf: changed) == replacement, "Replacement was deleted")
        try restarted.forget(stale.id)

        let broken = root.appendingPathComponent("broken.py")
        try "raise SystemExit(9)".write(to: broken, atomically: true, encoding: .utf8)
        let interrupted = try restarted.prepare(source: source, vault: source, request: request, script: broken)
        restarted.updatePolicy(DeliveryPolicy(enabled: true, root: inbox, preprocess: true, script: broken))
        try rejected(await restarted.submit(interrupted), "Failing script reported success")
        guard let pending = try restarted.pending().jobs.first, let output = pending.output,
              pending.stagedIdentity != nil else { throw Failure("Input identity not persisted") }
        let work = restarted.root.appendingPathComponent(pending.id.uuidString).appendingPathComponent(output.lastPathComponent)
        try replacement.write(to: work, options: .atomic)
        try rejected(await restarted.submit(pending, explicit: true), "Replaced working file was retried")
        try restarted.forget(pending.id)
        try check(try Data(contentsOf: work) == replacement, "Forget deleted a replacement")
        try check(try Data(contentsOf: source) == original, "Original archive damaged")
        print("[PASS] Replaced vault and working copy protected")
    }

    static func receipts(_ root: URL, source: URL) throws {
        let recovery = try directory(root, "ReceiptRecovery")
        let archiver = AudioFileArchiver(recoveryRoot: recovery)
        let alias = root.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: alias, withDestinationURL: recovery)
        for url in [recovery, alias.appendingPathComponent("not-created"), root.appendingPathComponent("DeliveryJobs")] {
            do {
                try AudioFileArchiver.validateDestination(url, recoveryRoot: recovery)
                throw Failure("Protected path accepted")
            } catch RecoveryError.unsafeDestination {}
        }
        let orphan = try directory(recovery, UUID().uuidString)
        try fm.copyItem(at: source, to: orphan.appendingPathComponent("ready.m4a"))
        var issues: [URL] = []
        let found = try archiver.recoverRecordings(onIssue: { url, _ in issues.append(url) })
        try check(found.isEmpty && issues.count == 1, "Missing manifest not reported")
        let out = try directory(root, "manual")
        let manual = try RecordingRecovery.exportUnclassified(orphan, to: out)
        try check(try Data(contentsOf: manual) == Data(contentsOf: source), "Manual export mismatch")
        try check(fm.fileExists(atPath: orphan.appendingPathComponent("ready.m4a").path), "Orphan deleted")
        try fm.removeItem(at: orphan)
        print("[PASS] Missing metadata, manual relocation, symlink and internal path exclusions")

        let second = ProcessInfo.processInfo.environment["EV_TEST_SECOND_VOLUME"]
        let base = second.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? root
        let target = try directory(base, "ev-volume-" + UUID().uuidString)
        defer { try? fm.removeItem(at: target) }
        let published = target.appendingPathComponent("published.m4a")
        do {
            let session = try RecordingRecovery.create(in: recovery, date: Date(), spec: .compactMono)
            try fm.copyItem(at: source, to: session.ready)
            let stage = target.appendingPathComponent(".pending")
            try AudioFileArchiver.copyAtomically(session.ready, to: stage)
            try session.preparePublication(to: published, moving: stage)
            try fm.moveItem(at: stage, to: published)
            // End ownership immediately after the final rename, before cleanup.
        }
        let replay = try archiver.recoverRecordings()
        try check(replay.isEmpty, "Completed publication resurrected")
        try check(try visible(recovery).isEmpty, "Completed session not cleaned")
        try check(try visible(target).count == 1, "Duplicate output after interruption")
        try check(try Data(contentsOf: published) == Data(contentsOf: source), "Committed output changed")
        print("[PASS] Interrupted publication receipt and cleanup")
        if second != nil {
            let temp = root.appendingPathComponent("cross-source.m4a")
            try fm.copyItem(at: source, to: temp)
            try check(try RecordingFileIdentity(temp).device != RecordingFileIdentity(published).device,
                      "EV_TEST_SECOND_VOLUME is on the original volume")
            let final = try archiver.quickSaveFile(at: temp, to: target, topic: "cross", recordingDate: Date())
            try check(try Data(contentsOf: final) == Data(contentsOf: source), "Cross-volume copy mismatch")
            try check(!fm.fileExists(atPath: temp.path), "Cross-volume source not cleaned")
            print("[PASS] Real cross-volume publication")
        } else { print("[SKIP] Real cross-volume publication, no test mount supplied") }
    }

    static func run() async throws {
        let root = try directory(fm.temporaryDirectory, "ev-delivery-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = try fixture(root, seconds: 6, name: "synthetic")
        _ = try fixture(root, seconds: 1, name: "short")
        _ = try fixture(root, seconds: 3, name: "half")
        try malformedOutputs(root, source: source)
        try splitReplay(root, source: source)
        try await durableJobs(root, source: source)
        try receipts(root, source: source)
    }

    static func main() async {
        do { try await run() }
        catch {
            fputs("[FAIL] \(error)\n", stderr)
            exit(1)
        }
    }
}
