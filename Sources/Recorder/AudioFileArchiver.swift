import AudioToolbox
import Accelerate
import AVFoundation
import Darwin
import Foundation
import OSLog

/// Output encoding specification switchable in the menu bar dropdown and persisted across launches.
enum OutputSpec: String, CaseIterable, Identifiable, Codable, Sendable {
    case naturalStereo = "natural_stereo"
    case hdStereo = "hd_stereo"
    case compactMono = "compact_mono"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .naturalStereo:
            return "立体声混音（推荐）"
        case .hdStereo:
            return "左右分轨（转写专用）"
        case .compactMono:
            return "单声道省空间"
        }
    }

    var shortBadge: String {
        switch self {
        case .naturalStereo:
            return "立体声高清"
        case .hdStereo:
            return "左右分轨"
        case .compactMono:
            return "单声道精简"
        }
    }

    var detailDescription: String {
        switch self {
        case .naturalStereo:
            return "保留系统原生左右立体声，人声双耳居中（48kHz）"
        case .hdStereo:
            return "左耳我方 / 右耳对方，供分角色转写使用"
        case .compactMono:
            return "混合为单声道并自动附加 _64k_mono"
        }
    }
}

struct ArchiveRequest: Sendable {
    let category: String
    let customer: String
    let topic: String
    let deliverToInbox: Bool
    let preprocessInboxAudio: Bool
    let vaultRootURL: URL
    let inboxRootURL: URL
    let recordingDate: Date
    let spec: OutputSpec

    init(
        category: String,
        customer: String,
        topic: String,
        deliverToInbox: Bool,
        preprocessInboxAudio: Bool = false,
        vaultRootURL: URL,
        inboxRootURL: URL,
        recordingDate: Date,
        spec: OutputSpec
    ) {
        self.category = category
        self.customer = customer
        self.topic = topic
        self.deliverToInbox = deliverToInbox
        self.preprocessInboxAudio = preprocessInboxAudio
        self.vaultRootURL = vaultRootURL
        self.inboxRootURL = inboxRootURL
        self.recordingDate = recordingDate
        self.spec = spec
    }
}

struct ArchiveResult: Sendable {
    let vaultFileURL: URL
    let inboxFileURL: URL?
    var inboxErrorMessage: String? = nil
}

enum ArchiverError: LocalizedError {
    case noActiveTempFile
    case audioFileCreationFailed(Error)
    case missingResampler

    var errorDescription: String? {
        switch self {
        case .noActiveTempFile:
            return "当前没有可存储的临时录音文件。"
        case .audioFileCreationFailed(let error):
            return "创建临时音频封装文件失败：\(error.localizedDescription)"
        case .missingResampler:
            return "无法初始化 24kHz 混音重采样转换器。"
        }
    }
}

/// The writer queue owns the live encoder. Finalized sessions stay protected
/// until the naming sheet, quick-save or automatic archive commits them.
final class AudioFileArchiver: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "AudioFileArchiver")
    let writerQueue = DispatchQueue(label: "com.aibinzhang.echovault.writer", qos: .userInitiated,
                                    autoreleaseFrequency: .workItem)

    private var audioFile: AVAudioFile?
    let recoveryRoot: URL
    private var activeSession: RecordingRecovery?
    private var pending: [String: RecordingRecovery] = [:]
    private var writeError: Error?
    private let writerKey = DispatchSpecificKey<UInt8>()
    private var attemptedFrames: Int64 = 0
    private var writtenFrames: Int64 = 0
    private var firstWarning: String?
    private var rescueWriter: AVAudioFile?
    private var rescueBuffer: AVAudioPCMBuffer?
    private var rescueFrames: Int64 = 0
    private var rescueFailed = false
    private var activeSpec: OutputSpec = .naturalStereo

    private var stereoBuffer: AVAudioPCMBuffer?
    private var mono48kBuffer: AVAudioPCMBuffer?
    private var mono24kBuffer: AVAudioPCMBuffer?
    private var monoConverter: AVAudioConverter?

    private let maxChunkFrames = 16_384

    init(recoveryRoot: URL = RecordingRecovery.defaultRoot) {
        self.recoveryRoot = recoveryRoot
        writerQueue.setSpecific(key: writerKey, value: 1)
    }

    private func onWriter<T>(_ operation: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: writerKey) != nil { return try operation() }
        return try writerQueue.sync(execute: operation)
    }

    func markIncomplete(_ reason: String) {
        onWriter {
            guard let activeSession else { return }
            if let existing = firstWarning {
                guard !existing.contains(reason) else { return }
                firstWarning = existing + " " + reason
            } else {
                firstWarning = reason
            }
            // Keep the in-memory flag even on a full disk. Finalization retries.
            try? activeSession.noteProgress(attempted: attemptedFrames, written: writtenFrames, warning: firstWarning)
        }
    }

    func warning(for url: URL) -> String? {
        let session = onWriter { pending[url.standardizedFileURL.path] }
        return session?.warning
    }

    func saveIntent(_ intent: RecordingIntent, for url: URL) throws {
        guard let session = onWriter({ pending[url.standardizedFileURL.path] ?? (activeSession?.stream == url ? activeSession : nil) })
        else { throw ArchiverError.noActiveTempFile }
        try session.saveIntent(intent)
    }

    func beginSession(spec: OutputSpec, recordingDate: Date = Date()) throws -> URL {
        try writerQueue.sync {
            guard activeSession == nil else { throw RecoveryError.alreadyRecording }
            writeError = nil
            firstWarning = nil
            attemptedFrames = 0
            writtenFrames = 0
            rescueFrames = 0
            rescueFailed = false

            let settings: [String: Any]
            let processingFormat: AVAudioFormat

            switch spec {
            case .naturalStereo:
                settings = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000.0,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 128_000
                ]
                processingFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: 48_000.0,
                    channels: 2,
                    interleaved: false
                )!
                self.stereoBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: AVAudioFrameCount(maxChunkFrames))
                self.mono48kBuffer = nil
                self.mono24kBuffer = nil
                self.monoConverter = nil

            case .hdStereo:
                settings = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000.0,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 96_000
                ]
                processingFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: 48_000.0,
                    channels: 2,
                    interleaved: false
                )!
                self.stereoBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: AVAudioFrameCount(maxChunkFrames))
                self.mono48kBuffer = nil
                self.mono24kBuffer = nil
                self.monoConverter = nil

            case .compactMono:
                settings = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 24_000.0,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 64_000
                ]
                let fmt48 = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: 48_000.0,
                    channels: 1,
                    interleaved: false
                )!
                processingFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: 24_000.0,
                    channels: 1,
                    interleaved: false
                )!
                guard let conv = AVAudioConverter(from: fmt48, to: processingFormat) else {
                    throw ArchiverError.missingResampler
                }
                self.stereoBuffer = nil
                self.mono48kBuffer = AVAudioPCMBuffer(pcmFormat: fmt48, frameCapacity: AVAudioFrameCount(maxChunkFrames))
                self.mono24kBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: AVAudioFrameCount(maxChunkFrames / 2 + 256))
                self.monoConverter = conv
            }

            let session = try RecordingRecovery.create(in: recoveryRoot, date: recordingDate, spec: spec)
            do {
                let file = try AVAudioFile(
                    forWriting: session.stream,
                    settings: settings,
                    commonFormat: processingFormat.commonFormat,
                    interleaved: processingFormat.isInterleaved
                )
                self.audioFile = file
                self.activeSession = session
                self.activeSpec = spec
                session.prepareReserve()
                return session.stream
            } catch {
                try? session.remove()
                throw ArchiverError.audioFileCreationFailed(error)
            }
        }
    }

    @inline(__always)
    private static func softMixLimit(_ v: Float) -> Float {
        let a = abs(v)
        if a <= 0.72 { return v }
        let sign: Float = v >= 0 ? 1.0 : -1.0
        return sign * (0.72 + 0.23 * tanhf((a - 0.72) / 0.23))
    }

    /// Writes aligned 48kHz mic + stereo system buffers on `writerQueue`.
    @discardableResult
    func writeAlignedFramesOnWriterQueue(
        mic: UnsafePointer<Float>,
        systemLeft: UnsafePointer<Float>,
        systemRight: UnsafePointer<Float>,
        frameCount: Int
    ) -> Error? {
        guard frameCount > 0 else { return nil }
        if let writeError { return writeError }
        guard let audioFile else { return ArchiverError.noActiveTempFile }
        attemptedFrames += Int64(frameCount)
        do {
            try encode(mic: mic, systemLeft: systemLeft, systemRight: systemRight,
                       frameCount: frameCount, audioFile: audioFile)
        } catch {
            writeError = error
            activeSession?.releaseReserve()
            markIncomplete("音频写入中断，已接收 \(attemptedFrames) 帧，写入 \(writtenFrames) 帧。")
            logger.error("Audio write interrupted (\((error as NSError).code, privacy: .public))")
            return error
        }
        do {
            try activeSession?.checkpoint()
            return nil
        } catch {
            writeError = error
            activeSession?.releaseReserve()
            markIncomplete("录音已写入，但磁盘同步失败，请核对结尾。")
            logger.error("Audio checkpoint interrupted (\((error as NSError).code, privacy: .public))")
            return error
        }
    }

    /// The first failed block may have reached the encoder or disk. Preserve
    /// it in full, followed by the remaining buffers, without trying to splice
    /// an uncertain boundary into the primary M4A. Channels are mic, L and R.
    @discardableResult
    func rescueFramesOnWriterQueue(mic: UnsafePointer<Float>, systemLeft: UnsafePointer<Float>,
                                  systemRight: UnsafePointer<Float>, frameCount: Int) -> Bool {
        guard frameCount > 0, let session = activeSession, !rescueFailed else { return false }
        session.releaseReserve()
        do {
            if rescueWriter == nil {
                guard !FileManager.default.fileExists(atPath: session.tail.path) else { throw RecoveryError.fileChanged }
                // A channel count alone can only describe mono/stereo here.
                // Preserve all three independent sources without a speaker matrix.
                guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3)
                else { throw RecoveryError.unreadable }
                let diskFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                               interleaved: true, channelLayout: layout)
                let writer = try AVAudioFile(forWriting: session.tail, settings: diskFormat.settings,
                                             commonFormat: .pcmFormatFloat32, interleaved: false)
                rescueWriter = writer
                rescueBuffer = AVAudioPCMBuffer(pcmFormat: writer.processingFormat,
                                                 frameCapacity: AVAudioFrameCount(maxChunkFrames))
            }
            guard let rescueWriter, let rescueBuffer, let data = rescueBuffer.floatChannelData else {
                throw RecoveryError.unreadable
            }
            var offset = 0
            while offset < frameCount {
                let count = min(maxChunkFrames, frameCount - offset)
                rescueBuffer.frameLength = AVAudioFrameCount(count)
                data[0].update(from: mic.advanced(by: offset), count: count)
                data[1].update(from: systemLeft.advanced(by: offset), count: count)
                data[2].update(from: systemRight.advanced(by: offset), count: count)
                try rescueWriter.write(from: rescueBuffer)
                rescueFrames += Int64(count)
                offset += count
            }
            return true
        } catch {
            rescueFailed = true
            markIncomplete(rescueFrames == 0 ? "未能写入 CAF 尾音。" : "CAF 尾音只写入了一部分。")
            return false
        }
    }

    private func closeRescueWriter(verify: Bool) {
        rescueWriter?.close()
        rescueWriter = nil
        rescueBuffer = nil
        guard verify, let activeSession else { return }
        if rescueFrames > 0 {
            do {
                try RecordingRecovery.syncFile(activeSession.tail)
                let file = try AVAudioFile(forReading: activeSession.tail)
                guard file.length == rescueFrames, file.fileFormat.channelCount == 3,
                      file.fileFormat.sampleRate == 48_000 else { throw RecoveryError.unreadable }
                markIncomplete("另存三声道 CAF 尾音 \(rescueFrames) 帧，可能与主录音重叠。")
            } catch {
                markIncomplete("CAF 尾音已尝试写入，但未能确认同步或完整性。")
            }
        } else if writeError != nil && !rescueFailed {
            markIncomplete("未生成单独的 CAF 尾音。")
        }
    }

    private func encode(mic: UnsafePointer<Float>, systemLeft: UnsafePointer<Float>,
                        systemRight: UnsafePointer<Float>, frameCount: Int, audioFile: AVAudioFile) throws {
        var offset = 0
        while offset < frameCount {
            let chunk = min(maxChunkFrames, frameCount - offset)
            let mPtr = mic.advanced(by: offset)
            let slPtr = systemLeft.advanced(by: offset)
            let srPtr = systemRight.advanced(by: offset)

            switch activeSpec {
            case .naturalStereo:
                guard let stereoBuffer,
                      let ch0 = stereoBuffer.floatChannelData?[0],
                      let ch1 = stereoBuffer.floatChannelData?[1] else { throw RecoveryError.unreadable }
                stereoBuffer.frameLength = AVAudioFrameCount(chunk)
                func mix(_ input: UnsafePointer<Float>, into channel: UnsafeMutablePointer<Float>) {
                    vDSP_vadd(mPtr, 1, input, 1, channel, 1, vDSP_Length(chunk))
                    var peak: Float = 0
                    vDSP_maxmgv(channel, 1, &peak, vDSP_Length(chunk))
                    if peak > 0.72 {
                        for i in 0..<chunk { channel[i] = Self.softMixLimit(channel[i]) }
                    }
                }
                mix(slPtr, into: ch0)
                mix(srPtr, into: ch1)
                try audioFile.write(from: stereoBuffer)

            case .hdStereo:
                guard let stereoBuffer,
                      let ch0 = stereoBuffer.floatChannelData?[0],
                      let ch1 = stereoBuffer.floatChannelData?[1] else { throw RecoveryError.unreadable }
                stereoBuffer.frameLength = AVAudioFrameCount(chunk)
                ch0.update(from: mPtr, count: chunk)
                for i in 0..<chunk {
                    ch1[i] = (slPtr[i] + srPtr[i]) * 0.5
                }
                try audioFile.write(from: stereoBuffer)

            case .compactMono:
                guard let mono48kBuffer,
                      let mono24kBuffer,
                      let monoConverter,
                      let srcDst = mono48kBuffer.floatChannelData?[0] else { throw ArchiverError.missingResampler }
                mono48kBuffer.frameLength = AVAudioFrameCount(chunk)
                for i in 0..<chunk {
                    let sysMono = (slPtr[i] + srPtr[i]) * 0.5
                    srcDst[i] = Self.softMixLimit(mPtr[i] * 0.75 + sysMono * 0.75)
                }

                let expected24k = min(Int(mono24kBuffer.frameCapacity), max(1, chunk / 2 + 16))
                mono24kBuffer.frameLength = AVAudioFrameCount(expected24k)
                var provided = false
                var convErr: NSError?
                let conversion = monoConverter.convert(to: mono24kBuffer, error: &convErr) { _, outStatus in
                    if provided {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    provided = true
                    outStatus.pointee = .haveData
                    return mono48kBuffer
                }

                if let convErr { throw convErr }
                guard conversion != .error else { throw ArchiverError.missingResampler }
                if mono24kBuffer.frameLength > 0 {
                    try audioFile.write(from: mono24kBuffer)
                }
            }
            offset += chunk
            writtenFrames += Int64(chunk)
        }
    }

    func markQuickSave(to directory: URL) throws {
        try onWriter {
            guard let activeSession else { throw ArchiverError.noActiveTempFile }
            try activeSession.markQuickSave(to: directory)
        }
    }

    func finalizeTempFile() -> URL? {
        let session = writerQueue.sync {
            activeSession?.releaseReserve()
            if writeError == nil {
                do { try flushResampler() }
                catch {
                    writeError = error
                    markIncomplete("录音结尾重采样写入失败，请核对已保全部分。")
                }
            }
            closeRescueWriter(verify: true)
            closeFileInternal()
            if let activeSession {
                do {
                    try activeSession.noteProgress(attempted: attemptedFrames, written: writtenFrames, warning: firstWarning)
                } catch {
                    markIncomplete("未能同步最终帧数，请核对录音。")
                }
            }
            defer { activeSession = nil }
            return activeSession
        }
        guard let session else { return nil }
        do {
            return try finish(session).url
        } catch {
            logger.error("Kept unsealed audio for recovery (\((error as NSError).code, privacy: .public))")
            return nil
        }
    }

    private func finish(_ session: RecordingRecovery) throws -> RecoveredRecording {
        let clip: RecoveredRecording
        do { clip = try session.finalize() }
        catch {
            session.notePackagingFailure()
            if session.hasBackup || session.hasBacklog { throw RecoveryError.tailOnly }
            throw error
        }
        writerQueue.sync { pending[clip.url.standardizedFileURL.path] = session }
        return clip
    }

    func recoverRecordings(onFailure: (Error) -> Void = { _ in }) throws -> [RecoveredRecording] {
        try recoverRecordings(onIssue: { _, _ in }, onFailure: onFailure)
    }

    func recoverSingle(in directory: URL) throws -> RecoveredRecording? {
        guard directory.deletingLastPathComponent().standardizedFileURL.path == recoveryRoot.standardizedFileURL.path
        else { throw RecoveryError.unsafeDestination }
        guard let session = try RecordingRecovery.claim(directory) else { return nil }
        if session.publishedURL != nil {
            try session.finishPublication()
            return nil
        }
        guard !session.hasCommittedPublication else { throw RecoveryError.fileChanged }
        return try finish(session)
    }

    func recoverRecordings(onIssue: (URL, Error) -> Void, onFailure: (Error) -> Void = { _ in }) throws -> [RecoveredRecording] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: recoveryRoot.path) else { return [] }
        let directories = try fm.contentsOfDirectory(at: recoveryRoot, includingPropertiesForKeys: nil,
                                                       options: .skipsHiddenFiles)
        var recovered: [RecoveredRecording] = []
        for directory in directories {
            do {
                guard let session = try RecordingRecovery.claim(directory) else { continue }
                if session.publishedURL != nil {
                    // Publication survived a crash or a failed source deletion.
                    try session.finishPublication()
                    continue
                }
                guard !session.hasCommittedPublication else { throw RecoveryError.fileChanged }
                guard fm.fileExists(atPath: session.stream.path) || fm.fileExists(atPath: session.ready.path) ||
                      session.hasPendingStage else {
                    if session.hasBackup || session.hasBacklog { throw RecoveryError.tailOnly }
                    // A previous run completed the atomic move, but not cleanup.
                    try session.remove()
                    continue
                }
                recovered.append(try finish(session))
            } catch {
                logger.warning("Recording retained for retry (\((error as NSError).code, privacy: .public))")
                onIssue(directory, error)
                onFailure(error)
            }
        }
        return recovered.sorted { $0.recordingDate < $1.recordingDate }
    }

    @discardableResult
    func discardTempFile() -> Result<Void, Error> {
        writerQueue.sync {
            closeRescueWriter(verify: false)
            closeFileInternal()
            defer { activeSession = nil }
            return Result { try activeSession?.remove(discard: true) }
        }
    }

    @discardableResult
    func discardFile(at tempURL: URL) -> Result<Void, Error> {
        Result {
            if let session = writerQueue.sync(execute: { pending[tempURL.standardizedFileURL.path] }) {
                try session.remove(discard: true)
                release(tempURL)
            } else {
                _ = try RecordingFileIdentity(tempURL)
                guard unlink(tempURL.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }

    // An automatic recovery with an unavailable destination must be claimable
    // on an in-app retry. Keep the verified audio in its session directory.
    func release(_ url: URL) {
        _ = writerQueue.sync { pending.removeValue(forKey: url.standardizedFileURL.path) }
    }

    private func publish(_ source: URL, to destination: URL) throws {
        let session = onWriter { pending[source.standardizedFileURL.path] }
        try Self.validateDestination(destination, recoveryRoot: recoveryRoot)
        if session?.publishedURL == nil {
            // Record the final identity before the atomic rename. On a different
            // volume the durable staging copy has its own device and inode.
            try session?.preparePublication(to: destination, moving: source)
            if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
                guard errno == EXDEV else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                try Self.copyAtomically(source, to: destination) { stage in
                    try Self.validateDestination(destination, recoveryRoot: self.recoveryRoot)
                    try session?.preparePublication(to: destination, moving: stage)
                }
                if session == nil { try? FileManager.default.removeItem(at: source) }
            }
        }
        if let session {
            // A cleanup failure does not turn a completed publication into a
            // failed archive. The next scan will match the stored receipt.
            do { try session.finishPublication() }
            catch { logger.warning("Published recording needs deferred cleanup") }
            release(source)
        }
    }

    static func copyAtomically(_ source: URL, to destination: URL) throws {
        try copyAtomically(source, to: destination, beforeMove: { _ in })
    }

    static func copyAtomically(_ source: URL, to destination: URL,
                                       beforeMove: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let original = try RecordingFileIdentity(source)
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID()).tmp")
        defer { try? fm.removeItem(at: stage) }
        try fm.copyItem(at: source, to: stage)
        try RecordingRecovery.syncFile(stage)
        let staged = try RecordingFileIdentity(stage)
        guard original.matches(source), staged.size == original.size else { throw RecoveryError.fileChanged }
        try beforeMove(stage)
        guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func validateDestination(_ url: URL, recoveryRoot: URL = RecordingRecovery.defaultRoot) throws {
        guard url.isFileURL, !url.path.isEmpty else { throw RecoveryError.unsafeDestination }
        func canonical(_ value: URL) -> [String] {
            // Resolve even when the actual file or the year/month subfolders
            // have not been created yet.
            var parent = value.standardizedFileURL
            var tail: [String] = []
            while parent.path != "/" && !FileManager.default.fileExists(atPath: parent.path) {
                tail.append(parent.lastPathComponent)
                parent.deleteLastPathComponent()
            }
            return (parent.resolvingSymlinksInPath().standardizedFileURL.pathComponents + Array(tail.reversed()))
                .map { $0.precomposedStringWithCanonicalMapping.lowercased() }
        }
        let candidate = canonical(url)
        for root in [recoveryRoot, RecordingRecovery.defaultRoot] {
            let jobs = root.deletingLastPathComponent().appendingPathComponent("DeliveryJobs", isDirectory: true)
            if candidate.starts(with: canonical(root)) || candidate.starts(with: canonical(jobs)) {
                throw RecoveryError.unsafeDestination
            }
        }
    }

    static func validateFilename(category: String, customer: String, topic: String) throws {
        let parts = [category, customer, topic]
        let safeCustomer = sanitizePathComponent(customer, fallback: "")
        let safeTopic = sanitizePathComponent(topic, fallback: "日常沟通")
        // Leave room for the timestamp, collision counter and segment label.
        guard parts.allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              sanitizePathComponent(category, fallback: "客户沟通").utf8.count <= 255,
              safeCustomer.utf8.count + safeTopic.utf8.count <= 196 else {
            throw RecoveryError.invalidName
        }
    }

    /// Stage 3: Finalizes the active session (if still open) and archives it.
    func archive(request: ArchiveRequest) throws -> ArchiveResult {
        guard let sourceURL = finalizeTempFile() else {
            throw ArchiverError.noActiveTempFile
        }
        return try archiveFile(at: sourceURL, request: request)
    }

    /// Stage 3: Moves a finalized temp file at `sourceURL` into `Vault/YYYY/YYYY-MM/Category/[Customer]/...`
    /// and, if enabled, atomically delivers a copy into `_inbox` via same-volume staging + `moveItem`.
    func archiveFile(at sourceURL: URL, request: ArchiveRequest,
                     beforePublish: ((URL) throws -> Void)? = nil) throws -> ArchiveResult {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw ArchiverError.noActiveTempFile
        }

        let fm = FileManager.default
        try Self.validateFilename(category: request.category, customer: request.customer, topic: request.topic)
        let session = onWriter { pending[sourceURL.standardizedFileURL.path] }
        let allowDelivery = session?.warning == nil
        let targetVaultURL = session?.publishedURL ?? Self.buildVaultFileURL(for: request, fileManager: fm)
        try Self.validateDestination(targetVaultURL, recoveryRoot: recoveryRoot)
        let targetVaultDir = targetVaultURL.deletingLastPathComponent()

        try fm.createDirectory(at: targetVaultDir, withIntermediateDirectories: true)
        try Self.validateDestination(targetVaultURL, recoveryRoot: recoveryRoot)
        try beforePublish?(targetVaultURL)
        try publish(sourceURL, to: targetVaultURL)

        // The permanent copy already exists. A failed optional delivery must
        // not cause a retry against a moved source or duplicate the recording.
        var result = ArchiveResult(vaultFileURL: targetVaultURL, inboxFileURL: nil)
        if request.deliverToInbox && allowDelivery {
            do {
                try Self.validateDestination(request.inboxRootURL, recoveryRoot: recoveryRoot)
                try fm.createDirectory(at: request.inboxRootURL, withIntermediateDirectories: true)
                try Self.validateDestination(request.inboxRootURL, recoveryRoot: recoveryRoot)
                let inbox = Self.buildInboxFileURL(for: request, vaultFilename: targetVaultURL.lastPathComponent, fileManager: fm)
                let rawDestination: URL
                if request.preprocessInboxAudio {
                    let work = request.inboxRootURL.appendingPathComponent(".echovault-source-\(UUID())", isDirectory: true)
                    try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    rawDestination = work.appendingPathComponent(inbox.lastPathComponent)
                } else {
                    rawDestination = inbox
                }
                try Self.copyAtomically(targetVaultURL, to: rawDestination)
                result = ArchiveResult(vaultFileURL: targetVaultURL, inboxFileURL: rawDestination)
            } catch {
                result.inboxErrorMessage = error.localizedDescription
                logger.error("Vault saved, inbox delivery failed (\((error as NSError).code, privacy: .public))")
            }
        }
        return result
    }

    /// Flat quick-save: moves a finalized temp file directly into `directory` without creating
    /// year/month/category/customer subfolders and without touching Vault or `_inbox`.
    func quickSaveFile(at sourceURL: URL, to directory: URL, topic: String, recordingDate: Date) throws -> URL {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw ArchiverError.noActiveTempFile
        }

        let fm = FileManager.default
        try Self.validateFilename(category: "", customer: "", topic: topic)
        try Self.validateDestination(directory, recoveryRoot: recoveryRoot)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let (_, _, timestampPrefix) = Self.formattedDateComponents(from: recordingDate)
        let safeTopic = Self.sanitizePathComponent(topic, fallback: "随手存")
        let baseName = "\(timestampPrefix)_\(safeTopic)"
        let session = onWriter { pending[sourceURL.standardizedFileURL.path] }
        let targetURL = session?.publishedURL ??
            Self.uniqueFileURL(in: directory, baseName: baseName, ext: "m4a", fileManager: fm)
        if session?.publishedURL == nil { try session?.markQuickSave(to: directory) }

        try publish(sourceURL, to: targetURL)
        return targetURL
    }

    private func flushResampler() throws {
        guard activeSpec == .compactMono, writtenFrames > 0,
              let monoConverter, let mono24kBuffer, let audioFile else { return }
        // A streaming converter can retain delayed samples until endOfStream.
        // Bound the drain even if a driver returns an unexpected status.
        for _ in 0..<4 {
            var error: NSError?
            mono24kBuffer.frameLength = 0
            let status = monoConverter.convert(to: mono24kBuffer, error: &error) { _, state in
                state.pointee = .endOfStream
                return nil
            }
            if let error { throw error }
            guard status != .error else { throw ArchiverError.missingResampler }
            if mono24kBuffer.frameLength > 0 { try audioFile.write(from: mono24kBuffer) }
            if status == .endOfStream || mono24kBuffer.frameLength == 0 { return }
        }
        throw ArchiverError.missingResampler
    }

    private func closeFileInternal() {
        audioFile?.close()
        audioFile = nil
        stereoBuffer = nil
        mono48kBuffer = nil
        mono24kBuffer = nil
        monoConverter = nil
    }

    // MARK: - Path Builders & Filename Sanitization

    static func previewVaultRelativePath(
        category: String,
        customer: String,
        topic: String,
        date: Date = Date(),
        vaultRootURL: URL? = nil
    ) -> String {
        guard let root = vaultRootURL else {
            let (year, month, timestamp) = formattedDateComponents(from: date)
            let categoryPart = sanitizePathComponent(category, fallback: "客户沟通")
            let customerPart = sanitizePathComponent(customer, fallback: "")
            let topicPart = sanitizePathComponent(topic, fallback: "日常沟通")
            let tail = customerPart.isEmpty ? "\(timestamp)_\(topicPart).m4a" :
                "\(customerPart)/\(timestamp)_\(customerPart)_\(topicPart).m4a"
            return "\(year)/\(month)/\(categoryPart)/\(tail)"
        }
        let request = ArchiveRequest(category: category, customer: customer, topic: topic,
                                     deliverToInbox: false, vaultRootURL: root, inboxRootURL: root,
                                     recordingDate: date, spec: .naturalStereo)
        let url = buildVaultFileURL(for: request)
        return url.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
    }

    static func buildVaultFileURL(for request: ArchiveRequest, fileManager: FileManager = .default) -> URL {
        let (yearStr, monthStr, timestampPrefix) = formattedDateComponents(from: request.recordingDate)
        let safeCat = sanitizePathComponent(request.category, fallback: "客户沟通")
        let safeCustomer = sanitizePathComponent(request.customer, fallback: "")
        let safeTopic = sanitizePathComponent(request.topic, fallback: "日常沟通")

        var dir = request.vaultRootURL
            .appendingPathComponent(yearStr, isDirectory: true)
            .appendingPathComponent(monthStr, isDirectory: true)
            .appendingPathComponent(safeCat, isDirectory: true)

        let baseName: String
        if safeCustomer.isEmpty {
            baseName = "\(timestampPrefix)_\(safeTopic)"
        } else {
            dir = dir.appendingPathComponent(safeCustomer, isDirectory: true)
            baseName = "\(timestampPrefix)_\(safeCustomer)_\(safeTopic)"
        }

        return uniqueFileURL(in: dir, baseName: baseName, ext: "m4a", fileManager: fileManager)
    }

    static func buildInboxFileURL(for request: ArchiveRequest, vaultFilename: String, fileManager: FileManager = .default) -> URL {
        let stem = (vaultFilename as NSString).deletingPathExtension

        if request.preprocessInboxAudio {
            let normalizedStem: String
            if stem.hasSuffix("_64k_mono") {
                normalizedStem = String(stem.dropLast("_64k_mono".count))
            } else {
                normalizedStem = stem
            }
            let base = normalizedStem.isEmpty ? stem : normalizedStem
            let existingNames = (try? fileManager.contentsOfDirectory(atPath: request.inboxRootURL.path)) ?? []
            let existingSet = Set(existingNames)

            var candidateBase = base
            var suffix = 1
            while inboxStemHasCollision(baseName: candidateBase, existingNames: existingNames, existingSet: existingSet) {
                candidateBase = "\(base)_\(suffix)"
                suffix += 1
            }
            return request.inboxRootURL.appendingPathComponent("\(candidateBase).m4a")
        }

        let finalStem: String
        switch request.spec {
        case .naturalStereo, .hdStereo:
            finalStem = stem
        case .compactMono:
            finalStem = stem.hasSuffix("_64k_mono") ? stem : "\(stem)_64k_mono"
        }
        return uniqueFileURL(in: request.inboxRootURL, baseName: finalStem, ext: "m4a", fileManager: fileManager)
    }

    private static func inboxStemHasCollision(baseName: String, existingNames: [String], existingSet: Set<String>) -> Bool {
        if existingSet.contains("\(baseName).m4a")
            || existingSet.contains("\(baseName)_64k_mono.m4a")
            || existingSet.contains("\(baseName)_64k_mono.mp3") {
            return true
        }
        let partPrefix = "\(baseName)_part01_"
        return existingNames.contains { $0.hasPrefix(partPrefix) }
    }

    private static func uniqueFileURL(in directory: URL, baseName: String, ext: String, fileManager: FileManager) -> URL {
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 1
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)_\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    static func sanitizePathComponent(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        let cleaned = trimmed
            .components(separatedBy: forbidden)
            .joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? fallback : cleaned
    }

    static func formattedDateComponents(from date: Date) -> (year: String, yearMonth: String, timestamp: String) {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let y = comps.year ?? 2026
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let hh = comps.hour ?? 0
        let mm = comps.minute ?? 0

        let yearStr = String(format: "%04d", y)
        let yearMonthStr = String(format: "%04d-%02d", y, m)
        let tsStr = String(format: "%04d%02d%02d_%02d%02d", y, m, d, hh, mm)
        return (yearStr, yearMonthStr, tsStr)
    }
}
