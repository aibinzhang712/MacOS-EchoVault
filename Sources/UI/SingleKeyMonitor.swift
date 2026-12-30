import AppKit
import Carbon.HIToolbox
import Combine

/// A passive event tap covers both EchoVault and other apps. It never consumes
/// input, reads characters, or persists event data. No tap or permission request
/// is made with the default settings.
@MainActor
final class SingleKeyMonitor: ObservableObject {
    enum Status { case off, needsPermission, unavailable, active }

    private static let defaultsKey = "echovault.hotkey.singleKeySettings"
    private let isPreview: Bool
    @Published private(set) var status: Status = .off
    @Published var settings: SingleKeySettings {
        didSet {
            guard !isPreview, settings != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: Self.defaultsKey)
            if isTesting { beginTest() } else { cancelGesture() }
            if settings.isEnabled != oldValue.isEnabled { refresh() }
        }
    }

    var isEditingShortcut = false {
        didSet { endTest() }
    }

    private let onStart: @MainActor () -> Void
    private lazy var tracker = SingleKeyTracker { [weak self] in self?.recognized() }
    @Published private(set) var testMessage: String?
    var isTesting: Bool { testMessage != nil }
    private var tap: CFMachPort?
    private var subscriptions = Set<AnyCancellable>()
    private var interruptions = Set<Notification.Name>()

    init(isPreview: Bool = false, onStart: @escaping @MainActor () -> Void) {
        self.onStart = onStart
        self.isPreview = isPreview
        settings = isPreview ? SingleKeySettings() : SingleKeySettings.load(from: UserDefaults.standard.data(forKey: Self.defaultsKey))
        guard !isPreview else { return }
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &subscriptions)

        let workspace = NSWorkspace.shared.notificationCenter
        for (pause, resume) in [
            (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
        ] {
            workspace.publisher(for: pause)
                .sink { [weak self] _ in
                    self?.interruptions.insert(pause)
                    self?.removeTap()
                }
                .store(in: &subscriptions)
            workspace.publisher(for: resume)
                .sink { [weak self] _ in
                    self?.interruptions.remove(pause)
                    self?.refresh()
                }
                .store(in: &subscriptions)
        }
        refresh()
    }

    deinit {
        if let tap { CFMachPortInvalidate(tap) }
    }

    func requestPermission() {
        guard !isPreview, settings.isEnabled else { return }
        if !CGRequestListenEventAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
        refresh()
    }

    func refresh() {
        guard !isPreview, settings.isEnabled, interruptions.isEmpty else {
            removeTap()
            return
        }
        guard CGPreflightListenEventAccess() else {
            removeTap()
            status = .needsPermission
            return
        }
        if let tap, CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) {
            if status != .active { status = .active }
            return
        }
        removeTap()
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                if let context {
                    let monitor = Unmanaged<SingleKeyMonitor>.fromOpaque(context).takeUnretainedValue()
                    // The source below runs exclusively on the main run loop.
                    MainActor.assumeIsolated { monitor.handle(type, event: event) }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            status = .unavailable
            return
        }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        status = CGEvent.tapIsEnabled(tap: port) ? .active : .unavailable
        if isTesting && status == .active { beginTest() }
    }

    private func removeTap() {
        // A system interruption is never permission to turn a dry run into a real start.
        cancelGesture()
        if isTesting { testMessage = "监听已暂停。恢复后仍为按键测试，录音快捷键暂不可用。" }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        if status != .off { status = .off }
    }

    func cancelGesture() {
        tracker.reset()
    }

    func beginTest() {
        guard status == .active, !isEditingShortcut else { return }
        cancelGesture()
        testMessage = "请按设置的方式操作。测试成功后，点“结束测试”恢复录音快捷键。"
        tracker.onTestFeedback = { [weak self] message in self?.testMessage = message }
    }

    func endTest() {
        cancelGesture()
        tracker.onTestFeedback = nil
        if isTesting { testMessage = nil }
    }

    private func handle(_ type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            cancelGesture()
            if isTesting { testMessage = "按键监听中断，测试仍然有效。请重新按键。" }
            if type == .tapDisabledByTimeout, let tap, CGPreflightListenEventAccess() {
                CGEvent.tapEnable(tap: tap, enable: true)
                if CGEvent.tapIsEnabled(tap: tap) { return }
            }
            status = .unavailable
            return
        }
        guard !isEditingShortcut, status == .active else { return }
        tracker.handle(type, event: event, settings: settings)
    }

    #if ECHOVAULT_UI_TEST
    func simulateTap(active: Bool) {
        precondition(isPreview)
        if !active { removeTap(); return }
        status = .active
        if isTesting { beginTest() }
    }

    func simulateRecognitionInTest() {
        precondition(isPreview && isTesting)
        recognized()
    }
    #endif

    private func recognized() {
        if isTesting {
            testMessage = "识别成功，未启动录音。请先结束测试再使用快捷键。"
            return
        }
        // Keep the tap callback short even on first use with pending audio permissions.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.status == .active, !self.isEditingShortcut, !self.isTesting,
                  self.interruptions.isEmpty, !IsSecureEventInputEnabled() else { return }
            guard CGPreflightListenEventAccess() else {
                self.refresh()
                return
            }
            self.onStart()
        }
    }
}

/// The passive tap and the offline tests both drive this event/timer path.
/// Only configured gestures can reach onRecognized.
@MainActor
final class SingleKeyTracker {
    private var gesture = SingleKeyGesture()
    private var timer: Timer?
    private let flags: (CGEventSourceStateID) -> CGEventFlags
    private let keyDown: (CGKeyCode) -> Bool
    private let onRecognized: () -> Void
    var onTestFeedback: ((String) -> Void)?

    init(flags: @escaping (CGEventSourceStateID) -> CGEventFlags = { CGEventSource.flagsState($0) },
         keyDown: @escaping (CGKeyCode) -> Bool = { CGEventSource.keyState(.combinedSessionState, key: $0) },
         onRecognized: @escaping () -> Void) {
        self.flags = flags
        self.keyDown = keyDown
        self.onRecognized = onRecognized
    }

    deinit { timer?.invalidate() }

    func reset() {
        _ = gesture.reset()
        timer?.invalidate()
        timer = nil
    }

    func handle(_ type: CGEventType, event: CGEvent, settings: SingleKeySettings) {
        guard type == .keyDown || type == .keyUp || type == .flagsChanged else {
            if timer != nil { onTestFeedback?("鼠标点击中断了长按，请重新尝试。") }
            reset()
            return
        }
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let action = gesture.handle(
            type: type, key: key, flags: event.flags,
            isRepeat: type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            time: Double(event.timestamp) / 1_000_000_000, settings: settings
        )
        if onTestFeedback != nil {
            let target = (settings.holdEnabled && key == settings.holdKey)
                || (settings.tripleEnabled && key == settings.tripleKey)
            if !target, type == .flagsChanged, let other = SingleKey.modifiers.first(where: { $0.id == key }) {
                onTestFeedback?("收到的是\(other.title)，请检查按键左右侧。")
            } else if !target && timer != nil {
                onTestFeedback?("其他按键中断了长按，请单独按住指定按键。")
            } else if action == .armTimer {
                onTestFeedback?("已检测到按下，请继续按住…")
            } else if target && action == .cancelTimer && timer != nil {
                onTestFeedback?(settings.tripleEnabled && key == settings.tripleKey
                    ? "已松开，继续连按可测试三击。" : "长按未完成，请单独按住指定按键。")
            }
        }
        guard action != .none else { return }
        timer?.invalidate()
        timer = nil
        switch action {
        case .armTimer:
            schedule(after: settings.holdDuration) { tracker in tracker.checkHold(key: key) }
        case .start:
            onRecognized()
        case .cancelTimer, .none:
            break
        }
    }

    private func schedule(after interval: TimeInterval, action: @escaping @MainActor (SingleKeyTracker) -> Void) {
        let next = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                action(self)
            }
        }
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    private func checkHold(key: Int) {
        switch SingleKey.holdState(key, flags: flags, keyDown: keyDown) {
        case .down:
            if gesture.holdElapsed() == .start { onRecognized() }
        case .up:
            // A release may have reached the system before its event is delivered.
            // Keep the original timestamp briefly. Only the matching release can
            // confirm the hold, and a missing release must never fire a recording.
            onTestFeedback?("等待松开按键，核对长按时长…")
            schedule(after: 2) { tracker in
                tracker.reset()
                tracker.onTestFeedback?("未收到松开事件，请重新按一次。")
            }
        case .conflict:
            reset()
            onTestFeedback?("同时检测到其他修饰键，请单独按住指定按键。")
        }
    }
}
