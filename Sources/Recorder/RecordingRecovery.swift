import AVFoundation
import Darwin
import Foundation

struct RecordingIntent: Codable, Equatable, Sendable {
    var category: String
    var customer: String
    var topic: String
    var deliverToInbox: Bool
    var preprocessInboxAudio: Bool
    var vaultRootURL: URL
    var inboxRootURL: URL
    var requiresExplicitSave: Bool? = nil
    var prepScript: URL? = nil
}

struct RecoveredRecording: Sendable {
    let url: URL
    let recordingDate: Date
    let spec: OutputSpec
    let quickSaveDirectory: URL?
    var intent: RecordingIntent? = nil
    var warning: String? = nil
}

enum RecoveryError: LocalizedError {
    case unreadable
    case missingMetadata
    case packagingFailed(Int32)
    case alreadyRecording
    case timedOut
    case unsafeDestination
    case invalidName
    case fileChanged
    case tailOnly

    var errorDescription: String? {
        switch self {
        case .unreadable: return "未能验证录音，已保留恢复文件。"
        case .missingMetadata: return "缺少录音清单。请手动导出到本地目录。"
        case .packagingFailed(let code): return "录音封装失败（\(code)），已保留恢复文件。"
        case .alreadyRecording: return "上一段录音仍在写入。"
        case .timedOut: return "音频处理超时，已保留原始文件，请稍后重试。"
        case .unsafeDestination: return "请选择恢复目录以外的存储位置。"
        case .invalidName: return "分类、客户或主题过长或包含换行等控制字符，请调整后再存储。"
        case .fileChanged: return "文件已被移动或替换，请检查原件和目标位置后重试。"
        case .tailOnly: return "主录音未能封装，已保留备用数据，请另选有空间的目录手动导出并核对。"
        }
    }
}

/// A rename on one volume preserves the identity of its staging file. Use
/// that property to distinguish a completed move from an unrelated namesake.
struct RecordingFileIdentity: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanos: Int64

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw RecoveryError.fileChanged }
        device = Int32(info.st_dev)
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanos = Int64(info.st_mtimespec.tv_nsec)
    }

    func matches(_ url: URL) -> Bool { (try? Self(url)) == self }
}

/// Child output can contain names, paths and arbitrary script diagnostics.
/// Never pipe it into the UI, a system log or a shared temporary file.
enum AudioSubprocess {
    static func run(_ executable: String, arguments: [String],
                    environment: [String: String]? = nil, timeout: TimeInterval) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 1)
            }
            throw RecoveryError.timedOut
        }
        return process.terminationStatus
    }
}

/// One private directory per recording. The lease spans capture, naming and
/// publication. All updates to the manifest are serialized independently of
/// the live audio writer so a draft cannot overwrite a commit receipt.
final class RecordingRecovery {
    static let defaultRoot = RecordingCatalogStore.defaultRoot
        .appending(path: "Recovery", directoryHint: .isDirectory)

    private struct Publication: Codable {
        let destination: URL
        let identity: RecordingFileIdentity
        var committed: Bool? = nil
    }

    private struct Metadata: Codable {
        let recordingDate: Date
        let spec: OutputSpec
        var quickSaveDirectory: URL?
        var intent: RecordingIntent?
        var warning: String?
        var attemptedFrames: Int64?
        var writtenFrames: Int64?
        var publication: Publication?
        var packingName: String?
    }

    let directory: URL
    private let lease: FileHandle
    private let lock = NSLock()
    private let reserveLock = NSLock()
    private var reserve: FileHandle?
    private var reserveReleased = false
    private var metadata: Metadata
    private var streamHandle: FileHandle?
    private var lastSync = ProcessInfo.processInfo.systemUptime

    var stream: URL { directory.appendingPathComponent("capture.aac") }
    var ready: URL { directory.appendingPathComponent("ready.m4a") }
    var tail: URL { directory.appendingPathComponent("tail.caf") }
    private var journalCAF: URL { directory.appendingPathComponent("journal.caf") }
    private var journalPCM: URL { directory.appendingPathComponent(CrashTail.name) }
    var hasTail: Bool { [tail, journalCAF].contains { ((try? RecordingFileIdentity($0).size) ?? 0) > 0 } }
    var hasBackup: Bool { hasTail || ((try? RecordingFileIdentity(journalPCM).size) ?? 0) > 0 }
    private var manifest: URL { directory.appendingPathComponent("recording.json") }
    var warning: String? { lock.withLock { metadata.warning } }
    var publishedURL: URL? {
        guard let commit = lock.withLock({ metadata.publication }),
              commit.identity.matches(commit.destination) else { return nil }
        return commit.destination
    }
    var hasCommittedPublication: Bool { lock.withLock { metadata.publication?.committed == true } }

    private init(directory: URL, lease: FileHandle, metadata: Metadata) {
        self.directory = directory
        self.lease = lease
        self.metadata = metadata
    }

    private static func acquire(_ directory: URL) throws -> FileHandle? {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return handle
    }

    /// Reserve enough for sixty seconds of three-channel float PCM and
    /// metadata. The unlinked file cannot survive a process crash. Running
    /// this best-effort operation off the capture path keeps startup bounded.
    func prepareReserve() {
        let url = directory.appendingPathComponent(".reserve-\(UUID().uuidString)")
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard unlink(url.path) == 0 else { try? file.close(); return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, !self.reserveLock.withLock({ self.reserveReleased }) else {
                try? file.close()
                return
            }
            var space = fstore_t()
            space.fst_flags = UInt32(F_ALLOCATEALL)
            space.fst_posmode = Int32(F_PEOFPOSMODE)
            space.fst_offset = 0
            // Keep room for normal recording even on a nearly full volume.
            var volume = statfs()
            let available = fstatfs(fd, &volume) == 0 ? UInt64(volume.f_bavail) * UInt64(volume.f_bsize) : 0
            let mib: UInt64 = 1_048_576
            space.fst_length = available >= 128 * mib ? 36 * 1_024 * 1_024 : 8 * 1_024 * 1_024
            guard available > 16 * mib, fcntl(fd, F_PREALLOCATE, &space) == 0 else {
                try? file.close()
                return
            }
            self.reserveLock.withLock {
                if self.reserveReleased { try? file.close() }
                else { self.reserve = file }
            }
        }
    }

    func releaseReserve() {
        let file = reserveLock.withLock { () -> FileHandle? in
            reserveReleased = true
            defer { reserve = nil }
            return reserve
        }
        try? file?.close()
    }

    static func create(in root: URL, date: Date, spec: OutputSpec) throws -> RecordingRecovery {
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard let lease = try acquire(directory) else { throw RecoveryError.alreadyRecording }
        let session = RecordingRecovery(directory: directory, lease: lease,
                                        metadata: Metadata(recordingDate: date, spec: spec))
        try session.saveMetadata()
        return session
    }

    static func claim(_ directory: URL) throws -> RecordingRecovery? {
        guard UUID(uuidString: directory.lastPathComponent) != nil,
              let lease = try acquire(directory) else { return nil }
        let manifest = directory.appendingPathComponent("recording.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            if entries.allSatisfy({ $0.hasPrefix(".") }) {
                _ = rmdir(directory.path)
                return nil
            }
            throw RecoveryError.missingMetadata
        }
        _ = try RecordingFileIdentity(manifest)
        let metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: manifest))
        if (metadata.writtenFrames == nil || metadata.warning != nil) && metadata.publication?.committed != true {
            // A killed process cannot drain the AAC encoder or alignment queue.
            // Never let an optional damaged tail prevent recovery of the main file.
            try? CrashTail.restore(in: directory)
        }
        let recovered = RecordingRecovery(directory: directory, lease: lease, metadata: metadata)
        recovered.repairInterruptedRecording()
        return recovered
    }

    private var backlog: URL { directory.appendingPathComponent("Backlog", isDirectory: true) }
    // Restrict export/cleanup to our own regular audio parts. Never follow
    // a link or recursively remove an independent file in this directory.
    private static func parts(in folder: URL) -> [URL] {
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { file in
            let fields = file.deletingPathExtension().lastPathComponent.split(separator: "-", maxSplits: 2)
            return file.pathExtension == "caf" && fields.count == 3 &&
                   (fields[0] == "mic" || fields[0] == "system") && Int64(fields[1]) != nil &&
                   UUID(uuidString: String(fields[2])) != nil && (try? RecordingFileIdentity(file)) != nil
        }
    }

    var hasBacklog: Bool { !Self.parts(in: backlog).isEmpty }

    /// Only called with the directory lease held and before handing this
    /// session to the UI. An existing ready file is never edited or appended.
    private func repairInterruptedRecording() {
        let fm = FileManager.default
        guard metadata.writtenFrames == nil, metadata.publication == nil, !hasPendingStage,
              !fm.fileExists(atPath: ready.path) else { return }
        if hasBacklog {
            metadata.warning = "录音时写入积压，Backlog 中仍有分路 CAF，请保留并核对。"
            try? saveMetadata()
            return
        }
        guard let window = try? CrashTail.window(in: directory), let offset = window.offset48 else { return }
        let primary = directory.appendingPathComponent(".base-\(UUID()).m4a")
        let output = directory.appendingPathComponent(".splice-\(UUID()).m4a")
        defer {
            try? fm.removeItem(at: primary)
            try? fm.removeItem(at: output)
        }
        let packaged = (try? Self.package(stream, into: primary)) != nil
        guard packaged || offset == 0 else { return }
        let chosen: URL
        let message: String
        do {
            let goal = try RecoverySplice.render(primary: packaged ? primary : nil, output: output,
                                                 spec: metadata.spec, offset48: offset, tracks: window.tracks)
            try Self.syncFile(output)
            let duration = try Self.verify(output, fullDecode: true)
            let file = try AVAudioFile(forReading: output)
            guard file.fileFormat.channelCount == (metadata.spec == .compactMono ? 1 : 2),
                  file.fileFormat.sampleRate == (metadata.spec == .compactMono ? 24_000 : 48_000),
                  abs(duration * 48_000 - Double(goal)) <= 2 else { throw RecoveryError.unreadable }
            chosen = output
            message = offset > 0 ? "已自动拼接备用末段" : "已从备用音频自动重建短录音"
        } catch {
            guard packaged else { return }
            chosen = primary
            message = "无法可靠拼接，已单独保留备用片段"
        }
        guard renamex_np(chosen.path, ready.path, UInt32(RENAME_EXCL)) == 0 else { return }
        _ = fsync(lease.fileDescriptor)
        metadata.warning = "录音异常中断。\(message)，请核对录音。原始 AAC 和可用的 CAF、PCM 独立保留。"
        try? saveMetadata()
    }

    func markQuickSave(to directory: URL) throws {
        try lock.withLock {
            metadata.quickSaveDirectory = directory
            metadata.intent = nil
            try saveMetadata()
        }
    }

    func saveIntent(_ intent: RecordingIntent) throws {
        try lock.withLock {
            if let publication = metadata.publication, publication.identity.matches(publication.destination) {
                throw RecoveryError.fileChanged
            }
            let prior = metadata.intent
            let policyChanged = metadata.quickSaveDirectory != nil ||
                prior?.deliverToInbox != intent.deliverToInbox ||
                prior?.requiresExplicitSave != intent.requiresExplicitSave ||
                prior?.preprocessInboxAudio != intent.preprocessInboxAudio ||
                prior?.vaultRootURL != intent.vaultRootURL || prior?.inboxRootURL != intent.inboxRootURL ||
                prior?.prepScript != intent.prepScript
            metadata.quickSaveDirectory = nil
            metadata.intent = intent
            // Draft text is replaced atomically. Reserve a device-wide flush
            // for routing changes and final commit, rather than each keystroke.
            try saveMetadata(forceSync: policyChanged)
        }
    }

    func noteProgress(attempted: Int64, written: Int64, warning: String?) throws {
        try lock.withLock {
            metadata.attemptedFrames = attempted
            metadata.writtenFrames = written
            if let warning { metadata.warning = warning }
            try saveMetadata()
        }
    }

    func notePackagingFailure() {
        lock.withLock {
            if metadata.warning == nil {
                metadata.warning = "上次封装或磁盘同步中断，请核对恢复后的录音。"
            }
            try? saveMetadata()
        }
    }

    func preparePublication(to destination: URL, moving staged: URL) throws {
        try lock.withLock {
            metadata.publication = Publication(destination: destination, identity: try RecordingFileIdentity(staged))
            try saveMetadata()
        }
    }

    private func saveMetadata(forceSync: Bool = true) throws {
        try JSONEncoder().encode(metadata).write(to: manifest, options: .atomic)
        guard forceSync else { return }
        try Self.syncFile(manifest)
        _ = fsync(lease.fileDescriptor)
    }

    func checkpoint(force: Bool = false) throws {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastSync >= 1 else { return }
        if streamHandle == nil { streamHandle = try FileHandle(forWritingTo: stream) }
        if let streamHandle { try Self.flush(streamHandle) }
        lastSync = now
    }

    private static func flush(_ handle: FileHandle) throws {
        while fcntl(handle.fileDescriptor, F_FULLFSYNC) != 0 {
            let code = errno
            if code == EINTR { continue }
            // Only fall back on volumes that do not implement F_FULLFSYNC.
            // A real disk error must reach the recording rescue path.
            guard code == ENOTSUP || code == EOPNOTSUPP || code == ENOTTY || code == EINVAL || code == ENOSYS else {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            try handle.synchronize()
            return
        }
    }

    static func syncFile(_ url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try flush(file)
    }

    static func verify(_ url: URL, fullDecode: Bool = false) throws -> TimeInterval {
        _ = try RecordingFileIdentity(url)
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0, file.fileFormat.sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: fullDecode ? 32_768 : 4096)
        else { throw RecoveryError.unreadable }
        if fullDecode {
            var decoded: Int64 = 0
            while decoded < file.length {
                let count = AVAudioFrameCount(min(file.length - decoded, Int64(buffer.frameCapacity)))
                try file.read(into: buffer, frameCount: count)
                guard buffer.frameLength > 0 else { throw RecoveryError.unreadable }
                decoded += Int64(buffer.frameLength)
            }
            return Double(decoded) / file.fileFormat.sampleRate
        }
        try file.read(into: buffer)
        guard buffer.frameLength > 0 else { throw RecoveryError.unreadable }
        if file.length > 8192 {
            file.framePosition = file.length - 4096
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { throw RecoveryError.unreadable }
        }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    @discardableResult
    private static func package(_ stream: URL, into stage: URL) throws -> TimeInterval {
        _ = try RecordingFileIdentity(stream)
        let status = try AudioSubprocess.run("/usr/bin/afconvert",
            arguments: ["-f", "m4af", "-d", "0", stream.path, stage.path], timeout: 120)
        guard status == 0 else { throw RecoveryError.packagingFailed(status) }
        let duration = try verify(stage, fullDecode: true)
        try syncFile(stage)
        return duration
    }

    /// Metadata-less recordings are never distributed automatically. A manual
    /// export makes a separate local copy and leaves the original untouched.
    static func exportUnclassified(_ directory: URL, to destination: URL) throws -> URL {
        guard let first = try exportFiles(directory, to: destination).first else { throw RecoveryError.unreadable }
        return first
    }

    static func exportFiles(_ directory: URL, to destination: URL) throws -> [URL] {
        guard UUID(uuidString: directory.lastPathComponent) != nil,
              let lease = try acquire(directory) else { throw RecoveryError.alreadyRecording }
        defer { try? lease.close() }
        let root = directory.deletingLastPathComponent()
        try AudioFileArchiver.validateDestination(destination, recoveryRoot: root)
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try AudioFileArchiver.validateDestination(destination, recoveryRoot: root)
        let stem = "手动恢复_\(UUID().uuidString)"
        let result = destination.appendingPathComponent(stem + ".m4a")
        let backup = destination.appendingPathComponent(stem + "_备用片段.caf")
        let container = directory.appendingPathComponent("ready.m4a")
        var saved: [URL] = []
        var failure: Error?
        do {
            if (try? verify(container, fullDecode: true)) != nil {
                try AudioFileArchiver.copyAtomically(container, to: result)
            } else {
                let stage = destination.appendingPathComponent(".\(UUID().uuidString).m4a")
                defer { try? fm.removeItem(at: stage) }
                try package(directory.appendingPathComponent("capture.aac"), into: stage)
                try fm.moveItem(at: stage, to: result)
            }
            saved.append(result)
        } catch { failure = error }
        do {
            if let audio = CrashTail.playable(in: directory) {
                try AudioFileArchiver.copyAtomically(audio, to: backup)
            } else {
                // The recovery volume may have no free space, even for a header.
                try CrashTail.restore(in: directory, to: backup)
            }
            if fm.fileExists(atPath: backup.path) {
                _ = try verify(backup, fullDecode: true)
                saved.append(backup)
            }
        } catch { failure = error }
        let parts = parts(in: directory.appendingPathComponent("Backlog", isDirectory: true))
        if !parts.isEmpty {
            let folder = destination.appendingPathComponent(stem + "_分路片段", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            for part in parts {
                try AudioFileArchiver.copyAtomically(part, to: folder.appendingPathComponent(part.lastPathComponent))
            }
            saved.append(folder)
        }
        if saved.isEmpty { throw failure ?? RecoveryError.unreadable }
        return saved
    }

    private var ownedStage: URL? {
        guard let name = metadata.packingName, name.hasPrefix("packing-"), name.hasSuffix(".m4a"),
              UUID(uuidString: String(name.dropFirst(8).dropLast(4))) != nil else { return nil }
        return directory.appendingPathComponent(name)
    }

    var hasPendingStage: Bool {
        lock.withLock { ownedStage.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    }

    private func clearOwnedStage() throws {
        guard let stage = ownedStage else { return }
        if unlink(stage.path) != 0 && errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        metadata.packingName = nil
    }

    func finalize() throws -> RecoveredRecording {
        let fm = FileManager.default
        let duration: TimeInterval
        if let existing = try? Self.verify(ready, fullDecode: true) {
            duration = existing
            try lock.withLock { try clearOwnedStage() }
        } else if let prior = lock.withLock({ ownedStage }),
                  let recovered = try? Self.verify(prior, fullDecode: true) {
            // The previous process may have exited between sync and rename.
            // Never discard a readable staged container just because the
            // original stream is now inaccessible.
            try Self.syncFile(prior)
            guard rename(prior.path, ready.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            duration = recovered
            try lock.withLock {
                metadata.packingName = nil
                if metadata.warning == nil { metadata.warning = "已从中断的临时封装恢复，请核对录音。" }
                try saveMetadata()
            }
        } else {
            guard fm.fileExists(atPath: stream.path) else { throw RecoveryError.unreadable }
            _ = try RecordingFileIdentity(stream)
            try checkpoint(force: true)
            streamHandle = nil
            let stage = directory.appendingPathComponent("packing-\(UUID()).m4a")
            try lock.withLock {
                try clearOwnedStage()
                metadata.packingName = stage.lastPathComponent
                try saveMetadata()
            }
            defer { try? fm.removeItem(at: stage) }
            duration = try Self.package(stream, into: stage)
            guard rename(stage.path, ready.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            _ = fsync(lease.fileDescriptor)
            lock.withLock { metadata.packingName = nil }
        }

        let file = try AVAudioFile(forReading: ready)
        let info = try lock.withLock { () throws -> Metadata in
            let expectedRate = metadata.spec == .compactMono ? 24_000.0 : 48_000.0
            let expectedChannels: AVAudioChannelCount = metadata.spec == .compactMono ? 1 : 2
            let expectedDuration = Double(metadata.writtenFrames ?? 0) / 48_000.0
            // Allow encoder priming, one incomplete packet and resampler latency.
            let mismatch = metadata.writtenFrames == 0 || file.fileFormat.channelCount != expectedChannels ||
                file.fileFormat.sampleRate != expectedRate ||
                (expectedDuration > 0 && abs(duration - expectedDuration) > 4096 / expectedRate) ||
                (metadata.attemptedFrames ?? 0) > (metadata.writtenFrames ?? 0)
            if metadata.writtenFrames == nil && metadata.warning == nil {
                metadata.warning = "上次录音未完整收尾或缺少帧数记录，已保全可读部分，请确认录音。"
                try saveMetadata()
            } else if mismatch && metadata.warning == nil {
                metadata.warning = "封装结果与录入帧数或格式不符，仅保全可读部分。"
                try saveMetadata()
            }
            if hasTail && metadata.warning?.contains("CAF") != true {
                metadata.warning = (metadata.warning ?? "录音异常中断。") + " 另有三声道 CAF 备用片段，可能与主录音重叠或未包含最后一段，请核对。"
                try saveMetadata()
            }
            return metadata
        }
        // Preserve the stream until the move receipt is durable. A failed
        // archive must leave both the fallback and its routing policy intact.
        return RecoveredRecording(url: ready, recordingDate: info.recordingDate,
                                  spec: info.spec, quickSaveDirectory: info.quickSaveDirectory,
                                  intent: info.intent, warning: info.warning)
    }

    /// A partial recording may have more useful packets in the ADTS stream
    /// than in the recovered M4A. Keep that evidence outside the automatic
    /// scan after publication, but never retain it on an explicit discard.
    func finishPublication() throws {
        guard let destination = publishedURL else { throw RecoveryError.fileChanged }
        let parent = destination.deletingLastPathComponent()
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd >= 0 { _ = fsync(fd); close(fd) }
        try lock.withLock {
            if metadata.publication?.committed != true {
                metadata.publication?.committed = true
                try saveMetadata()
            }
            if metadata.warning != nil {
                let folder = directory.deletingLastPathComponent()
                    .appendingPathComponent("原始录音保留", isDirectory: true)
                let fm = FileManager.default
                try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                let fd = open(folder.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw RecoveryError.unsafeDestination }
                defer { close(fd) }
                let base = directory.lastPathComponent
                // A partial or damaged CAF does not prove that the journal is redundant.
                let originals = [tail, stream, journalPCM, journalCAF]
                for original in originals where fm.fileExists(atPath: original.path) {
                    _ = try RecordingFileIdentity(original)
                    let suffix = original == journalCAF ? ".journal.caf" : "." + original.pathExtension
                    let raw = folder.appendingPathComponent(base + suffix)
                    guard renamex_np(original.path, raw.path, UInt32(RENAME_EXCL)) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                let parts = Self.parts(in: backlog)
                if !parts.isEmpty {
                    let target = folder.appendingPathComponent(base + "-Backlog", isDirectory: true)
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    let out = open(target.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                    guard out >= 0 else { throw RecoveryError.unsafeDestination }
                    defer { close(out) }
                    for part in parts {
                        guard renameatx_np(AT_FDCWD, part.path, out, part.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                    }
                    _ = fsync(out)
                }
                let receipt = folder.appendingPathComponent(base + ".json")
                if !fm.fileExists(atPath: receipt.path) {
                    try AudioFileArchiver.copyAtomically(manifest, to: receipt)
                }
                _ = fsync(fd)
            }
        }
        try remove()
    }

    /// Only remove files EchoVault owns. Never recursively remove a directory
    /// where the user might have placed a recovered copy or unrelated files.
    func remove(discard: Bool = false) throws {
        releaseReserve()
        streamHandle = nil
        try lock.withLock { try clearOwnedStage() }
        for url in [tail, journalCAF, stream, ready, journalPCM, manifest] {
            if unlink(url.path) != 0 && errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if discard {
            for part in Self.parts(in: backlog) { try FileManager.default.removeItem(at: part) }
        }
        _ = rmdir(backlog.path)
        if rmdir(directory.path) != 0 && errno != ENOENT && errno != ENOTEMPTY {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
