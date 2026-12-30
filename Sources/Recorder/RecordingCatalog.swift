import AVFoundation
import CryptoKit
import Darwin
import Foundation

enum ArchiveKind: String, Codable, Sendable {
    case vault, quickSave
}

struct InboxArtifact: Codable, Sendable, Equatable {
    let filename: String
    let path: String
    let identity: RecordingFileIdentity
    let sha256: String

    init(url: URL, identity: RecordingFileIdentity, sha256: String) {
        filename = url.lastPathComponent
        path = url.standardizedFileURL.path
        self.identity = identity
        self.sha256 = sha256
    }
}

struct RetitleHistoryItem: Codable, Sendable {
    let changedAt: Date
    let previousPath, newPath: String
    let previousCategory, previousCustomer, previousTopic: String
    let newCategory, newCustomer, newTopic: String
    let actor: String
    let note: String?
    let newCategoryCreated: Bool
}

struct RecordingCatalogEntry: Codable, Sendable, Identifiable {
    let id: UUID
    let kind: ArchiveKind
    let vaultRootPath: String
    var vaultPath: String
    var vaultIdentity: RecordingFileIdentity
    let vaultSHA256: String
    let recordingDate: Date
    let durationText: String
    let spec: OutputSpec
    var category, customer, topic: String
    var inboxRootPath: String?
    var inboxArtifacts: [InboxArtifact] = []
    let createdAt: Date
    var updatedAt: Date
    var retitleHistory: [RetitleHistoryItem] = []

    var unlabeled: Bool {
        topic.isEmpty
            || ["日常沟通", "自动恢复录音", "随手存", "睡眠自动保存", "退出自动保存", "关机自动保存", "手动恢复", "部分保全"].contains(topic)
            || topic.hasSuffix("会议沟通")
            || (kind == .quickSave && topic.hasSuffix("通话"))
    }
}

struct RecordingCatalogDocument: Codable, Sendable {
    var schemaVersion = 1
    var vaultRootPath: String?
    var knownCategories: [String] = []
    var entries: [RecordingCatalogEntry] = []
}

enum RecordingSelector {
    case id(UUID), inbox(String), vault(URL)
}

struct RetitleResult: Codable, Sendable {
    let entry: RecordingCatalogEntry
    let previousPath, newPath: String
    let newCategoryCreated: Bool
    let dryRun: Bool
}

struct CatalogCandidate: Codable, Sendable {
    let id: UUID
    let recordingDate: Date
}

struct CatalogError: LocalizedError {
    let code: String
    let message: String
    var existingCategories: [String]? = nil
    var candidates: [CatalogCandidate]? = nil
    var errorDescription: String? { message }
}

struct RecordingCatalogStore: Sendable {
    static let defaultCategories = ["客户沟通", "内部会议", "项目评审", "需求访谈", "其他"]
    static let didChangeNotification = Notification.Name("com.aibinzhang.EchoVault.catalogChanged")
    static let attribute = "com.aibinzhang.echovault.id"
    private static let standardRoot = URL.applicationSupportDirectory.appendingPathComponent("EchoVault", isDirectory: true)
    static let defaultRoot: URL = {
        guard let path = ProcessInfo.processInfo.environment["ECHOVAULT_APP_SUPPORT_DIR"], !path.isEmpty
        else { return standardRoot }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }()

    let appSupport: URL
    private let vaultRoot: URL?
    var fileURL: URL { appSupport.appendingPathComponent("RecordingCatalog.json") }
    private var recovery: URL { appSupport.appendingPathComponent("Recovery", isDirectory: true) }
    private var jobs: URL { appSupport.appendingPathComponent("DeliveryJobs", isDirectory: true) }
    private var defaults: UserDefaults? {
        // An isolated store must not inherit the installed app's customers or configuration.
        guard appSupport.path == Self.standardRoot.path else { return nil }
        return UserDefaults(suiteName: "com.aibinzhang.EchoVault")
    }

    init(appSupport: URL = RecordingCatalogStore.defaultRoot, vaultRoot: URL? = nil) {
        self.appSupport = appSupport.standardizedFileURL
        self.vaultRoot = vaultRoot?.standardizedFileURL
    }

    private static func systemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    // Lock a stable inode, never the atomically replaced JSON. A first read or
    // preview of a legacy file must not create even a directory or lock file.
    private func locked<T>(writing: Bool, wait: Bool = true,
                           _ body: (RecordingCatalogDocument) throws -> T) throws -> T {
        let fm = FileManager.default
        if writing {
            try fm.createDirectory(at: appSupport, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let directory = open(appSupport.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0 && !writing && errno == ENOENT { return try body(RecordingCatalogDocument()) }
        guard directory >= 0 else { throw Self.systemError() }
        defer { close(directory) }
        if writing && fchmod(directory, 0o700) != 0 { throw Self.systemError() }
        let mode = writing ? O_RDWR | O_CREAT : O_RDONLY
        let fd = openat(directory, ".RecordingCatalog.lock", mode | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        if fd < 0 && !writing && errno == ENOENT { return try body(load()) }
        guard fd >= 0 else { throw Self.systemError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw RecoveryError.fileChanged }
        while flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            if errno != EINTR { throw Self.systemError() }
        }
        return try body(load())
    }

    private func load() throws -> RecordingCatalogDocument {
        do { _ = try RecordingFileIdentity(fileURL) }
        catch POSIXError.ENOENT { return RecordingCatalogDocument() }
        let data = try Data(contentsOf: fileURL)
        guard let doc = try? JSONDecoder().decode(RecordingCatalogDocument.self, from: data),
              doc.schemaVersion == 1, Set(doc.entries.map(\.id)).count == doc.entries.count else {
            throw CatalogError(code: "invalidCatalog", message: "台账损坏或版本不兼容，已停止写入。")
        }
        return doc
    }

    private func save(_ doc: RecordingCatalogDocument) throws {
        let data = try JSONEncoder().encode(doc)
        let parent = open(appSupport.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard parent >= 0 else { throw Self.systemError() }
        defer { close(parent) }
        let temp = ".RecordingCatalog-\(UUID()).tmp"
        let fd = openat(parent, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Self.systemError() }
        defer { close(fd); _ = unlinkat(parent, temp, 0) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard fsync(fd) == 0, renameat(parent, temp, parent, fileURL.lastPathComponent) == 0 else {
            throw Self.systemError()
        }
        // The rename is the commit point. Do not roll back a committed move.
        _ = fsync(parent)
    }

    func read() throws -> RecordingCatalogDocument { try locked(writing: false) { $0 } }

    func readIfAvailable() throws -> RecordingCatalogDocument? {
        do { return try locked(writing: false, wait: false) { $0 } }
        catch POSIXError.EAGAIN { return nil }
    }

    @discardableResult
    func syncConfiguration(vaultRootPath: String, categories: [String],
                           previousCategories: [String]?) throws -> RecordingCatalogDocument {
        try locked(writing: true) { snapshot in
            var doc = snapshot
            var merged = categories
            // Retain concurrent CLI additions, while respecting explicit removals in Settings.
            for name in doc.knownCategories where !merged.contains(name) && previousCategories?.contains(name) != true {
                merged.append(name)
            }
            if doc.vaultRootPath != vaultRootPath || doc.knownCategories != merged {
                doc.vaultRootPath = vaultRootPath
                doc.knownCategories = merged
                try save(doc)
            }
            return doc
        }
    }

    private func categories(in doc: RecordingCatalogDocument) -> [String] {
        var names = doc.knownCategories
        for name in defaults?.stringArray(forKey: "echovault.categories.v2") ?? [] where !names.contains(name) {
            names.append(name)
        }
        return names.isEmpty ? Self.defaultCategories : names
    }

    func categories() throws -> [String] { try categories(in: read()) }

    func list(limit: Int, unlabeled: Bool) throws -> [RecordingCatalogEntry] {
        let entries = try read().entries.filter { !unlabeled || $0.unlabeled }
        return Array(entries.sorted { $0.recordingDate > $1.recordingDate }.prefix(max(0, limit)))
    }

    static func digest(_ url: URL) throws -> Data {
        let original = try RecordingFileIdentity(url)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw systemError() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var hash = SHA256()
        while let block = try file.read(upToCount: 1_048_576), !block.isEmpty { hash.update(data: block) }
        guard original.matches(url) else { throw RecoveryError.fileChanged }
        return Data(hash.finalize())
    }

    static func hex(_ digest: Data) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    static func tag(_ file: URL, id: UUID) {
        let value = id.uuidString
        value.withCString { bytes in
            _ = setxattr(file.path, attribute, bytes, value.utf8.count, 0, XATTR_NOFOLLOW)
        }
    }

    static func tagID(_ file: URL) -> UUID? {
        var bytes = [UInt8](repeating: 0, count: 36)
        guard getxattr(file.path, attribute, &bytes, 36, 0, XATTR_NOFOLLOW) == 36 else { return nil }
        return UUID(uuidString: String(decoding: bytes, as: UTF8.self))
    }

    @discardableResult
    func register(id: UUID, kind: ArchiveKind, url: URL, request: ArchiveRequest,
                  duration: String, digest: Data? = nil) throws -> RecordingCatalogEntry {
        let identity = try RecordingFileIdentity(url)
        let published = try Self.digest(url)
        if let digest, published != digest { throw RecoveryError.fileChanged }
        let hash = Self.hex(published)
        let now = Date()
        let quick = kind == .quickSave
        let entry = RecordingCatalogEntry(id: id, kind: kind, vaultRootPath: request.vaultRootURL.standardizedFileURL.path,
            vaultPath: url.standardizedFileURL.path, vaultIdentity: identity, vaultSHA256: hash,
            recordingDate: request.recordingDate, durationText: duration, spec: request.spec,
            category: quick ? "" : AudioFileArchiver.sanitizePathComponent(request.category, fallback: "客户沟通"),
            customer: quick ? "" : AudioFileArchiver.sanitizePathComponent(request.customer, fallback: ""),
            topic: AudioFileArchiver.sanitizePathComponent(request.topic, fallback: quick ? "随手存" : "日常沟通"),
            inboxRootPath: (request.deliverToInbox || digest != nil) ? request.inboxRootURL.standardizedFileURL.path : nil,
            createdAt: now, updatedAt: now)
        return try locked(writing: true) { snapshot in
            var doc = snapshot
            guard identity.matches(url) else { throw RecoveryError.fileChanged }
            if let existing = doc.entries.first(where: { $0.id == id }) {
                guard existing.vaultSHA256 == hash else { throw RecoveryError.fileChanged }
                return existing
            }
            if !quick && doc.vaultRootPath == nil { doc.vaultRootPath = entry.vaultRootPath }
            doc.entries.append(entry)
            try save(doc)
            return entry
        }
    }

    func recordDelivery(id: UUID, vault: URL, inbox: URL, spec: OutputSpec, digest: Data,
                        artifacts: [InboxArtifact]) throws {
        try locked(writing: true) { snapshot in
            var doc = snapshot
            let hash = Self.hex(digest)
            // Tickets from older versions, or a crash after durable publication
            // and before registration, can reach the queue without a catalog row.
            if !doc.entries.contains(where: { $0.id == id }) {
                // Don't attach an old digest to a replacement at the same path.
                let recovered = try legacy(vault, in: doc, id: id, spec: spec)
                guard recovered.vaultSHA256 == hash, recovered.vaultIdentity.matches(vault) else {
                    throw RecoveryError.fileChanged
                }
                doc.entries.append(recovered)
            }
            guard let index = doc.entries.firstIndex(where: { $0.id == id }),
                  doc.entries[index].vaultSHA256 == hash else { throw RecoveryError.fileChanged }
            doc.entries[index].inboxRootPath = inbox.standardizedFileURL.path
            for artifact in artifacts where !doc.entries[index].inboxArtifacts.contains(artifact) {
                doc.entries[index].inboxArtifacts.append(artifact)
            }
            doc.entries[index].updatedAt = Date()
            try save(doc)
        }
    }
}

extension RecordingCatalogStore {
    private func unique(_ matches: [RecordingCatalogEntry]) throws -> RecordingCatalogEntry? {
        guard matches.count > 1 else { return matches.first }
        let candidates = matches.map { CatalogCandidate(id: $0.id, recordingDate: $0.recordingDate) }
        throw CatalogError(code: "ambiguous", message: "命中多条录音，请核对录制时间并用 --id 指定。", candidates: candidates)
    }

    func lookup(_ selector: RecordingSelector) throws -> RecordingCatalogEntry {
        try resolve(selector, in: read())
    }

    private func resolve(_ selector: RecordingSelector, in doc: RecordingCatalogDocument) throws -> RecordingCatalogEntry {
        let entries = doc.entries
        switch selector {
        case .id(let id):
            if let entry = entries.first(where: { $0.id == id }) { return entry }
        case .inbox(let name):
            let url = URL(fileURLWithPath: (name as NSString).expandingTildeInPath).standardizedFileURL
            func matching(_ predicate: (InboxArtifact) -> Bool) throws -> RecordingCatalogEntry? {
                try unique(entries.filter { $0.inboxArtifacts.contains(where: predicate) })
            }
            if let identity = try? RecordingFileIdentity(url) {
                if let id = Self.tagID(url), let entry = entries.first(where: { $0.id == id }) { return entry }
                if let entry = try matching({ $0.identity == identity }) { return entry }
                if let digest = try? Self.digest(url) {
                    let hash = Self.hex(digest)
                    if let entry = try matching({ $0.sha256 == hash }) { return entry }
                }
            }
            if name.contains("/"), let entry = try matching({ $0.path == url.path }) { return entry }
            if let entry = try matching({ $0.filename == url.lastPathComponent }) { return entry }
        case .vault(let file):
            let url = file.standardizedFileURL
            let identity = try? RecordingFileIdentity(url)
            if let entry = try unique(entries.filter { $0.vaultPath == url.path || $0.vaultIdentity == identity }) {
                return entry
            }
            return try legacy(url, in: doc)
        }
        throw CatalogError(code: "notFound", message: "台账中没有匹配的录音。")
    }

    private static func timestamp(_ name: String) -> Date? {
        guard name.count >= 14, name.dropFirst(13).first == "_" else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd_HHmm"
        formatter.isLenient = false
        let prefix = String(name.prefix(13))
        guard let date = formatter.date(from: prefix), formatter.string(from: date) == prefix else { return nil }
        return date
    }

    private func legacy(_ url: URL, in doc: RecordingCatalogDocument, id: UUID = UUID(),
                        spec: OutputSpec? = nil) throws -> RecordingCatalogEntry {
        try AudioFileArchiver.validateDestination(url, recoveryRoot: recovery)
        let supported = ["m4a", "wav", "aif", "aiff", "caf", "mp3", "aac", "flac", "alac", "m4b"]
        guard supported.contains(url.pathExtension.lowercased()),
              let identity = try? RecordingFileIdentity(url), identity.size > 0 else {
            throw CatalogError(code: "invalidVault", message: "未找到可登记的常规音频文件。")
        }
        let root = vaultRoot ?? URL(fileURLWithPath: doc.vaultRootPath ?? defaults?.string(forKey: "echovault.vaultRootPath")
                            ?? URL.documentsDirectory.appendingPathComponent("MeetingAudioArchive").path, isDirectory: true)
        let components = url.resolvingSymlinksInPath().pathComponents
        let base = root.resolvingSymlinksInPath().pathComponents
        let inVault = components.starts(with: base) && components.count > base.count
        let directories = Array(components.dropFirst(base.count).dropLast())
        let stem = url.deletingPathExtension().lastPathComponent
        let stamp = Self.timestamp(stem)
        let created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
        let date = stamp ?? created ?? Date(timeIntervalSince1970: Double(identity.modifiedSeconds))
        var category = "", customer = ""
        var topic = stamp == nil ? stem : String(stem.dropFirst(14))
        if inVault {
            category = directories.count > 2 ? directories[2] : "客户沟通"
            if directories.count > 3 { customer = directories[3] }
            if !customer.isEmpty && topic.hasPrefix(customer + "_") { topic.removeFirst(customer.count + 1) }
        }
        let audio = try? AVAudioFile(forReading: url)
        let seconds = audio.map { Int((Double($0.length) / max(1, $0.fileFormat.sampleRate)).rounded()) } ?? 0
        let duration = seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
        let now = Date()
        return RecordingCatalogEntry(id: id, kind: inVault ? .vault : .quickSave,
            vaultRootPath: (inVault ? root : url.deletingLastPathComponent()).standardizedFileURL.path,
            vaultPath: url.standardizedFileURL.path, vaultIdentity: identity, vaultSHA256: try Self.hex(Self.digest(url)),
            recordingDate: date, durationText: duration,
            spec: spec ?? (audio?.fileFormat.channelCount == 1 ? .compactMono : .naturalStereo),
            category: category, customer: customer, topic: topic, createdAt: now, updatedAt: now)
    }

    // Read only fields shared by all ticket versions. Unreadable matching tickets
    // must be resolved by the app before the original can move.
    private struct Ticket: Decodable {
        let vault: URL?
        let completed: Bool?
        let artifacts: [InboxArtifact]?
    }

    private func requireFinishedDelivery(_ entry: RecordingCatalogEntry, legacy: Bool) throws {
        let blocked = CatalogError(code: "deliveryPending", message: "此录音仍有待处理的投递，请先在 EchoVault 完成或取消后再整理。")
        let ticket = jobs.appendingPathComponent(entry.id.uuidString + ".json")
        do {
            _ = try RecordingFileIdentity(ticket)
            guard (try? JSONDecoder().decode(Ticket.self, from: Data(contentsOf: ticket)))?.completed == true else {
                throw blocked
            }
        } catch POSIXError.ENOENT {}
        if legacy, FileManager.default.fileExists(atPath: jobs.path) {
            for file in try FileManager.default.contentsOfDirectory(at: jobs, includingPropertiesForKeys: nil)
                where file.pathExtension == "json" {
                guard (try? RecordingFileIdentity(file)) != nil,
                      let job = try? JSONDecoder().decode(Ticket.self, from: Data(contentsOf: file)),
                      let file = job.vault else { continue }
                if file.standardizedFileURL.path == entry.vaultPath || entry.vaultIdentity.matches(file) {
                    if job.completed != true { throw blocked }
                    if job.artifacts != nil {
                        throw CatalogError(code: "catalogPending", message: "投递已完成，等待 EchoVault 补登台账后再整理。")
                    }
                }
            }
        }
    }

    private func validatedCategory(_ raw: String, known: [String], allowNew: Bool) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespaces)
        let clean = AudioFileArchiver.sanitizePathComponent(name, fallback: "")
        guard !clean.isEmpty, raw.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil,
              known.contains(name) || (clean.count <= 24 && clean.utf8.count <= 96) else {
            throw CatalogError(code: "invalidCategory", message: "分类不能为空或含路径分隔符、控制字符，新分类最多 24 个字符、96 字节。",
                               existingCategories: known)
        }
        guard known.contains(clean) || allowNew else {
            throw CatalogError(code: "unknownCategory", message: "请优先选用已有分类，确需新建时加 --allow-new-category。",
                               existingCategories: known)
        }
        return clean
    }

    func retitle(_ selector: RecordingSelector, topic: String, category: String? = nil, customer: String? = nil,
                 allowNewCategory: Bool = false, actor: String = "echovault-ctl", note: String? = nil,
                 dryRun: Bool = false) throws -> RetitleResult {
        let result = try locked(writing: !dryRun) { snapshot in
            var doc = snapshot
            let original = try resolve(selector, in: doc)
            let index = doc.entries.firstIndex { $0.id == original.id }
            try requireFinishedDelivery(original, legacy: index == nil)
            var source = URL(fileURLWithPath: original.vaultPath).standardizedFileURL
            if case .vault(let file) = selector, !FileManager.default.fileExists(atPath: source.path),
               original.vaultIdentity.matches(file) {
                source = file.standardizedFileURL
            }
            try AudioFileArchiver.validateDestination(source, recoveryRoot: recovery)
            guard let identity = try? RecordingFileIdentity(source),
                  identity == original.vaultIdentity || (try? Self.digest(source)).map(Self.hex) == original.vaultSHA256 else {
                throw CatalogError(code: "originalChanged", message: "永久原件已丢失或被替换，未执行整理。")
            }
            var entry = original
            let known = categories(in: doc)
            let quick = original.kind == .quickSave
            if quick && (category != nil || customer != nil) {
                throw CatalogError(code: "quickSave", message: "随手存仅支持修改主题，请去掉分类和客户参数。")
            }
            if let category {
                entry.category = try validatedCategory(category, known: known, allowNew: allowNewCategory)
            }
            let created = category != nil && !known.contains(entry.category)
            if created { doc.knownCategories = known + [entry.category] }
            try AudioFileArchiver.validateFilename(category: entry.category, customer: customer ?? entry.customer, topic: topic)
            if let customer { entry.customer = AudioFileArchiver.sanitizePathComponent(customer, fallback: "") }
            entry.topic = AudioFileArchiver.sanitizePathComponent(topic, fallback: "")
            guard !entry.topic.isEmpty else { throw CatalogError(code: "invalidTopic", message: "请提供有效的录音主题。") }
            let root = quick ? source.deletingLastPathComponent() : URL(fileURLWithPath: entry.vaultRootPath, isDirectory: true)
            let date = Self.timestamp(URL(fileURLWithPath: original.vaultPath).lastPathComponent) ?? entry.recordingDate
            let base: URL
            if quick {
                let prefix = AudioFileArchiver.formattedDateComponents(from: date).timestamp
                base = root.appendingPathComponent("\(prefix)_\(entry.topic)").appendingPathExtension(source.pathExtension)
            } else {
                let relative = AudioFileArchiver.previewVaultRelativePath(category: entry.category, customer: entry.customer,
                                                                         topic: entry.topic, date: date)
                base = root.appendingPathComponent(relative).deletingPathExtension().appendingPathExtension(source.pathExtension)
            }
            let target = try destination(base: base, root: root, source: source, identity: identity)
            let moved = target.path != source.path
            entry.vaultPath = target.path
            entry.vaultIdentity = identity
            entry.updatedAt = Date()
            if entry.vaultPath != original.vaultPath || entry.topic != original.topic || entry.customer != original.customer ||
                entry.category != original.category || created {
                entry.retitleHistory.append(RetitleHistoryItem(changedAt: entry.updatedAt,
                    previousPath: original.vaultPath, newPath: target.path, previousCategory: original.category,
                    previousCustomer: original.customer, previousTopic: original.topic, newCategory: entry.category,
                    newCustomer: entry.customer, newTopic: entry.topic, actor: actor, note: note, newCategoryCreated: created))
            }
            if !dryRun {
                if moved {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try validate(target, under: root)
                    entry.vaultIdentity = try move(source, to: target, identity: identity, hash: original.vaultSHA256)
                }
                if let index { doc.entries[index] = entry } else { doc.entries.append(entry) }
                if doc.vaultRootPath == nil && !quick { doc.vaultRootPath = entry.vaultRootPath }
                do { try save(doc) }
                catch {
                    if moved {
                        do { _ = try move(target, to: source, identity: entry.vaultIdentity, hash: entry.vaultSHA256) }
                        catch { throw CatalogError(code: "rollbackFailed", message: "台账写入和回移失败，请核对新旧位置的原件。") }
                    }
                    throw error
                }
                if moved && !quick { cleanOldDirectories(source, root: root) }
            }
            return RetitleResult(entry: entry, previousPath: source.path, newPath: target.path,
                                 newCategoryCreated: created, dryRun: dryRun)
        }
        if !dryRun {
            DistributedNotificationCenter.default().postNotificationName(Self.didChangeNotification, object: nil,
                userInfo: ["id": result.entry.id.uuidString], deliverImmediately: true)
        }
        return result
    }
}

private extension RecordingCatalogStore {
    // Do not follow a symlink embedded in a category/customer directory out
    // of the chosen vault. The configured root itself may be an alias.
    func validate(_ url: URL, under root: URL) throws {
        try AudioFileArchiver.validateDestination(url, recoveryRoot: recovery)
        let base = root.standardizedFileURL
        let parent = url.deletingLastPathComponent().standardizedFileURL
        guard parent.pathComponents.starts(with: base.pathComponents) else { throw RecoveryError.unsafeDestination }
        var cursor = base
        for name in parent.pathComponents.dropFirst(base.pathComponents.count) {
            cursor.appendPathComponent(name, isDirectory: true)
            var info = stat()
            if lstat(cursor.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else { throw RecoveryError.unsafeDestination }
            } else if errno != ENOENT { throw Self.systemError() }
        }
    }

    func destination(base: URL, root: URL, source: URL, identity: RecordingFileIdentity) throws -> URL {
        try validate(base, under: root)
        var next = base
        var suffix = 0
        while true {
            if next.path == source.path || identity.matches(next) { return source }
            var info = stat()
            if lstat(next.path, &info) != 0 {
                guard errno == ENOENT else { throw Self.systemError() }
                return next
            }
            suffix += 1
            let stem = base.deletingPathExtension().lastPathComponent
            next = base.deletingLastPathComponent().appendingPathComponent("\(stem)_\(suffix).\(base.pathExtension)")
        }
    }

    func syncParent(_ file: URL) {
        let fd = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd >= 0 { _ = fsync(fd); close(fd) }
    }

    func move(_ source: URL, to target: URL, identity: RecordingFileIdentity, hash: String) throws -> RecordingFileIdentity {
        guard identity.matches(source) else { throw RecoveryError.fileChanged }
        if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 {
            guard identity.matches(target) else {
                _ = renamex_np(target.path, source.path, UInt32(RENAME_EXCL))
                throw RecoveryError.fileChanged
            }
            syncParent(target)
            syncParent(source)
            return identity
        }
        guard errno == EXDEV else { throw Self.systemError() }
        var copy: RecordingFileIdentity?
        try AudioFileArchiver.copyAtomically(source, to: target) { staged in
            copy = try RecordingFileIdentity(staged)
            guard try Self.hex(Self.digest(staged)) == hash else { throw RecoveryError.fileChanged }
        }
        syncParent(target)
        guard let copy, copy.matches(target) else { throw RecoveryError.fileChanged }
        // Claim the source privately and verify it again before unlinking.
        let claim = source.deletingLastPathComponent().appendingPathComponent(".ev-move-\(UUID())")
        guard renamex_np(source.path, claim.path, UInt32(RENAME_EXCL)) == 0 else {
            let error = Self.systemError()
            if identity.matches(source), copy.matches(target) { _ = unlink(target.path) }
            throw error
        }
        guard identity.matches(claim), copy.matches(target), unlink(claim.path) == 0 else {
            if renamex_np(claim.path, source.path, UInt32(RENAME_EXCL)) == 0,
               identity.matches(source), copy.matches(target) { _ = unlink(target.path) }
            throw RecoveryError.fileChanged
        }
        syncParent(source)
        return copy
    }

    func cleanOldDirectories(_ source: URL, root: URL) {
        guard (try? validate(source, under: root)) != nil else { return }
        var directory = source.deletingLastPathComponent()
        let parts = Array(directory.pathComponents.dropFirst(root.pathComponents.count))
        guard (3...4).contains(parts.count), parts[0].count == 4, parts[0].allSatisfy(\.isNumber),
              parts[1].hasPrefix(parts[0] + "-"), parts[1].count == 7, parts[1].suffix(2).allSatisfy(\.isNumber)
        else { return }
        for _ in 2..<parts.count {
            let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
            if names == [".DS_Store"] {
                let finder = directory.appendingPathComponent(".DS_Store")
                guard (try? RecordingFileIdentity(finder)) != nil, unlink(finder.path) == 0 else { return }
            }
            guard rmdir(directory.path) == 0 else { return }
            directory.deleteLastPathComponent()
        }
    }
}
