import AVFoundation
import Darwin
import Foundation
import OSLog

struct InboxPreprocessResult: Sendable {
    let sourceInboxURL: URL
    let outputFiles: [URL]
    let engineSummary: String
    let artifacts: [InboxArtifact]
}

enum InboxPreprocessError: LocalizedError {
    case sourceFileMissing(String)
    case scriptExecutionFailed(exitCode: Int32)
    case emptyOutput
    case outputVerificationFailed(String)
    case sourceDeletionFailed(Error)
    case paused
    case notEnoughSpace

    var errorDescription: String? {
        switch self {
        case .sourceFileMissing(let name): return "未找到待预处理的收件箱文件：\(name)"
        case .scriptExecutionFailed(let code): return "会议音频预处理脚本执行失败（退出码 \(code)）。"
        case .emptyOutput: return "预处理未生成可读取的音频。"
        case .outputVerificationFailed(let reason): return "输出音频校验未通过：\(reason)"
        case .sourceDeletionFailed(let error): return "清理收件箱源文件失败：\(error.localizedDescription)"
        case .paused: return "投递配置已变化，已暂停发布。"
        case .notEnoughSpace: return "收件箱所在磁盘空间不足，已保留原件。"
        }
    }
}

final class InboxAudioPreprocessor: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "InboxAudioPreprocessor")
    private let queue = DispatchQueue(label: "com.aibinzhang.echovault.inboxPreprocessor", qos: .utility)
    private let inFlightGroup = DispatchGroup()

    private struct Output: Codable {
        let stagedName: String
        let filename: String
        let identity: RecordingFileIdentity
        var published = false
        var sha256: String?
    }

    private struct Plan: Codable {
        let jobID: UUID
        let engine: String
        let source: RecordingFileIdentity
        var outputs: [Output]
    }

    static var defaultScriptURL: URL {
        RecordingCatalogStore.defaultRoot.appendingPathComponent("scripts/prep_audio.py")
    }

    @discardableResult
    func waitForPendingTasks(timeout: TimeInterval = 10.0) -> Bool {
        inFlightGroup.wait(timeout: .now() + timeout) == .success
    }

    func enqueue(
        inboxSourceURL: URL, inboxRootURL: URL, scriptURL: URL? = nil,
        segmentMinutes: Double = 25.0, bitrateKbps: Int = 64,
        completion: @escaping @Sendable (Result<InboxPreprocessResult, Error>) -> Void
    ) {
        queue.async(group: inFlightGroup) { [self] in
            completion(Result {
                try preprocessSync(inboxSourceURL: inboxSourceURL, inboxRootURL: inboxRootURL,
                                   scriptURL: scriptURL, segmentMinutes: segmentMinutes, bitrateKbps: bitrateKbps)
            })
        }
    }

    private func persist(_ plan: Plan, at url: URL) throws {
        try JSONEncoder().encode(plan).write(to: url, options: .atomic)
        try RecordingRecovery.syncFile(url)
        let fd = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 { _ = fsync(fd); close(fd) }
    }

    private func load(_ url: URL, for id: UUID) throws -> Plan {
        _ = try RecordingFileIdentity(url)
        let plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: url))
        guard plan.jobID == id, !plan.outputs.isEmpty,
              plan.outputs.allSatisfy({ output in
                  [output.stagedName, output.filename].allSatisfy {
                      !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("/") && !$0.contains("\0")
                  }
              }) else { throw RecoveryError.fileChanged }
        return plan
    }

    /// An immutable completion manifest acknowledges the whole batch, even if
    /// an inbox consumer has already moved one or more of its files. A partial
    /// delivery resumes from the journal without regenerating any filenames.
    func preprocessSync(
        inboxSourceURL: URL,
        inboxRootURL: URL,
        scriptURL: URL? = nil,
        segmentMinutes: Double = 25.0,
        bitrateKbps: Int = 64,
        jobID: UUID? = nil,
        shouldPublish: () -> Bool = { true }
    ) throws -> InboxPreprocessResult {
        let fm = FileManager.default
        let id = jobID ?? UUID()
        guard segmentMinutes.isFinite, segmentMinutes > 0, segmentMinutes <= 1440, (16...256).contains(bitrateKbps)
        else { throw InboxPreprocessError.outputVerificationFailed("分片时长或码率无效") }
        try AudioFileArchiver.validateDestination(inboxRootURL)
        try fm.createDirectory(at: inboxRootURL, withIntermediateDirectories: true)
        try AudioFileArchiver.validateDestination(inboxRootURL)
        let work = inboxRootURL.appendingPathComponent(".echovault_prep_\(id.uuidString)", isDirectory: true)
        let stage = work.appendingPathComponent("output", isDirectory: true)
        let journal = work.appendingPathComponent("pending.json")
        let marker = inboxRootURL.appendingPathComponent(".echovault_complete_\(id.uuidString).json")

        func result(_ plan: Plan) -> InboxPreprocessResult {
            InboxPreprocessResult(sourceInboxURL: inboxSourceURL,
                                  outputFiles: plan.outputs.map { inboxRootURL.appendingPathComponent($0.filename) },
                                  engineSummary: plan.engine,
                                  artifacts: plan.outputs.compactMap { output in
                let file = inboxRootURL.appendingPathComponent(output.filename)
                // Earlier journals have no digest. Only inspect the original
                // publication, never a new recording at a reused path.
                var hash = output.sha256
                if hash == nil, output.identity.matches(file) {
                    hash = (try? RecordingCatalogStore.digest(file)).map(RecordingCatalogStore.hex)
                    if output.identity.matches(file) { RecordingCatalogStore.tag(file, id: id) }
                }
                guard let hash else { return nil }
                return InboxArtifact(url: file, identity: output.identity, sha256: hash)
            })
        }
        if fm.fileExists(atPath: marker.path) {
            let committed = try load(marker, for: id)
            guard committed.outputs.allSatisfy({ $0.published }) else { throw RecoveryError.fileChanged }
            return result(committed)
        }
        guard fm.fileExists(atPath: inboxSourceURL.path) else {
            throw InboxPreprocessError.sourceFileMissing(inboxSourceURL.lastPathComponent)
        }
        guard shouldPublish() else { throw InboxPreprocessError.paused }
        let original = try RecordingFileIdentity(inboxSourceURL)
        try AudioFileArchiver.validateDestination(work)
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(work.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RecoveryError.unsafeDestination }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw RecoveryError.alreadyRecording }
        var plan: Plan
        if fm.fileExists(atPath: journal.path) {
            plan = try load(journal, for: id)
            guard plan.source == original else { throw RecoveryError.fileChanged }
        } else {
            // Only a pre-publication workspace can be regenerated. Once a
            // journal exists, never remove its outputs behind the consumer.
            if fm.fileExists(atPath: stage.path) { try fm.removeItem(at: stage) }
            try fm.createDirectory(at: stage, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            do {
                let duration = try RecordingRecovery.verify(inboxSourceURL)
                let effectiveScript = (scriptURL ?? Self.defaultScriptURL).resolvingSymlinksInPath()
                let python = resolvePython3Binary()
                let useScript = effectiveScript.pathExtension.lowercased() == "py" &&
                    fm.isReadableFile(atPath: effectiveScript.path) && python != nil
                let required = Int64(duration * Double(bitrateKbps) * 125 * 1.25) + 2_097_152 +
                    (useScript ? original.size : 0)
                if let space = try? inboxRootURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
                   let available = space.volumeAvailableCapacityForImportantUsage, available < required {
                    throw InboxPreprocessError.notEnoughSpace
                }
                let engine: String
                if useScript, let python {
                    // Never hand the real input or the vault path to a script.
                    let base = jobID == nil ? fm.temporaryDirectory : inboxSourceURL.deletingLastPathComponent()
                    let scratch = base.appendingPathComponent(".script-" + UUID().uuidString, isDirectory: true)
                    try fm.createDirectory(at: scratch, withIntermediateDirectories: false,
                                           attributes: [.posixPermissions: 0o700])
                    let copy = scratch.appendingPathComponent(inboxSourceURL.lastPathComponent)
                    defer { _ = unlink(copy.path); _ = rmdir(scratch.path) }
                    try AudioFileArchiver.copyAtomically(inboxSourceURL, to: copy)
                    try runPrepAudioScript(python: python, script: effectiveScript, source: copy, stage: stage,
                                           segmentMinutes: segmentMinutes, bitrateKbps: bitrateKbps, duration: duration)
                    engine = "prep_audio.py"
                } else {
                    try convertNatively(source: inboxSourceURL, stage: stage, segmentMinutes: segmentMinutes,
                                        bitrateKbps: bitrateKbps)
                    engine = "AVAudioConverter"
                }
                let verified = try verifiedOutputs(in: stage, sourceDuration: duration, segmentMinutes: segmentMinutes)
                let outputs = try verified.map { url in
                    let target = uniqueDestinationURL(for: url.lastPathComponent, in: inboxRootURL,
                                                      avoiding: inboxSourceURL.standardizedFileURL)
                    // Tag and fingerprint before publication. A consumer may
                    // move or delete the file as soon as the rename succeeds.
                    if let jobID { RecordingCatalogStore.tag(url, id: jobID) }
                    let hash = try RecordingCatalogStore.hex(RecordingCatalogStore.digest(url))
                    try RecordingRecovery.syncFile(url)
                    return Output(stagedName: url.lastPathComponent, filename: target.lastPathComponent,
                                  identity: try RecordingFileIdentity(url), sha256: hash)
                }
                guard original.matches(inboxSourceURL) else { throw RecoveryError.fileChanged }
                plan = Plan(jobID: id, engine: engine, source: original, outputs: outputs)
                try persist(plan, at: journal)
            } catch {
                // The caller still owns the source. A failed conversion has no
                // visible products and can be restarted from that exact input.
                if !fm.fileExists(atPath: journal.path) {
                    try? fm.removeItem(at: stage)
                    _ = rmdir(work.path)
                }
                throw error
            }
        }

        for index in plan.outputs.indices where !plan.outputs[index].published {
            let entry = plan.outputs[index]
            let from = stage.appendingPathComponent(entry.stagedName)
            let to = inboxRootURL.appendingPathComponent(entry.filename)
            try AudioFileArchiver.validateDestination(to)
            guard original.matches(inboxSourceURL) else { throw RecoveryError.fileChanged }
            if !entry.identity.matches(to) {
                // If neither file exists, delivery may already have been
                // consumed. Keep the journal for inspection instead of replay.
                guard entry.identity.matches(from) else { throw RecoveryError.fileChanged }
                guard shouldPublish() else { throw InboxPreprocessError.paused }
                guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            plan.outputs[index].published = true
            try persist(plan, at: journal)
        }
        guard shouldPublish() else { throw InboxPreprocessError.paused }
        guard original.matches(inboxSourceURL) else { throw RecoveryError.fileChanged }
        try persist(plan, at: marker)
        try? fm.removeItem(at: journal)
        _ = rmdir(stage.path)
        _ = rmdir(work.path)

        // Persistent jobs own their private input and remove it only after
        // recording success in the delivery queue. Legacy direct callers own
        // a disposable inbox copy, never the vault file.
        let parent = inboxSourceURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let inbox = inboxRootURL.resolvingSymlinksInPath()
        let privateCopy = parent.deletingLastPathComponent().path == inbox.path &&
            parent.lastPathComponent.hasPrefix(".echovault-source-")
        if jobID == nil && (parent.path == inbox.path || privateCopy) {
            guard original.matches(inboxSourceURL) else { throw RecoveryError.fileChanged }
            // Claim the disposable path before unlinking. A concurrent change
            // must never delete a new file the consumer placed at that path.
            let claimed = parent.appendingPathComponent(".echovault-cleanup-\(id.uuidString)")
            guard renamex_np(inboxSourceURL.path, claimed.path, UInt32(RENAME_EXCL)) == 0 else {
                throw InboxPreprocessError.sourceDeletionFailed(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            }
            guard original.matches(claimed), unlink(claimed.path) == 0 else {
                _ = renamex_np(claimed.path, inboxSourceURL.path, UInt32(RENAME_EXCL))
                throw RecoveryError.fileChanged
            }
            if privateCopy { _ = rmdir(parent.path) }
        }
        logger.info("Delivery \(id.uuidString, privacy: .public) completed with \(plan.outputs.count, privacy: .public) file(s)")
        return result(plan)
    }

    private func resolvePython3Binary() -> String? {
        ["/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
         "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func runPrepAudioScript(python: String, script: URL, source: URL, stage: URL,
                                    segmentMinutes: Double, bitrateKbps: Int, duration: Double) throws {
        _ = try RecordingFileIdentity(script)
        let segment = segmentMinutes.rounded() == segmentMinutes ? String(Int(segmentMinutes)) : String(segmentMinutes)
        let args = [script.path, "--segment", segment, "--bitrate", String(bitrateKbps), "--outdir", stage.path, source.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (env["PATH"] ?? "")
        env["PYTHONIOENCODING"] = "utf-8"
        let status = try AudioSubprocess.run(python, arguments: args, environment: env,
                                             timeout: min(1800, max(60, duration * 0.25)))
        guard status == 0 else { throw InboxPreprocessError.scriptExecutionFailed(exitCode: status) }
    }

    /// Decode directly into small PCM buffers, downmix both tracks, resample
    /// once and feed each AAC writer. No complete WAV or split WAVs are needed.
    private func convertNatively(source: URL, stage: URL, segmentMinutes: Double, bitrateKbps: Int) throws {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let inputRate = input.processingFormat.sampleRate
        let outputRate = 24_000.0
        let block: AVAudioFrameCount = 16_384
        guard input.length > 0, inputRate > 0, input.processingFormat.channelCount > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: outputRate, channels: 1),
              let decoded = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: block),
              let mixed = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: block),
              let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: block),
              let piece = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: block)
        else { throw InboxPreprocessError.emptyOutput }

        let expected = Int64((Double(input.length) * outputRate / inputRate).rounded())
        let perSegment = Int64((max(1, segmentMinutes * 60) * outputRate).rounded())
        var boundaries: [Int64] = []
        var cursor: Int64 = 0
        while cursor < expected {
            cursor = min(expected, cursor + perSegment)
            if expected - cursor < 48_000 { cursor = expected }
            boundaries.append(cursor)
        }
        guard !boundaries.isEmpty else { throw InboxPreprocessError.emptyOutput }
        let stem = source.deletingPathExtension().lastPathComponent
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: outputRate,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: bitrateKbps * 1000
        ]
        var part = 0
        var written: Int64 = 0
        var writer: AVAudioFile?
        defer { writer?.close() }

        func write(_ buffer: AVAudioPCMBuffer) throws {
            guard let samples = buffer.floatChannelData?[0], let blockSamples = piece.floatChannelData?[0]
            else { throw InboxPreprocessError.emptyOutput }
            var offset = 0
            while offset < Int(buffer.frameLength) {
                let isLast = part == boundaries.count - 1
                if writer == nil {
                    let name: String
                    if boundaries.count == 1 {
                        name = "\(stem)_\(bitrateKbps)k_mono.m4a"
                    } else {
                        let label = Self.formatChunkRange(startSec: Double(written) / outputRate,
                                                           endSec: Double(boundaries[part]) / outputRate,
                                                           segmentMinutes: segmentMinutes)
                        name = String(format: "%@_part%02d_%@.m4a", stem, part + 1, label)
                    }
                    writer = try AVAudioFile(forWriting: stage.appendingPathComponent(name), settings: settings,
                                             commonFormat: .pcmFormatFloat32, interleaved: false)
                }
                var count = Int(buffer.frameLength) - offset
                if !isLast { count = min(count, Int(boundaries[part] - written)) }
                guard count > 0, let current = writer else { throw InboxPreprocessError.emptyOutput }
                piece.frameLength = AVAudioFrameCount(count)
                blockSamples.update(from: samples.advanced(by: offset), count: count)
                try current.write(from: piece)
                written += Int64(count)
                offset += count
                if !isLast && written == boundaries[part] {
                    current.close()
                    writer = nil
                    part += 1
                }
            }
        }

        var readFrames: Int64 = 0
        func readMono(_ requested: AVAudioFrameCount) throws -> Bool {
            let remaining = input.length - readFrames
            guard remaining > 0 else { return false }
            let count = min(Int64(block), remaining, Int64(max(1, requested)))
            try input.read(into: decoded, frameCount: AVAudioFrameCount(count))
            guard decoded.frameLength > 0, let data = decoded.floatChannelData,
                  let monoSamples = mixed.floatChannelData?[0] else {
                throw InboxPreprocessError.outputVerificationFailed("解码提前结束")
            }
            mixed.frameLength = decoded.frameLength
            let channels = Int(input.processingFormat.channelCount)
            for frame in 0..<Int(decoded.frameLength) {
                var value: Float = 0
                for channel in 0..<channels { value += data[channel][frame] }
                monoSamples[frame] = value / Float(channels)
            }
            readFrames += Int64(decoded.frameLength)
            return true
        }

        if inputRate == outputRate {
            while try readMono(block) { try write(mixed) }
        } else {
            guard let converter = AVAudioConverter(from: mono, to: target) else {
                throw ArchiverError.missingResampler
            }
            while true {
                var readError: Error?
                var conversionError: NSError?
                let before = readFrames
                converted.frameLength = 0
                let status = converter.convert(to: converted, error: &conversionError) { requested, state in
                    do {
                        if try readMono(requested) {
                            state.pointee = .haveData
                            return mixed
                        }
                    } catch {
                        readError = error
                    }
                    state.pointee = .endOfStream
                    return nil
                }
                if let readError { throw readError }
                if let conversionError { throw conversionError }
                guard status != .error else { throw ArchiverError.missingResampler }
                if converted.frameLength > 0 { try write(converted) }
                if status == .endOfStream { break }
                if converted.frameLength == 0 && readFrames == before {
                    throw InboxPreprocessError.outputVerificationFailed("重采样未能继续")
                }
            }
        }
        writer?.close()
        writer = nil
        guard readFrames == input.length, part == boundaries.count - 1, abs(written - expected) <= 256 else {
            throw InboxPreprocessError.outputVerificationFailed("转换帧数不完整")
        }
    }

    /// Check every frame before releasing a copy. A text log, a readable first
    /// part or a valid header on a truncated file cannot satisfy the contract.
    private func verifiedOutputs(in stage: URL, sourceDuration: Double, segmentMinutes: Double) throws -> [URL] {
        let urls = try FileManager.default.contentsOfDirectory(at: stage, includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles])
        guard !urls.isEmpty else { throw InboxPreprocessError.emptyOutput }
        let parts = try urls.map { url -> (number: Int, url: URL) in
            let item = try RecordingFileIdentity(url)
            guard item.size > 0, ["m4a", "mp3"].contains(url.pathExtension.lowercased()) else {
                throw InboxPreprocessError.outputVerificationFailed("暂存目录含非音频文件或空文件")
            }
            let name = url.deletingPathExtension().lastPathComponent
            if urls.count > 1, let token = name.range(of: "_part", options: [.backwards, .caseInsensitive]) {
                let digits = name[token.upperBound...].prefix(while: { $0.isNumber })
                if let index = Int(digits), index > 0 { return (index, url) }
            }
            guard urls.count == 1 else {
                throw InboxPreprocessError.outputVerificationFailed("部分文件没有连续片号")
            }
            return (1, url)
        }.sorted { $0.number < $1.number }

        var total = 0.0
        let segmentDuration = max(1.0, segmentMinutes * 60)
        for (index, part) in parts.enumerated() {
            guard part.number == index + 1 else {
                throw InboxPreprocessError.outputVerificationFailed("分片编号不连续")
            }
            let audio = try AVAudioFile(forReading: part.url)
            let codec = audio.fileFormat.streamDescription.pointee.mFormatID
            let expectedCodec = part.url.pathExtension.lowercased() == "m4a" ? kAudioFormatMPEG4AAC : kAudioFormatMPEGLayer3
            guard codec == expectedCodec, audio.length > 0, audio.fileFormat.channelCount == 1,
                  audio.fileFormat.sampleRate == 24_000,
                  let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 32_768)
            else { throw InboxPreprocessError.outputVerificationFailed("音频必须为 24 kHz 单声道") }
            var frames: Int64 = 0
            while frames < audio.length {
                let count = AVAudioFrameCount(min(Int64(buffer.frameCapacity), audio.length - frames))
                try audio.read(into: buffer, frameCount: count)
                guard buffer.frameLength > 0 else {
                    throw InboxPreprocessError.outputVerificationFailed("分片提前结束")
                }
                frames += Int64(buffer.frameLength)
            }
            let duration = Double(frames) / audio.fileFormat.sampleRate
            guard duration <= segmentDuration + 2.20 else {
                throw InboxPreprocessError.outputVerificationFailed("单段时长超出切片限制")
            }
            total += duration
        }
        // AAC / MP3 encoder priming and final padding are per file.
        let tolerance = max(0.18, Double(parts.count) * 0.15)
        guard total - sourceDuration <= tolerance, sourceDuration - total <= min(sourceDuration * 0.05, tolerance) else {
            throw InboxPreprocessError.outputVerificationFailed("分片累计时长与原件不一致")
        }
        return parts.map { $0.url }
    }

    private func uniqueDestinationURL(for filename: String, in directory: URL,
                                      avoiding sourceStandardizedURL: URL) -> URL {
        let ext = (filename as NSString).pathExtension
        let stem = (filename as NSString).deletingPathExtension
        var count = 0
        while true {
            let name = count == 0 ? filename : "\(stem)_\(count).\(ext)"
            let candidate = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path),
               candidate.standardizedFileURL != sourceStandardizedURL { return candidate }
            count += 1
        }
    }

    private static func formatChunkRange(startSec: Double, endSec: Double, segmentMinutes: Double) -> String {
        if segmentMinutes >= 1.0 && segmentMinutes.rounded() == segmentMinutes {
            let sm = Int((startSec / 60.0).rounded())
            let em = max(sm + 1, Int((endSec / 60.0).rounded()))
            return String(format: "%02dm-%02dm", sm, em)
        }
        let s = Int(startSec.rounded())
        let e = Int(endSec.rounded())
        return String(format: "%02dm%02ds-%02dm%02ds", s / 60, s % 60, e / 60, e % 60)
    }
}
