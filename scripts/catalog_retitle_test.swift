// Run via scripts/test_offline.sh. Synthetic audio, a private defaults suite and a temporary store only.
#if !ECHOVAULT_UI_TEST
#error("Compile with -D ECHOVAULT_UI_TEST")
#endif
import CryptoKit
import Darwin
import Foundation
import os

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func check(_ valid: Bool, _ message: String) throws {
    guard valid else { throw Failure(message) }
}

private func rejected(_ code: String, _ action: () throws -> RetitleResult) throws {
    do { _ = try action(); throw Failure("Accepted \(code)") }
    catch let error as CatalogError { try check(error.code == code, "Expected \(code), got \(error.code)") }
}

@main @MainActor
private struct CatalogRetitleTests {
    let root: URL
    let cli: URL
    let fm = FileManager.default
    let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 2, day: 9, hour: 8, minute: 7))!
    var support: URL { root.appendingPathComponent("Support", isDirectory: true) }
    var recovery: URL { support.appendingPathComponent("Recovery", isDirectory: true) }
    var vault: URL { root.appendingPathComponent("Vault", isDirectory: true) }
    var inbox: URL { root.appendingPathComponent("Inbox", isDirectory: true) }
    var store: RecordingCatalogStore { RecordingCatalogStore(appSupport: support, vaultRoot: vault) }

    func hash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    func directory(_ url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func invoke(_ args: [String], success: Bool = true) throws -> [String: Any] {
        let process = Process(), pipe = Pipe()
        process.executableURL = cli
        process.arguments = args + ["--json", "--app-support", support.path, "--vault-root", vault.path]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["ok"] as? Bool == success, (process.terminationStatus == 0) == success
        else { throw Failure("Unexpected CLI result for \(args[0])") }
        return json
    }

    func deliver(split: Bool) async throws -> RecordingCatalogEntry {
        let writer = AudioFileArchiver(recoveryRoot: recovery)
        let delivery = RecordingDelivery(recovery: recovery, segmentMinutes: 0.05)
        let path = try writer.beginSession(spec: .naturalStereo, recordingDate: date)
        guard let id = UUID(uuidString: path.deletingLastPathComponent().lastPathComponent)
        else { throw Failure("Missing session ID") }
        let signal = (0..<4800).map { Float(0.2 * sin(Double($0) * (split ? 0.02 : 0.05))) }
        try writer.writerQueue.sync {
            for _ in 0..<60 {
                if let error = writer.writeAlignedFramesOnWriterQueue(mic: signal, systemLeft: signal,
                                                                     systemRight: signal, frameCount: signal.count) {
                    throw error
                }
            }
        }
        guard let ready = writer.finalizeTempFile() else { throw Failure("Fixture failed to finalize") }
        let script = root.appendingPathComponent("no-script")
        let request = ArchiveRequest(category: split ? "客户沟通" : "其他", customer: split ? "旧客户" : "",
            topic: split ? "先记一下" : "日常沟通", deliverToInbox: false, preprocessInboxAudio: split,
            vaultRootURL: vault, inboxRootURL: inbox, recordingDate: date, spec: .naturalStereo)
        var pending: DeliveryJob?
        let saved = try writer.archiveFile(at: ready, request: request) { file in
            pending = try delivery.prepare(source: ready, vault: file, request: request, script: script)
        }
        guard let job = pending, job.id == id else { throw Failure("Ticket ID differs from session") }
        let file = saved.vaultFileURL
        let registered = try store.register(id: id, kind: .vault, url: file, request: request,
                                            duration: "00:06", digest: job.digest)
        try check(registered.vaultIdentity.matches(file) && registered.recordingDate == date, "Archive metadata")
        try check(try registered.vaultSHA256 == hash(file), "Archive SHA-256")
        try check(try store.lookup(.vault(file)).id == id, "Archive lookup")
        try rejected("deliveryPending") { try store.retitle(.id(id), topic: "暂缓") }
        try rejected("deliveryPending") { try store.retitle(.id(id), topic: "暂缓", dryRun: true) }
        try check(registered.vaultIdentity.matches(file), "Pending job lost its source")
        delivery.updatePolicy(DeliveryPolicy(enabled: true, root: inbox, preprocess: split, script: script))
        let outputs = try await delivery.submit(job).get()
        let entry = try store.lookup(.id(id))
        try check(outputs.count == (split ? 2 : 1) && entry.inboxArtifacts.count == outputs.count, "Missing artifacts")
        try check(entry.inboxRootPath == inbox.path && entry.vaultPath == file.path, "Wrong delivery root")
        for (i, url) in outputs.enumerated() {
            let item = entry.inboxArtifacts[i]
            try check(item.filename == url.lastPathComponent && item.path == url.path, "Wrong output name")
            try check(try item.identity.matches(url) && item.sha256 == hash(url), "Wrong artifact digest")
            try check(RecordingCatalogStore.tagID(url) == id, "Missing UUID xattr")
            try check(try store.lookup(.inbox(url.path)).id == id, "Artifact path lookup failed")
            if split { try check(item.filename.contains("_part0\(i + 1)_"), "Missing part label") }
        }
        if split {
            let marker = inbox.appendingPathComponent(".echovault_complete_\(id.uuidString).json")
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as? [String: Any]
            try check(json?["jobID"] as? String == id.uuidString, "Broken completion manifest")
            let renamed = root.appendingPathComponent("moved.m4a")
            try fm.moveItem(at: outputs[0], to: renamed)
            // Change both identity and content so only the tag can resolve this renamed copy.
            let handle = try FileHandle(forWritingTo: renamed)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([1]))
            try handle.close()
            try check(try store.lookup(.inbox(renamed.path)).id == id, "Renamed file xattr lookup failed")
            try fm.removeItem(at: renamed)
            let untagged = root.appendingPathComponent("no-tag.m4a")
            try Data(contentsOf: outputs[1]).write(to: untagged)
            try check(try store.lookup(.inbox(untagged.path)).id == id, "SHA fallback failed")
            try fm.removeItem(at: untagged)
            try fm.removeItem(at: outputs[1])
            for output in outputs {
                try check(try store.lookup(.inbox(output.lastPathComponent)).id == id, "Deleted part filename")
                try check(try store.lookup(.inbox(output.path)).id == id, "Deleted part path")
            }
        }
        print("[PASS] Session ID, pending protection, \(split ? "two parts and consumed copies" : "direct delivery"), xattr and SHA-256")
        return entry
    }

    func reorganize(_ entry: RecordingCatalogEntry) throws -> RecordingCatalogEntry {
        let original = URL(fileURLWithPath: entry.vaultPath)
        let oldCustomer = original.deletingLastPathComponent()
        let oldCategory = oldCustomer.deletingLastPathComponent()
        let month = oldCategory.deletingLastPathComponent()
        for dir in [oldCategory, oldCustomer] { try Data().write(to: dir.appendingPathComponent(".DS_Store")) }
        let name = entry.inboxArtifacts[0].filename
        let args = ["retitle", "--inbox", name, "--topic", "联调复盘", "--category", "交付跟进",
                    "--customer", "新客户", "--actor", "test", "--note", "已转写"]
        let before = try Data(contentsOf: store.fileURL)
        let refusal = try invoke(args, success: false)
        try check(refusal["code"] as? String == "unknownCategory" &&
                  refusal["existingCategories"] as? [String] == AppState.defaultCategories, "Missing category guidance")
        for name in ["../别处", "a\\b", "x\ny", String(repeating: "长", count: 25), "..."] {
            try rejected("invalidCategory") { try store.retitle(.id(entry.id), topic: "不变", category: name, allowNewCategory: true) }
        }
        let accepted = args + ["--allow-new-category"]
        let preview = try invoke(accepted + ["--dry-run"])
        let expected = month.appendingPathComponent("交付跟进/新客户/20260209_0807_新客户_联调复盘.m4a")
        try check(preview["dryRun"] as? Bool == true && preview["newPath"] as? String == expected.path, "Dry run target")
        try check(try Data(contentsOf: store.fileURL) == before && entry.vaultIdentity.matches(original) &&
                  !fm.fileExists(atPath: expected.deletingLastPathComponent().path), "Preview wrote to disk")
        let updated = try invoke(accepted)
        try check(updated["newCategoryCreated"] as? Bool == true && updated["newPath"] as? String == expected.path, "CLI retitle")
        let now = try store.lookup(.id(entry.id))
        try check(now.vaultIdentity == entry.vaultIdentity && now.vaultIdentity.matches(expected), "Move lost identity")
        try check(!fm.fileExists(atPath: oldCustomer.path) && !fm.fileExists(atPath: oldCategory.path) &&
                  fm.fileExists(atPath: month.path), "Incorrect cleanup boundary")
        guard now.retitleHistory.count == 1, let h = now.retitleHistory.first else { throw Failure("No history") }
        try check(h.previousPath == entry.vaultPath && h.newPath == expected.path &&
                  h.previousCategory == entry.category && h.previousCustomer == entry.customer && h.previousTopic == entry.topic &&
                  h.newCategory == "交付跟进" && h.newCustomer == "新客户" && h.newTopic == "联调复盘" &&
                  h.actor == "test" && h.note == "已转写" && h.newCategoryCreated && h.changedAt == now.updatedAt, "Incomplete history")
        try check(try store.read().knownCategories.contains("交付跟进"), "New category not persisted")
        let once = try store.retitle(.id(entry.id), topic: now.topic)
        try check(once.newPath == now.vaultPath && once.entry.retitleHistory.count == 1, "Repeated rename not idempotent")
        let occupied = expected.deletingLastPathComponent().appendingPathComponent("20260209_0807_新客户_重名.m4a")
        let other = Data("occupied".utf8)
        try other.write(to: occupied)
        let conflict = try store.retitle(.id(entry.id), topic: "重名")
        try check(try conflict.newPath.hasSuffix("_重名_1.m4a") && Data(contentsOf: occupied) == other, "Overwrote a collision")
        try check(try store.retitle(.id(entry.id), topic: "重名").newPath == conflict.newPath, "Collision retry advanced suffix")
        let cleared = try invoke(["retitle", "--id", entry.id.uuidString, "--topic", "无客户", "--clear-customer"])
        try check((cleared["newPath"] as? String)?.hasSuffix("/交付跟进/20260209_0807_无客户.m4a") == true, "Clear customer")
        print("[PASS] Category controls, dry run, directory cleanup, history, idempotency and collisions")
        return try store.lookup(.id(entry.id))
    }

    func legacyAndQuickSave(_ sample: RecordingCatalogEntry) throws {
        let source = URL(fileURLWithPath: sample.vaultPath)
        let quick = root.appendingPathComponent("Flat", isDirectory: true)
        let copy = root.appendingPathComponent("staged.m4a")
        try fm.copyItem(at: source, to: copy)
        let saved = try AudioFileArchiver(recoveryRoot: recovery).quickSaveFile(at: copy, to: quick,
                                                                            topic: "随手存", recordingDate: date)
        let request = ArchiveRequest(category: "", customer: "", topic: "随手存", deliverToInbox: false,
                                    vaultRootURL: quick, inboxRootURL: inbox, recordingDate: date, spec: sample.spec)
        let id = UUID()
        try store.register(id: id, kind: .quickSave, url: saved, request: request, duration: "00:06")
        let flat = try store.retitle(.id(id), topic: "新/标题")
        try check(flat.newPath == quick.appendingPathComponent("20260209_0807_新_标题.m4a").path, "Quick save escaped")
        try rejected("quickSave") { try store.retitle(.id(id), topic: "不搬家", category: "其他") }
        let outside = quick.appendingPathComponent("20231211_1234_旧名.M4A")
        try fm.copyItem(at: source, to: outside)
        let emptyRoot = root.appendingPathComponent("unused-support")
        let fresh = RecordingCatalogStore(appSupport: emptyRoot, vaultRoot: vault)
        let preview = try fresh.retitle(.vault(outside), topic: "新名", dryRun: true)
        try check(!fm.fileExists(atPath: emptyRoot.path) && preview.entry.kind == .quickSave, "Preview created a store")
        let external = try store.retitle(.vault(outside), topic: "新名")
        try check(external.newPath == quick.appendingPathComponent("20231211_1234_新名.M4A").path, "Legacy flat path")
        try check(try store.lookup(.id(external.entry.id)).kind == .quickSave, "Did not register flat file")
        let old = vault.appendingPathComponent("2024/2024-03/项目评审/老客户/20240301_1021_老客户_粗标题.m4a")
        try directory(old.deletingLastPathComponent())
        try fm.copyItem(at: source, to: old)
        let before = try store.lookup(.vault(old))
        try check(before.kind == .vault && before.category == "项目评审" && before.customer == "老客户" &&
                  before.topic == "粗标题" && AudioFileArchiver.formattedDateComponents(from: before.recordingDate).timestamp == "20240301_1021",
                  "Legacy metadata extraction")
        let result = try invoke(["retitle", "--vault", old.path, "--topic", "已整理", "--category", "需求访谈", "--customer", ""])
        let path = vault.appendingPathComponent("2024/2024-03/需求访谈/20240301_1021_已整理.m4a")
        try check(result["newPath"] as? String == path.path, "Legacy vault move")
        let updated = try store.lookup(.vault(path))
        try check(updated.retitleHistory.first?.previousPath == old.path && updated.customer.isEmpty, "Legacy registration")
        let replacement = Data("replaced".utf8)
        try replacement.write(to: path, options: .atomic)
        try rejected("originalChanged") { try store.retitle(.id(updated.id), topic: "不移动") }
        try check(try Data(contentsOf: path) == replacement, "Moved replacement")
        try fm.removeItem(at: path)
        try rejected("originalChanged") { try store.retitle(.id(updated.id), topic: "不存在") }
        for protected in [recovery, support.appendingPathComponent("DeliveryJobs")] {
            let alias = vault.appendingPathComponent("2026/2026-02/受保护")
            try fm.createSymbolicLink(at: alias, withDestinationURL: protected)
            defer { try? fm.removeItem(at: alias) }
            let denied = try invoke(["retitle", "--id", sample.id.uuidString, "--topic", "不移动",
                                     "--category", "受保护", "--allow-new-category"], success: false)
            try check(denied["ok"] as? Bool == false && sample.vaultIdentity.matches(source), "Protected destination")
        }
        print("[PASS] Quick save, two legacy layouts, extension, replacement and protected destinations")
    }

    func ambiguity(_ first: RecordingCatalogEntry, _ second: RecordingCatalogEntry) throws {
        let artifact = first.inboxArtifacts[0]
        let duplicate = InboxArtifact(url: root.appendingPathComponent("other/\(artifact.filename)"),
                                     identity: second.inboxArtifacts[0].identity, sha256: second.inboxArtifacts[0].sha256)
        try store.recordDelivery(id: second.id, vault: URL(fileURLWithPath: second.vaultPath), inbox: inbox, spec: second.spec,
                                 digest: RecordingCatalogStore.digest(URL(fileURLWithPath: second.vaultPath)), artifacts: [duplicate])
        let json = try invoke(["retitle", "--inbox", artifact.filename, "--topic", "应拒绝"], success: false)
        let candidates = json["candidates"] as? [[String: Any]] ?? []
        try check(json["code"] as? String == "ambiguous" && candidates.count == 2 &&
                  Set(candidates.compactMap { $0["id"] as? String }) == [first.id.uuidString, second.id.uuidString] &&
                  candidates.allSatisfy { $0["recordingDate"] != nil }, "Ambiguous filename guessed")
        try check(try store.lookup(.inbox(artifact.path)).id == first.id, "Exact deleted path failed")
        print("[PASS] Ambiguous filename refused with both IDs and dates")
    }

    func crossVolume(_ sample: RecordingCatalogEntry) throws {
        guard let path = ProcessInfo.processInfo.environment["EV_TEST_SECOND_VOLUME"] else { return }
        let mount = URL(fileURLWithPath: path, isDirectory: true)
        guard fm.fileExists(atPath: mount.appendingPathComponent(".echovault-test-volume").path) else {
            throw Failure("Expected dedicated test image")
        }
        let file = mount.appendingPathComponent("catalog-\(UUID()).m4a")
        try fm.copyItem(at: URL(fileURLWithPath: sample.vaultPath), to: file)
        defer { try? fm.removeItem(at: file) }
        let request = ArchiveRequest(category: "其他", customer: "", topic: "可移动盘", deliverToInbox: false,
                                    vaultRootURL: vault, inboxRootURL: inbox, recordingDate: date, spec: sample.spec)
        let entry = try store.register(id: UUID(), kind: .vault, url: file, request: request, duration: "00:06")
        let result = try store.retitle(.id(entry.id), topic: "跨卷存档")
        let target = URL(fileURLWithPath: result.newPath)
        try check(try !fm.fileExists(atPath: file.path) && result.entry.vaultIdentity.device != entry.vaultIdentity.device &&
                  result.entry.vaultIdentity.matches(target) && hash(target) == entry.vaultSHA256, "Cross-volume move")
        print("[PASS] Cross-volume retitle preserved SHA-256 and refreshed identity")
    }

    func delayedReceipt(_ original: RecordingCatalogEntry) throws {
        let file = root.appendingPathComponent("delayed.m4a")
        let oldDigest = try RecordingCatalogStore.digest(URL(fileURLWithPath: original.vaultPath))
        try fm.copyItem(at: URL(fileURLWithPath: original.vaultPath), to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([2]))
        try handle.close()
        let id = UUID()
        do {
            try store.recordDelivery(id: id, vault: file, inbox: inbox, spec: original.spec,
                                     digest: oldDigest, artifacts: original.inboxArtifacts)
            throw Failure("Delayed receipt adopted a replacement")
        } catch RecoveryError.fileChanged {}
        try check(try !store.read().entries.contains { $0.id == id }, "Bound wrong identity to an old digest")
        print("[PASS] Delayed delivery receipt refused a changed original")
    }

    func synchronization(_ entry: RecordingCatalogEntry) async throws {
        let suite = "EchoVault-Catalog-Tests-" + UUID().uuidString
        guard let prefs = UserDefaults(suiteName: suite) else { throw Failure("No isolated preferences") }
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(vault.path, forKey: "echovault.vaultRootPath")
        prefs.set(inbox.path, forKey: "echovault.inboxRootPath")
        prefs.set(false, forKey: "echovault.deliverToInbox")
        let diagnosticRoot = root.appendingPathComponent("Diagnostic")
        let diagnostic = AppState(isDiagnosticSession: true, catalogStore: RecordingCatalogStore(appSupport: diagnosticRoot))
        diagnostic.syncFromCatalog(store)
        try check(!fm.fileExists(atPath: diagnosticRoot.path) && !diagnostic.categories.contains("交付跟进"), "Diagnostics leaked")
        do {
            let state = AppState(preferences: prefs, catalogStore: store)
            let selected = state.lastSelectedCategory
            state.addRecentRecording(RecentRecording(id: UUID(), path: entry.retitleHistory[0].previousPath, topic: "旧",
                category: "旧", customer: "", durationText: entry.durationText, date: entry.recordingDate))
            state.lastSavedVaultURL = URL(fileURLWithPath: entry.retitleHistory[0].previousPath)
            state.syncFromCatalog(store)
            try check(state.recentRecordings.first?.id == entry.id && state.lastSavedVaultURL?.path == entry.vaultPath,
                      "Historic path did not reconnect")
            state.categories.append("临时分类")
            state.vaultRootPath = root.appendingPathComponent("Changed").path
            state.syncFromCatalog(store)
            let doc = try store.read()
            try check(doc.vaultRootPath == state.vaultRootPath && doc.knownCategories.contains("临时分类"), "Configuration snapshot")
            state.removeCustomCategory("临时分类")
            state.vaultRootPath = vault.path
            state.syncFromCatalog(store)
            try check(try !store.categories().contains("临时分类"), "Removed category reappeared")
            let received = OSAllocatedUnfairLock(initialState: false)
            let center = DistributedNotificationCenter.default()
            let observer = center.addObserver(forName: RecordingCatalogStore.didChangeNotification, object: nil,
                                              queue: .main) { notification in
                if notification.object == nil, notification.userInfo?.count == 1,
                   notification.userInfo?["id"] as? String == entry.id.uuidString {
                    received.withLock { $0 = true }
                }
            }
            defer { center.removeObserver(observer) }
            let result = try invoke(["retitle", "--id", entry.id.uuidString, "--topic", "实时同步", "--customer", "在线客户",
                                     "--category", "新建分类", "--allow-new-category"])
            let deadline = ContinuousClock.now + .seconds(5)
            while (state.recentRecordings.first?.topic != "实时同步" || !received.withLock({ $0 })) &&
                    ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
            }
            try check(state.recentRecordings.first?.topic == "实时同步" && state.recentRecordings.first?.customer == "在线客户" &&
                      state.recentRecordings.first?.category == "新建分类" && state.lastSavedVaultURL?.path == result["newPath"] as? String,
                      "Cross-process live update")
            try check(state.categories.contains("新建分类") && state.lastSelectedCategory == selected &&
                      state.recentCustomers.first == "在线客户", "Live settings synchronization")
            try check(received.withLock { $0 }, "Missing UUID-only distributed notification")
            state.syncFromCatalog(store)
        }
        let offline = try invoke(["retitle", "--id", entry.id.uuidString, "--topic", "重启同步", "--customer", "离线客户",
                                  "--category", "离线分类", "--allow-new-category"])
        let restored = AppState(preferences: prefs, catalogStore: store)
        try check(restored.recentRecordings.first?.topic == "重启同步" && restored.recentRecordings.first?.customer == "离线客户" &&
                  restored.recentRecordings.first?.path == offline["newPath"] as? String &&
                  restored.lastSavedVaultURL?.path == restored.recentRecordings.first?.path &&
                  restored.categories.contains("离线分类") && restored.recentCustomers.first == "离线客户", "Offline reconciliation")
        restored.syncFromCatalog(store)
        let again = AppState(preferences: prefs, catalogStore: store)
        try check(again.recentRecordings == restored.recentRecordings && again.recentCustomers == restored.recentCustomers,
                  "Preferences not persisted")
        again.syncFromCatalog(store)
        // Simulate a new recording reusing the just-vacated timestamp and title
        // before the notification can be processed on the main queue.
        let prior = try store.lookup(.id(entry.id))
        let moved = try store.retitle(.id(prior.id), topic: "移出旧位置")
        let reused = URL(fileURLWithPath: prior.vaultPath)
        try fm.copyItem(at: URL(fileURLWithPath: moved.newPath), to: reused)
        let request = ArchiveRequest(category: prior.category, customer: prior.customer, topic: prior.topic,
            deliverToInbox: false, vaultRootURL: vault, inboxRootURL: inbox, recordingDate: date, spec: prior.spec)
        let newID = UUID()
        try store.register(id: newID, kind: .vault, url: reused, request: request, duration: prior.durationText)
        again.lastSavedVaultURL = reused
        again.addRecentRecording(RecentRecording(id: newID, path: reused.path, topic: prior.topic,
            category: prior.category, customer: prior.customer, durationText: prior.durationText, date: date))
        again.syncFromCatalog(store)
        try check(again.recentRecordings.map(\.id) == [newID, prior.id] &&
                  again.recentRecordings.last?.path == moved.newPath && again.lastSavedVaultURL?.path == reused.path,
                  "Reused path dropped a distinct recording or displaced the latest save")
        print("[PASS] AppState configuration, diagnostic isolation, history, live notification and offline restart")
    }

    func run() async throws {
        try directory(root)
        defer { try? fm.removeItem(at: root) }
        try store.syncConfiguration(vaultRootPath: vault.path, categories: AppState.defaultCategories, previousCategories: nil)
        for (url, permissions) in [(support, 0o700), (store.fileURL, 0o600), (support.appendingPathComponent(".RecordingCatalog.lock"), 0o600)] {
            let actual = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            try check(actual?.intValue == permissions, "Private catalog permissions")
        }
        let split = try await deliver(split: true)
        let direct = try await deliver(split: false)
        try check(try invoke(["categories"])["categories"] as? [String] == AppState.defaultCategories, "CLI categories")
        let lookup = try invoke(["lookup", "--inbox", direct.inboxArtifacts[0].path])
        try check((lookup["entry"] as? [String: Any])?["id"] as? String == direct.id.uuidString, "CLI direct lookup")
        let unlabeled = try invoke(["list", "--unlabeled", "--limit", "1"])["entries"] as? [[String: Any]]
        try check(unlabeled?.count == 1 && unlabeled?.first?["id"] as? String == direct.id.uuidString, "CLI unlabeled")
        let updated = try reorganize(split)
        try legacyAndQuickSave(direct)
        try ambiguity(updated, direct)
        try crossVolume(direct)
        try delayedReceipt(direct)
        let renamed = try invoke(["retitle", "--inbox", direct.inboxArtifacts[0].path, "--topic", "直投后回写"])
        try check(try store.lookup(.id(direct.id)).vaultPath == renamed["newPath"] as? String, "Direct retitle writeback")
        try await synchronization(updated)
        print("[PASS] CLI categories, lookup, retitle, dry run, JSON errors and unlabeled list")
    }

    static func main() async {
        do {
            guard let path = ProcessInfo.processInfo.environment["ECHOVAULT_TEST_CLI"],
                  ProcessInfo.processInfo.environment["ECHOVAULT_APP_SUPPORT_DIR"] != nil,
                  CommandLine.arguments.contains("--offline") else { throw Failure("Run via scripts/test_offline.sh") }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("Catalog-\(UUID())", isDirectory: true)
            try await CatalogRetitleTests(root: root, cli: URL(fileURLWithPath: path)).run()
        } catch {
            fputs("[FAIL] catalog retitle: \(error)\n", stderr)
            exit(1)
        }
    }
}
