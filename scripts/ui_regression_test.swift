// From the repository root, compile all Swift sources with -D ECHOVAULT_UI_TEST.
// Use --offline. No NSApplication, permission requests, input taps, real preferences or real media.
#if !ECHOVAULT_UI_TEST
#error("Compile only with -D ECHOVAULT_UI_TEST")
#endif
import Foundation
import Combine
import AVFoundation

@main @MainActor
enum UIRegression {
    struct Failure: Error { let message: String }
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    static func main() async {
        do {
            try check(CommandLine.arguments.dropFirst().elementsEqual(["--offline"]), "expected --offline")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("EchoVault-UI-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            try upgrade(root)
            try preferencesAndMeters()
            try hotKeys()
            try await naming(root)
            try await fallbackAndPrivacy(root)
        } catch {
            fputs("[FAIL] UI regression \(error)\n", stderr)
            exit(1)
        }
    }

    static func upgrade(_ root: URL) throws {
        let id = "EchoVault-Preferences-Test-\(UUID())"
        guard let store = UserDefaults(suiteName: id) else { throw Failure(message: "No isolated preference store") }
        AppState.testPreferences = store
        defer {
            AppState.testPreferences = nil
            store.removePersistentDomain(forName: id)
        }
        let first = AppState(isDiagnosticSession: true)
        let second = AppState(isDiagnosticSession: true)
        try check(!first.deliverToInbox && !second.deliverToInbox && second.inboxRootPath.isEmpty, "fresh second launch")
        let vault = root.appendingPathComponent("archive").path
        let inbox = root.appendingPathComponent("inbox").path
        store.set(vault, forKey: "echovault.vaultRootPath")
        store.set(inbox, forKey: "echovault.inboxRootPath")
        store.set(false, forKey: "echovault.deliverToInbox")
        store.set(["Custom"], forKey: "echovault.categories.v2")
        store.set(["Synthetic"], forKey: "echovault.recentCustomers")
        store.set("hd_stereo", forKey: "echovault.outputSpec.v2")
        let old = AppState(isDiagnosticSession: true)
        try check(old.vaultRootPath == vault && old.inboxRootPath == inbox && !old.deliverToInbox &&
                  old.outputSpec == .hdStereo && old.categories == ["Custom"] && old.recentCustomers == ["Synthetic"],
                  "lost upgrade settings")
        store.set(true, forKey: "echovault.deliverToInbox")
        try check(AppState(isDiagnosticSession: true).deliverToInbox, "lost authorized delivery")
        print("[PASS] 31 second launch, upgraded destinations, saved opt-in/out, categories, customers and chosen format")
    }

    static func preferencesAndMeters() throws {
        let state = AppState(isDiagnosticSession: true)
        try check(!state.deliverToInbox && !state.hasInboxDestination && state.quickSaveRootURL == nil, "new install delivery")
        try check(state.vaultRootURL.deletingLastPathComponent().standardizedFileURL == URL.documentsDirectory.standardizedFileURL,
                  "default vault must follow current Documents")
        try check(state.outputSpec == .naturalStereo && state.outputSpec.detailDescription.contains("居中"), "mixed default")
        state.outputSpec = .hdStereo
        state.preprocessInboxAudio = false
        try check(state.outputSpec.detailDescription.contains("左耳") && !state.preprocessInboxAudio, "preserve role channels")
        state.playFeedbackSounds = false
        state.recordCustomerUsage("isolated")
        state.privacyMode = true
        state.micAuthStatus = .authorized
        state.systemAudioPermissionStatus = .unknown
        state.disablePrivateAPIs = true
        try check(!state.hasPermissionIssue && state.systemAudioPermissionStatus == .unknown, "unknown is distinct from denied")
        state.systemAudioPermissionStatus = .denied
        try check(state.hasPermissionIssue && state.isSystemAudioDenied && !state.isMicDenied, "denied source")
        state.systemAudioPermissionStatus = .authorized
        state.captureWarning = "capture failed"
        try check(!state.hasPermissionIssue && state.recordingWarning == "capture failed", "capture warning independent of permissions")
        state.captureWarning = nil
        let fresh = AppState(isDiagnosticSession: true)
        try check(fresh.playFeedbackSounds && !fresh.privacyMode && fresh.recentCustomers.isEmpty &&
                  !fresh.disablePrivateAPIs && fresh.outputSpec == .naturalStereo, "diagnostic isolation")
        print("[PASS] 25 31 32 33 output, fresh defaults, diagnostic isolation, permission presentation state")

        let history = LevelHistory()
        var seconds: [Int] = []
        var pairs = 0
        let secondsToken = state.$displayedSeconds.dropFirst().sink { seconds.append($0) }
        defer { secondsToken.cancel() }
        state.onMeterLevels = { mic, system in
            pairs += 1
            history.push(mic: mic, system: system)
        }
        for tick in 1...80 {
            state.elapsedSeconds = Double(tick) / 20
            state.trackAudibility(mic: Float(tick) / 100, system: Float(100 - tick) / 100, elapsed: state.elapsedSeconds)
        }
        try check(seconds == [1, 2, 3, 4] && pairs == 80 && history.cursor == 8, "meter publication count")
        for index in 0..<LevelHistory.capacity {
            let frame = history.frames[(history.cursor + index) % LevelHistory.capacity]
            try check(frame.mic == Float(index + 9) / 100 && frame.system == Float(91 - index) / 100, "cycled stereo sample \(index)")
        }
        state.trackAudibility(mic: 0, system: 0, elapsed: 33.9)
        try check(!state.isSilenceWarning, "premature silence warning")
        state.trackAudibility(mic: 0, system: 0, elapsed: 34)
        try check(state.isSilenceWarning && state.recordingWarning != nil, "silence warning missing")
        state.resetAudibility()
        history.reset()
        try check(!state.isSilenceWarning && history.cursor == 0 && history.frames.allSatisfy { $0.mic == 0 && $0.system == 0 }, "meter reset")
        var changes = 0
        let waveform = history.objectWillChange.sink { changes += 1 }
        defer { waveform.cancel() }
        for tick in 1...100 {
            history.push(mic: Float(tick), system: -Float(tick), notify: false)
        }
        try check(changes == 0 && history.cursor == 28 && history.frames[27].mic == 100 &&
                  history.frames[28].system == -29, "hidden history lost or invalidated")
        history.push(mic: 0.3, system: 0.8)
        try check(changes == 1 && history.cursor == 29 && history.frames[28].system == 0.8, "visible waveform stalled")
        history.reset()
        try check(changes == 2 && history.cursor == 0, "waveform reset missed")
        print("[PASS] hidden waveform history, immediate updates on reveal and reset")
        print("[PASS] 28 atomic meter pairs, history rollover, silence and seconds")
    }

    static func hotKeys() throws {
        let state = AppState(isDiagnosticSession: true)
        var starts = 0, toggles = 0
        var registrations: [UInt32] = []
        var outcomes = [false, true, false, false, false, true, false, true]
        HotKeyManager.testRegistration = { code, _ in
            registrations.append(code)
            return outcomes.isEmpty ? false : outcomes.removeFirst()
        }
        defer { HotKeyManager.testRegistration = nil }
        let manager = HotKeyManager(isPreview: true, onRegistrationError: { state.hotKeyError = $0 },
                                    onToggleRecording: { toggles += 1 }, onStartRecording: { starts += 1 })
        let original = HotKeyManager.defaultKeyCode
        let mods = HotKeyManager.defaultModifiers
        let next = original + 1
        try check(state.hotKeyError != nil && registrations == [original], "initial conflict")
        manager.retryRegistration()
        try check(state.hotKeyError == nil, "retry")
        manager.setEditingShortcut(true)
        manager.receiveHotKey()
        manager.retryRegistration()
        try check(toggles == 0 && registrations.count == 2, "edit suppression")
        manager.setEditingShortcut(false)
        try check(state.hotKeyError != nil, "failed edit restore")
        try check(!manager.update(keyCode: next, modifiers: mods) && state.hotKeyError != nil, "failed rollback")
        try check(manager.currentKeyCode == original && registrations.suffix(2).elementsEqual([next, original]), "restore old key")
        try check(manager.update(keyCode: next, modifiers: mods) && state.hotKeyError == nil, "replace conflict")
        try check(!manager.resetToDefault() && manager.currentKeyCode == next && state.hotKeyError == nil && outcomes.isEmpty,
                  "rollback to working binding")
        let monitor = manager.singleKeys
        try check(monitor.status == .off && !monitor.isTesting, "diagnostic monitor must start off")
        monitor.simulateTap(active: true)
        monitor.beginTest()
        monitor.simulateTap(active: false)
        manager.receiveHotKey()
        try check(monitor.isTesting && monitor.status == .off && toggles == 0, "interruption ended test")
        monitor.simulateTap(active: true)
        try check(monitor.isTesting, "resume armed a real shortcut")
        monitor.simulateRecognitionInTest()
        manager.receiveHotKey()
        try check(monitor.testMessage?.contains("识别成功") == true && starts == 0 && toggles == 0, "dry run leaked through")
        monitor.endTest()
        manager.receiveHotKey()
        try check(toggles == 1 && starts == 0, "stop shortcut was blocked after test")
        print("[PASS] 21 22 32 interrupted dry run, simulated registration failure, editing, retry and rollback")
    }

    static func preparedState(_ root: URL) -> AppState {
        let state = AppState(isDiagnosticSession: true)
        state.vaultRootPath = root.appendingPathComponent("vault").path
        state.inboxRootPath = root.appendingPathComponent("inbox").path
        state.deliverToInbox = true
        return state
    }

    static func intent(_ state: AppState) -> RecordingIntent {
        RecordingIntent(category: "离线", customer: "样例", topic: "主题", deliverToInbox: true,
                        preprocessInboxAudio: state.preprocessInboxAudio,
                        vaultRootURL: state.vaultRootURL, inboxRootURL: state.inboxRootURL)
    }

    static func naming(_ root: URL) async throws {
        let state = preparedState(root)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var drafts: [RecordingIntent] = []
        var saves: [Bool] = []
        var fullDisk = false
        let sheet = SaveNamingViewModel(appState: state, discardAuth: DiscardAuthService(), recordingDate: date,
            durationFormatted: "00:01", defaultTopic: "主题", onConfirmSave: { _, _, _, deliver in
                saves.append(deliver)
                await Task.yield()
                return .success(ArchiveResult(vaultFileURL: root.appendingPathComponent("mock.m4a"), inboxFileURL: nil))
            }, onAuthorizeDiscard: { .cancelled }, onDiscard: { .failure(RecoveryError.unreadable) })
        sheet.configureDraft(initial: intent(state), warning: nil, requiresExplicitSave: false) {
            if fullDisk { throw RecoveryError.unreadable }
            drafts.append($0)
        }
        try check(sheet.canDeliver && sheet.deliverToInbox && !sheet.isCountdownPaused, "normal delivery default")
        sheet.deliverToInbox = false
        try check(drafts.last?.deliverToInbox == false && state.deliverToInbox && sheet.isCountdownPaused, "per-item opt out")
        let stored = try JSONEncoder().encode(drafts.last)
        let restored = try JSONDecoder().decode(RecordingIntent.self, from: stored)
        try check(!restored.deliverToInbox, "opt out after reload")
        sheet.deliverToInbox = true
        state.deliverToInbox = false
        try check(!sheet.canDeliver && !sheet.deliverToInbox && drafts.last?.deliverToInbox == false, "global veto")
        state.deliverToInbox = true
        try check(!sheet.deliverToInbox, "silent re-enable")
        for change in 0..<4 {
            sheet.deliverToInbox = true
            switch change {
            case 0: state.vaultRootPath = root.appendingPathComponent("vault2").path
            case 1: state.inboxRootPath = root.appendingPathComponent("inbox2").path
            case 2: state.preprocessInboxAudio.toggle()
            default: state.inboxPrepScriptPath = root.appendingPathComponent("unused").path
            }
            try check(sheet.destinationChanged && !sheet.deliverToInbox && drafts.last?.requiresExplicitSave == true, "changed target \(change)")
            try check(await sheet.commitImmediately() == false, "changed target accepted")
            sheet.adoptCurrentDestination()
            try check(!sheet.destinationChanged && !sheet.deliverToInbox && sheet.canDeliver &&
                      drafts.last?.requiresExplicitSave == false, "target approval \(change)")
        }
        try check(drafts.last?.prepScript?.path == state.inboxPrepScriptPath, "script change")
        fullDisk = true
        sheet.topic = "暂存失败"
        try check(await sheet.commitImmediately() == false, "failed draft write allowed commit")
        try check(sheet.draftError != nil && saves.isEmpty, "draft warning")
        fullDisk = false
        sheet.topic = String(repeating: "语", count: 300)
        try check(sheet.filenameError != nil, "overlong filename")
        try check(await sheet.commitImmediately() == false, "oversize commit")
        sheet.topic = "有效"
        try check(sheet.filenameError == nil && sheet.draftError == nil, "filename correction")
        let original = URL(fileURLWithPath: sheet.fullPathPreviewTooltip)
        try check(original.path.hasPrefix(root.path + "/"), "preview escaped fixture")
        try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: original, options: .withoutOverwriting)
        let preview = AudioFileArchiver.previewVaultRelativePath(category: sheet.selectedCategory, customer: sheet.customerName,
            topic: sheet.effectiveTopic, date: date, vaultRootURL: state.vaultRootURL)
        try check(preview.hasSuffix("_1.m4a"), "collision preview")
        for index in 1...100 { _ = state.addCustomCategory("分类\(index)") }
        sheet.availableHeight = 380
        try check(sheet.formHeight(contentHeight: 5000) == 192 && sheet.formHeight(contentHeight: 120) == 120, "form bounds")
        sheet.confirmSave()
        sheet.confirmSave()
        try check(await sheet.commitImmediately(), "join pending commit")
        try check(await sheet.commitImmediately(), "completed commit result")
        try check(saves == [false] && !sheet.isSaving, "duplicate commit or unintended delivery")
        print("[PASS] 07 29 opt-out, destination approval, failed draft, name validation, collision, height and save coalescing")
    }

    static func fallbackAndPrivacy(_ root: URL) async throws {
        let state = preparedState(root)
        var hidden = 0, saves = 0
        var saved: RecordingIntent?
        let sheet = SaveNamingViewModel(appState: state, discardAuth: DiscardAuthService(), recordingDate: Date(),
            durationFormatted: "00:01", defaultTopic: "主题", onConfirmSave: { _, _, _, _ in
                saves += 1
                return .failure(RecoveryError.unreadable)
            }, onAuthorizeDiscard: { .cancelled }, onDiscard: { .failure(RecoveryError.unreadable) })
        sheet.configureDraft(initial: intent(state), warning: "随手存失败", requiresExplicitSave: true) { saved = $0 }
        sheet.startCountdown()
        sheet.confirmSave(automatic: true)
        try check(!sheet.isSaving && !sheet.canDeliver && sheet.isCountdownPaused &&
                  saved?.deliverToInbox == false && saved?.requiresExplicitSave == true, "quick save failure")
        try check(await sheet.commitImmediately() == false, "fallback auto-save")
        sheet.onRequestHide = { hidden += 1 }
        state.phase = .recording
        state.privacyMode = true
        state.hasPendingArchiveWindow = true
        state.statusBannerMessage = "error"
        state.hotKeyError = "shortcut"
        try check(state.isPrivateRecording && hidden == 1 && state.hasPendingArchiveWindow, "privacy hide or pending flag")
        state.statusBannerMessage = nil
        state.phase = .idle
        try check(!state.isPrivateRecording && state.hasPendingArchiveWindow && state.hotKeyError != nil, "pending cleared with banner")
        sheet.onSaveElsewhere = { true }
        sheet.confirmSave(elsewhere: true)
        try check(await sheet.commitImmediately(), "manual export")
        try check(saves == 0 && state.deliverToInbox, "quick save failure leaked to normal archive")
        print("[PASS] 06 24 30 explicit fallback, privacy hide callback, independent pending and status flags")
    }
}
