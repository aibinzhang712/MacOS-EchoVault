import Foundation
import Darwin
import os

/// The vault is the only source from which a delivery can be replayed.
/// A job is durable before the vault rename, and can only publish that exact content.
struct DeliveryJob: Codable, Sendable, Identifiable {
    let id: UUID
    let vault: URL
    let inbox: URL
    let spec: OutputSpec
    let preprocess: Bool
    let script: URL
    let digest: Data
    var output: URL?
    var stagedIdentity: RecordingFileIdentity?
    var publishing = false
    var completed = false
    var failure: String?
    var artifacts: [InboxArtifact]?
}

struct DeliveryFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct DeliveryPolicy: Equatable, Sendable {
    let enabled: Bool
    let root: URL
    let preprocess: Bool
    let script: URL

    func allows(_ job: DeliveryJob) -> Bool {
        enabled && root.standardizedFileURL.path == job.inbox.standardizedFileURL.path &&
            preprocess == job.preprocess && (!preprocess || script == job.script)
    }
}

final class RecordingDelivery: @unchecked Sendable {
    private let recovery: URL
    let root: URL
    private let queue = DispatchQueue(label: "com.aibinzhang.EchoVault.delivery", qos: .utility)
    private let policy = OSAllocatedUnfairLock<DeliveryPolicy?>(initialState: nil)
    private let processor = InboxAudioPreprocessor()
    let catalog: RecordingCatalogStore
    private let segmentMinutes: Double

    init(recovery: URL, segmentMinutes: Double = 25) {
        self.segmentMinutes = segmentMinutes
        self.catalog = RecordingCatalogStore(appSupport: recovery.deletingLastPathComponent())
        self.recovery = recovery
        self.root = recovery.deletingLastPathComponent().appendingPathComponent("DeliveryJobs", isDirectory: true)
    }

    func updatePolicy(_ value: DeliveryPolicy) {
        policy.withLock { $0 = value }
    }

    private func digest(_ url: URL) throws -> Data {
        try RecordingCatalogStore.digest(url)
    }

    /// A catalog failure must never cause a second delivery. A completed
    /// ticket retains the artifacts for a local-only retry on the next scan.
    private func finish(_ job: DeliveryJob) throws {
        if let artifacts = job.artifacts {
            try catalog.recordDelivery(id: job.id, vault: job.vault, inbox: job.inbox,
                                       spec: job.spec, digest: job.digest, artifacts: artifacts)
        }
        try forget(job.id)
    }

    private func ticket(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString + ".json")
    }

    private func write(_ job: DeliveryJob) throws {
        let url = ticket(job.id)
        try JSONEncoder().encode(job).write(to: url, options: .atomic)
        try RecordingRecovery.syncFile(url)
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 { _ = fsync(fd); close(fd) }
    }

    func pending() throws -> (jobs: [DeliveryJob], unreadable: Int) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return ([], 0) }
        let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var jobs: [DeliveryJob] = []
        var unreadable = 0
        for file in files where file.pathExtension == "json" {
            do {
                _ = try RecordingFileIdentity(file)
                let job = try JSONDecoder().decode(DeliveryJob.self, from: Data(contentsOf: file))
                guard job.id.uuidString == file.deletingPathExtension().lastPathComponent,
                      job.inbox.isFileURL, job.vault.isFileURL, job.script.isFileURL,
                      job.digest.count == 32 else { throw RecoveryError.fileChanged }
                if !job.completed { jobs.append(job) }
                else { try finish(job) }
            } catch { unreadable += 1 }
        }
        return (jobs, unreadable)
    }

    func prepare(source: URL, vault: URL, request: ArchiveRequest, script: URL, recordingID: UUID? = nil) throws -> DeliveryJob {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let id = recordingID ?? UUID(uuidString: source.deletingLastPathComponent().lastPathComponent) ?? UUID()
        let job = DeliveryJob(id: id, vault: vault, inbox: request.inboxRootURL,
                              spec: request.spec, preprocess: request.preprocessInboxAudio,
                              script: script, digest: try digest(source))
        try write(job)
        return job
    }

    /// Purges only the private staging directory and ticket. Never removes the vault file.
    func forget(_ id: UUID) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: ticket(id).path) else { return }
        let job = try JSONDecoder().decode(DeliveryJob.self, from: Data(contentsOf: ticket(id)))
        guard job.id == id else { throw RecoveryError.fileChanged }
        let stage = root.appendingPathComponent(id.uuidString, isDirectory: true)
        if let expected = job.stagedIdentity, let name = job.output?.lastPathComponent,
           !name.isEmpty, !name.hasPrefix(".") {
            let fd = open(stage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 {
                defer { close(fd) }
                let claim = ".cleanup-" + id.uuidString
                let input = stage.appendingPathComponent(name)
                let claimed = stage.appendingPathComponent(claim)
                if expected.matches(input) {
                    _ = renameatx_np(fd, name, fd, claim, UInt32(RENAME_EXCL))
                }
                if expected.matches(claimed) {
                    _ = unlinkat(fd, claim, 0)
                } else if fm.fileExists(atPath: claimed.path) {
                    _ = renameatx_np(fd, claim, fd, name, UInt32(RENAME_EXCL))
                }
                _ = rmdir(stage.path)
            }
        }
        try fm.removeItem(at: ticket(id))
    }

    func submit(_ job: DeliveryJob, explicit: Bool = false) async -> Result<[URL], Error> {
        await withCheckedContinuation { continuation in
            queue.async {
                let result = Result { try self.process(job, explicit: explicit) }
                continuation.resume(returning: result)
            }
        }
    }

    private func process(_ incoming: DeliveryJob, explicit: Bool) throws -> [URL] {
        let fm = FileManager.default
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DeliveryFailure("无法打开待投递目录") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw DeliveryFailure("另一实例正在处理投递") }
        let url = ticket(incoming.id)
        guard fm.fileExists(atPath: url.path) else { return [] }
        var job = try JSONDecoder().decode(DeliveryJob.self, from: Data(contentsOf: url))
        guard job.id == incoming.id, job.digest == incoming.digest, !job.completed else { return [] }
        let permitted = { [self, snapshot = job] in
            policy.withLock { $0?.allows(snapshot) == true }
        }
        do {
            guard permitted() else { throw DeliveryFailure("投递已关闭或配置已变化。请核对原目标后手动重试") }
            if !explicit, let reason = job.failure { throw DeliveryFailure(reason) }
            try AudioFileArchiver.validateDestination(job.inbox, recoveryRoot: recovery)
            guard try digest(job.vault) == job.digest else { throw DeliveryFailure("原存档已变化，已暂停自动投递") }
            try fm.createDirectory(at: job.inbox, withIntermediateDirectories: true)
            try AudioFileArchiver.validateDestination(job.inbox, recoveryRoot: recovery)
            let request = ArchiveRequest(category: "", customer: "", topic: "", deliverToInbox: true,
                preprocessInboxAudio: job.preprocess, vaultRootURL: job.vault.deletingLastPathComponent(),
                inboxRootURL: job.inbox, recordingDate: Date(), spec: job.spec)
            let output = job.output ?? AudioFileArchiver.buildInboxFileURL(for: request, vaultFilename: job.vault.lastPathComponent)
            guard output.deletingLastPathComponent().standardizedFileURL.path == job.inbox.standardizedFileURL.path else {
                throw DeliveryFailure("待投递路径与原目标不一致")
            }
            job.output = output
            job.failure = nil
            try write(job)
            let urls: [URL]
            if job.preprocess {
                let work = root.appendingPathComponent(job.id.uuidString, isDirectory: true)
                try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let input = work.appendingPathComponent(output.lastPathComponent)
                if !fm.fileExists(atPath: input.path) {
                    try AudioFileArchiver.copyAtomically(job.vault, to: input)
                }
                let identity = try RecordingFileIdentity(input)
                guard job.stagedIdentity == nil || job.stagedIdentity == identity,
                      try digest(input) == job.digest else { throw DeliveryFailure("处理副本与存档不一致，已保留原件") }
                job.stagedIdentity = identity
                try write(job)
                guard permitted() else { throw DeliveryFailure("投递配置已变化") }
                let result = try processor.preprocessSync(inboxSourceURL: input, inboxRootURL: job.inbox,
                    scriptURL: job.script, segmentMinutes: segmentMinutes, jobID: job.id, shouldPublish: permitted)
                guard identity.matches(input), try digest(input) == job.digest else {
                    throw DeliveryFailure("投递完成后处理副本已变化，已暂停清理，请核对目标文件。")
                }
                urls = result.outputFiles
                job.artifacts = result.artifacts
            } else {
                let identity: RecordingFileIdentity
                if fm.fileExists(atPath: output.path) {
                    identity = try RecordingFileIdentity(output)
                    guard try digest(output) == job.digest, identity.matches(output),
                          (RecordingCatalogStore.tagID(output) ?? job.id) == job.id else { throw DeliveryFailure("目标已有不同内容的同名文件，未覆盖") }
                    RecordingCatalogStore.tag(output, id: job.id)
                } else {
                    // The consumer can immediately move a delivered file. Do not replay
                    // an ambiguous publish automatically when resuming after a crash.
                    guard !job.publishing || explicit else {
                        throw DeliveryFailure("上次中断时可能已经送达，请核对收件箱再重试")
                    }
                    let stage = job.inbox.appendingPathComponent(".ev-" + job.id.uuidString + ".tmp")
                    if !fm.fileExists(atPath: stage.path) {
                        try AudioFileArchiver.copyAtomically(job.vault, to: stage)
                    }
                    guard try digest(stage) == job.digest, permitted() else {
                        throw DeliveryFailure("投递配置或副本已变化，未发布")
                    }
                    RecordingCatalogStore.tag(stage, id: job.id)
                    identity = try RecordingFileIdentity(stage)
                    job.publishing = true
                    try write(job)
                    guard permitted() else { throw DeliveryFailure("投递配置已变化") }
                    try AudioFileArchiver.validateDestination(output, recoveryRoot: recovery)
                    guard renamex_np(stage.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    let parent = open(job.inbox.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                    if parent >= 0 { _ = fsync(parent); close(parent) }
                }
                urls = [output]
                job.artifacts = [InboxArtifact(url: output, identity: identity, sha256: RecordingCatalogStore.hex(job.digest))]
            }
            job.completed = true
            try write(job)
            try? finish(job)
            return urls
        } catch {
            job.failure = error.localizedDescription
            try? write(job)
            throw error
        }
    }
}
