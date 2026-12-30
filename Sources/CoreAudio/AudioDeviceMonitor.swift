import AppKit
import CoreAudio
import Foundation
import OSLog
import os

/// Transport category for rendering context-aware hardware icons in the Liquid Glass UI.
enum AudioDeviceKind: Equatable {
    case builtInMic
    case builtInSpeaker
    case bluetoothHeadset
    case usbAudio
    case airPlay
    case externalOther

    var micSymbol: String {
        switch self {
        case .bluetoothHeadset: return "airpodspro"
        case .usbAudio: return "mic.badge.plus"
        default: return "mic.fill"
        }
    }

    var outputSymbol: String {
        switch self {
        case .bluetoothHeadset: return "headphones"
        case .airPlay: return "airplayaudio"
        case .usbAudio: return "hifispeaker.fill"
        default: return "speaker.wave.2.fill"
        }
    }
}

struct AudioRouteInfo: Equatable {
    let inputDeviceID: AudioDeviceID
    let outputDeviceID: AudioDeviceID
    let inputName: String
    let outputName: String
    let inputKind: AudioDeviceKind
    let outputKind: AudioDeviceKind
    let inputSampleRate: Double
    let outputSampleRate: Double
    let inputChannelCount: UInt32
    let outputChannelCount: UInt32
}

/// Pure reminder state. The monitor supplies snapshots and monotonic time.
/// App identity tracks a continuous input session, while the UUID scopes UI actions.
struct CallSessionTracker {
    typealias Candidate = (pid: pid_t, bundleID: String, displayName: String?)

    struct Call: Sendable {
        let id = UUID()
        let appName: String?
        let firstSeen: TimeInterval
        var ignored = false
    }

    struct Change: Sendable {
        var ended: UUID?
        var present: Call?
    }

    private struct Key: Hashable {
        let pid: pid_t
        let bundle: String
        init(_ candidate: Candidate) {
            pid = candidate.pid
            bundle = candidate.bundleID
        }
    }

    private var calls: [Key: Call] = [:]
    private(set) var presentedCallID: UUID?

    mutating func update(_ candidates: [Candidate], enabled: Bool, at now: TimeInterval,
                         preferred: (String) -> Bool = { _ in false }) -> Change {
        var change = Change()
        var fresh: [Key: Call] = [:]
        if enabled {
            for candidate in candidates {
                let key = Key(candidate)
                fresh[key] = calls[key] ?? Call(appName: candidate.displayName, firstSeen: now)
            }
        }
        calls = fresh
        if let id = presentedCallID, !fresh.values.contains(where: { $0.id == id }) {
            presentedCallID = nil
            change.ended = id
        }
        guard enabled, presentedCallID == nil else { return change }
        for candidate in candidates {
            guard let call = fresh[Key(candidate)], !call.ignored, now - call.firstSeen >= 3 else { continue }
            let isPreferred = preferred(candidate.bundleID)
            if change.present == nil || isPreferred { change.present = call }
            if isPreferred { break }
        }
        presentedCallID = change.present?.id
        return change
    }

    mutating func ignore(_ id: UUID) -> Bool {
        guard presentedCallID == id, let key = calls.first(where: { $0.value.id == id })?.key else { return false }
        calls[key]?.ignored = true
        presentedCallID = nil
        return true
    }
}

// HAL state and work items belong to queue. Flags are lock-protected, and all
// UI callback registration and invocation are confined to the main actor.
final class AudioDeviceMonitor: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "AudioDeviceMonitor")
    private let queue = DispatchQueue(label: "com.aibinzhang.EchoVault.deviceMonitor", qos: .utility)

    private let queueKey = DispatchSpecificKey<Bool>()

    @MainActor var onRouteChanged: ((AudioRouteInfo) -> Void)?
    typealias Call = CallSessionTracker.Call
    @MainActor var onCallDetected: ((Call) -> Void)?
    @MainActor var onCallEnded: ((UUID) -> Void)?

    private struct MonitorFlags {
        var isRecording = false
        var isCallDetectionEnabled = true
        var preferBuiltInMicForBluetooth = true
    }

    private let flagsLock = OSAllocatedUnfairLock(initialState: MonitorFlags())
    private var isMonitoring = false

    private var currentInputDeviceID: AudioDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var currentOutputDeviceID: AudioDeviceID = AudioObjectID(kAudioObjectUnknown)

    private var routeDebounceWorkItem: DispatchWorkItem?
    private var activePollWorkItem: DispatchWorkItem?
    private var tracker = CallSessionTracker()

    private var systemListenerRegistered = false
    private var inputListenersRegistered = false
    private var outputListenersRegistered = false

    private static let knownMeetingBundleMap: [String: String] = [
        "com.tencent.meeting": "腾讯会议",
        "com.tencent.wemeet": "腾讯会议",
        "com.electron.lark": "飞书",
        "com.bytedance.feishu": "飞书",
        "com.larksuite.larkapp": "飞书",
        "com.alibaba.dingtalkmac": "钉钉",
        "com.dingtalk.mac": "钉钉",
        "com.tencent.xinwechat": "微信",
        "com.tencent.weworkmac": "企业微信",
        "us.zoom.xos": "Zoom",
        "com.apple.facetime": "FaceTime",
        "com.apple.avconferenced": "FaceTime",
        "com.apple.telephonyutilities": "电话",
        "com.microsoft.teams2": "Microsoft Teams",
        "com.microsoft.teams": "Microsoft Teams",
        "com.google.chrome": "浏览器通话",
        "com.microsoft.edgemac": "浏览器通话",
        "com.apple.safari": "浏览器通话"
    ]

    private static let excludedInputBundleTokens: [String] = [
        "doubaoime",
        "inputmethod",
        "sogou",
        "baiduinput",
        "rime",
        "wetype",
        "iflyime",
        "shuangpin",
        "typeless",
        "wispr",
        "superwhisper",
        "spokenly",
        "macwhisper",
        "voiceink"
    ]

    private static let excludedSystemBundlePrefixes: [String] = [
        "com.apple.corespeech",
        "com.apple.assistantd",
        "com.apple.siri",
        "com.apple.speechrecognition",
        "com.apple.dictation",
        "com.apple.accessibility",
        "com.apple.controlcenter",
        "com.apple.audiomxd",
        "com.apple.cmio",
        "com.apple.systemsoundserverd",
        "com.apple.mediaremoted",
        "cn.better365.ishot"
    ]

    init() { queue.setSpecific(key: queueKey, value: true) }

    deinit {
        stop()
    }

    func updateFlags(
        isRecording: Bool? = nil,
        isCallDetectionEnabled: Bool? = nil,
        preferBuiltInMicForBluetooth: Bool? = nil
    ) {
        let change = flagsLock.withLock { state in
            let before = state.isCallDetectionEnabled && !state.isRecording
            if let isRecording { state.isRecording = isRecording }
            if let isCallDetectionEnabled { state.isCallDetectionEnabled = isCallDetectionEnabled }
            if let preferBuiltInMicForBluetooth { state.preferBuiltInMicForBluetooth = preferBuiltInMicForBluetooth }
            let enabled = state.isCallDetectionEnabled && !state.isRecording
            return (changed: before != enabled, enabled: enabled)
        }
        if change.changed {
            // A rapid disable/enable pair must still invalidate the earlier session.
            queue.async { [weak self] in self?.evaluateMicActivity(allow: change.enabled) }
        }
    }

    func start(
        isRecording: Bool,
        isCallDetectionEnabled: Bool,
        preferBuiltInMicForBluetooth: Bool = true
    ) {
        updateFlags(
            isRecording: isRecording,
            isCallDetectionEnabled: isCallDetectionEnabled,
            preferBuiltInMicForBluetooth: preferBuiltInMicForBluetooth
        )
        queue.async { [weak self] in
            guard let self, !self.isMonitoring else { return }
            self.isMonitoring = true

            self.registerSystemListeners()
            self.syncDeviceListenersAndEmit(emitRouteChange: true)
            self.evaluateMicActivity()
        }
    }

    func refreshRouteNow() {
        queue.async { [weak self] in
            guard let self, self.isMonitoring else { return }
            let info = self.buildRouteInfo()
            DispatchQueue.main.async { [weak self] in
                self?.onRouteChanged?(info)
            }
        }
    }

    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil { stopOnQueue() }
        else { queue.sync { stopOnQueue() } }
    }

    private func stopOnQueue() {
        guard isMonitoring else { return }
        isMonitoring = false
        routeDebounceWorkItem?.cancel()
        activePollWorkItem?.cancel()
        activePollWorkItem = nil
        if let id = tracker.presentedCallID {
            DispatchQueue.main.async { [weak self] in self?.onCallEnded?(id) }
        }
        tracker = CallSessionTracker()
        unregisterInputListeners()
        unregisterOutputListeners()
        unregisterSystemListeners()
        currentInputDeviceID = AudioObjectID(kAudioObjectUnknown)
        currentOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
    }

    func ignoreCall(_ id: UUID) {
        queue.async { [weak self] in
            guard let self, self.tracker.ignore(id) else { return }
            self.evaluateMicActivity()
        }
    }

    /// Recheck a click asynchronously so a stale banner cannot start a new call.
    func confirmCall(_ id: UUID, completion: @escaping @MainActor (Bool) -> Void) {
        queue.async { [weak self] in
            self?.evaluateMicActivity()
            let current = self?.tracker.presentedCallID == id
            DispatchQueue.main.async { completion(current) }
        }
    }

    func captureRoute(fallback: AudioRouteInfo, microphoneUID: String? = nil) -> AudioRouteInfo {
        queue.sync { isMonitoring ? buildRouteInfo(microphoneUID: microphoneUID) : fallback }
    }

    func currentRouteInfo(microphoneUID: String? = nil) -> AudioRouteInfo {
        queue.sync {
            buildRouteInfo(microphoneUID: microphoneUID)
        }
    }

    // MARK: - Core Audio Listeners

    private func registerSystemListeners() {
        guard !systemListenerRegistered else { return }
        let systemObj = AudioObjectID(kAudioObjectSystemObject)

        var inAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        AudioObjectAddPropertyListenerBlock(systemObj, &inAddr, queue, systemPropertyBlock)
        AudioObjectAddPropertyListenerBlock(systemObj, &outAddr, queue, systemPropertyBlock)
        systemListenerRegistered = true
    }

    private func unregisterSystemListeners() {
        guard systemListenerRegistered else { return }
        let systemObj = AudioObjectID(kAudioObjectSystemObject)

        var inAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        AudioObjectRemovePropertyListenerBlock(systemObj, &inAddr, queue, systemPropertyBlock)
        AudioObjectRemovePropertyListenerBlock(systemObj, &outAddr, queue, systemPropertyBlock)
        systemListenerRegistered = false
    }

    private lazy var systemPropertyBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.handleHardwareNotification()
    }

    private lazy var inputDevicePropertyBlock: AudioObjectPropertyListenerBlock = { [weak self] numberAddresses, addresses in
        guard let self else { return }
        var sawRouteOrFormatChange = false
        var sawMicRunningChange = false

        let count = Int(numberAddresses)
        for i in 0..<count {
            let sel = addresses.advanced(by: i).pointee.mSelector
            if sel == kAudioDevicePropertyDeviceIsRunningSomewhere {
                sawMicRunningChange = true
            } else if sel == kAudioDevicePropertyNominalSampleRate || sel == kAudioDevicePropertyStreamFormat {
                sawRouteOrFormatChange = true
            }
        }

        if sawRouteOrFormatChange {
            self.scheduleRouteDebounce()
        }
        if sawMicRunningChange {
            self.evaluateMicActivity()
        }
    }

    private lazy var outputDevicePropertyBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.scheduleRouteDebounce()
    }

    private func handleHardwareNotification() {
        syncDeviceListenersAndEmit(emitRouteChange: false)
        scheduleRouteDebounce()
        evaluateMicActivity()
    }

    private func syncDeviceListenersAndEmit(emitRouteChange: Bool) {
        let newInID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let newOutID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)

        if newInID != currentInputDeviceID {
            unregisterInputListeners()
            currentInputDeviceID = newInID
            registerInputListeners(for: newInID)
        }

        if newOutID != currentOutputDeviceID {
            unregisterOutputListeners()
            currentOutputDeviceID = newOutID
            registerOutputListeners(for: newOutID)
        }

        if emitRouteChange {
            let info = buildRouteInfo()
            DispatchQueue.main.async { [weak self] in
                self?.onRouteChanged?(info)
            }
        }
    }

    private func registerInputListeners(for deviceID: AudioDeviceID) {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return }
        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var runningAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(deviceID, &rateAddr, queue, inputDevicePropertyBlock)
        AudioObjectAddPropertyListenerBlock(deviceID, &formatAddr, queue, inputDevicePropertyBlock)
        AudioObjectAddPropertyListenerBlock(deviceID, &runningAddr, queue, inputDevicePropertyBlock)
        inputListenersRegistered = true
    }

    private func unregisterInputListeners() {
        guard inputListenersRegistered, currentInputDeviceID != AudioObjectID(kAudioObjectUnknown) else { return }
        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var runningAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(currentInputDeviceID, &rateAddr, queue, inputDevicePropertyBlock)
        AudioObjectRemovePropertyListenerBlock(currentInputDeviceID, &formatAddr, queue, inputDevicePropertyBlock)
        AudioObjectRemovePropertyListenerBlock(currentInputDeviceID, &runningAddr, queue, inputDevicePropertyBlock)
        inputListenersRegistered = false
    }

    private func registerOutputListeners(for deviceID: AudioDeviceID) {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return }
        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(deviceID, &rateAddr, queue, outputDevicePropertyBlock)
        AudioObjectAddPropertyListenerBlock(deviceID, &formatAddr, queue, outputDevicePropertyBlock)
        outputListenersRegistered = true
    }

    private func unregisterOutputListeners() {
        guard outputListenersRegistered, currentOutputDeviceID != AudioObjectID(kAudioObjectUnknown) else { return }
        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(currentOutputDeviceID, &rateAddr, queue, outputDevicePropertyBlock)
        AudioObjectRemovePropertyListenerBlock(currentOutputDeviceID, &formatAddr, queue, outputDevicePropertyBlock)
        outputListenersRegistered = false
    }

    private func scheduleRouteDebounce() {
        routeDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isMonitoring else { return }
            self.syncDeviceListenersAndEmit(emitRouteChange: true)
        }
        routeDebounceWorkItem = work
        queue.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    // MARK: - 3s Call Detection (Excluding IMEs like 豆包输入法)

    private func evaluateMicActivity(allow: Bool = true) {
        guard isMonitoring else { return }
        activePollWorkItem?.cancel()
        activePollWorkItem = nil
        let flags = flagsLock.withLock { $0 }
        let enabled = allow && flags.isCallDetectionEnabled && !flags.isRecording
        let active = enabled && isDeviceRunningSomewhere(currentInputDeviceID)
        let candidates = active ? Self.activeCandidateInputProcesses() : []
        let change = tracker.update(candidates, enabled: active, at: ProcessInfo.processInfo.systemUptime) {
            Self.knownMeetingBundleMap[$0] != nil
        }
        if change.ended != nil || change.present != nil {
            DispatchQueue.main.async { [weak self] in
                if let id = change.ended { self?.onCallEnded?(id) }
                if let call = change.present { self?.onCallDetected?(call) }
            }
        }
        guard active else { return }
        // The default input can remain active when one application replaces another.
        // Track the original PID + bundle continuously, including while a prompt is visible.
        let work = DispatchWorkItem { [weak self] in self?.evaluateMicActivity() }
        activePollWorkItem = work
        queue.asyncAfter(deadline: .now() + (candidates.isEmpty ? 1.5 : 0.5), execute: work)
    }

    /// Some HAL devices stop submitting buffers while no application is playing.
    /// Query only the running-output flag, never process names or audio content.
    func checkPlaybackActivity(_ completion: @escaping @MainActor (Bool?) -> Void) {
        queue.async { [weak self] in
            guard self?.isMonitoring == true else { return }
            let active = Self.otherPlaybackActive()
            DispatchQueue.main.async { completion(active) }
        }
    }

    private static func otherPlaybackActive() -> Bool? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let hardware = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(hardware, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(hardware, &address, 0, nil, &size, &ids) == noErr else { return nil }
        for id in ids {
            var active: UInt32 = 0
            var bytes = UInt32(MemoryLayout<UInt32>.size)
            address.mSelector = kAudioProcessPropertyIsRunningOutput
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &active) == noErr, active != 0 else { continue }
            var pid: pid_t = 0
            bytes = UInt32(MemoryLayout<pid_t>.size)
            address.mSelector = kAudioProcessPropertyPID
            if AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &pid) == noErr, pid != getpid() { return true }
        }
        return false
    }

    /// Inspects `kAudioHardwarePropertyProcessObjectList` to find which processes are actively capturing audio input.
    /// Input methods (such as 豆包输入法 `com.bytedance.inputmethod.doubaoime`), dictation, and system daemons are strictly excluded.
    private static func activeCandidateInputProcesses() -> [(pid: pid_t, bundleID: String, displayName: String?)] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var processIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &processIDs) == noErr else {
            return []
        }

        let ownPID = getpid()
        var validCandidates: [(pid: pid_t, bundleID: String, displayName: String?)] = []

        for objID in processIDs {
            var isRunningIn: UInt32 = 0
            var rSz = UInt32(MemoryLayout<UInt32>.size)
            var riAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(objID, &riAddr, 0, nil, &rSz, &isRunningIn) == noErr,
                  isRunningIn != 0 else {
                continue
            }

            var pid: pid_t = -1
            var pSz = UInt32(MemoryLayout<pid_t>.size)
            var pAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectGetPropertyData(objID, &pAddr, 0, nil, &pSz, &pid)
            if pid <= 0 || pid == ownPID { continue }

            var bRef: Unmanaged<CFString>?
            var bSz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var rawBundleID = ""
            if AudioObjectGetPropertyData(objID, &bAddr, 0, nil, &bSz, &bRef) == noErr,
               let cfStr = bRef?.takeRetainedValue() {
                rawBundleID = cfStr as String
            }

            let runningApp = pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil
            let bundlePath = runningApp?.bundleURL?.path ?? ""
            let execPath = runningApp?.executableURL?.path ?? ""
            let effectiveBundle = normalizeParentBundleID(rawBundleID.isEmpty ? (runningApp?.bundleIdentifier ?? "") : rawBundleID)
            let lowerBundle = effectiveBundle.lowercased()
            let lowerRaw = rawBundleID.lowercased()

            // Hard-exclude IMEs (including DoubaoIme), voice dictation tools, and system speech daemons
            if bundlePath.contains("/Input Methods/") || execPath.contains("/Input Methods/") {
                continue
            }
            if excludedInputBundleTokens.contains(where: { lowerRaw.contains($0) || lowerBundle.contains($0) }) {
                continue
            }
            if excludedSystemBundlePrefixes.contains(where: { lowerRaw.hasPrefix($0) || lowerBundle.hasPrefix($0) }) {
                continue
            }
            if lowerBundle.isEmpty && lowerRaw.isEmpty {
                continue
            }

            let friendlyName = knownMeetingBundleMap[lowerBundle]
                ?? knownMeetingBundleMap[lowerRaw]
                ?? runningApp?.localizedName
            validCandidates.append((pid: pid, bundleID: lowerBundle, displayName: friendlyName))
        }

        return validCandidates
    }

    private static func normalizeParentBundleID(_ bundleID: String) -> String {
        let markers = [".helper", ".Helper", ".WebContent", ".GPU", ".Networking", ".renderer", ".Renderer"]
        for marker in markers {
            if let range = bundleID.range(of: marker) {
                return String(bundleID[..<range.lowerBound])
            }
        }
        return bundleID
    }

    // MARK: - Core Audio Property Readers

    /// Finds the built-in microphone `AudioDeviceID` so Bluetooth headphones can stay in 48kHz Stereo A2DP.
    static func findBuiltInInputDeviceID() -> AudioDeviceID? {
        var propAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &size) == noErr,
              size > 0 else {
            return nil
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &size, &devices) == noErr else {
            return nil
        }

        for dev in devices {
            var trAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var transport: UInt32 = 0
            var trSz = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(dev, &trAddr, 0, nil, &trSz, &transport) == noErr,
                  transport == kAudioDeviceTransportTypeBuiltIn else {
                continue
            }

            var inStrAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var inSz: UInt32 = 0
            if AudioObjectGetPropertyDataSize(dev, &inStrAddr, 0, nil, &inSz) == noErr, inSz > 0 {
                return dev
            }
        }
        return nil
    }

    private func inputID(for uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var qualifier = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var bytes = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &qualifier) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), pointer, &bytes, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private func buildRouteInfo(microphoneUID: String? = nil) -> AudioRouteInfo {
        let rawInID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let outID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
        let rawInKind = readDeviceKind(deviceID: rawInID, isInput: true)

        let preferBuiltInMic = flagsLock.withLock { $0.preferBuiltInMicForBluetooth }
        let effectiveInID: AudioDeviceID
        if let microphoneUID, let id = inputID(for: microphoneUID) {
            effectiveInID = id
        } else if preferBuiltInMic,
           rawInKind == .bluetoothHeadset,
           let builtInID = Self.findBuiltInInputDeviceID() {
            effectiveInID = builtInID
        } else {
            effectiveInID = rawInID
        }

        let inName = readDeviceName(deviceID: effectiveInID) ?? "未检测到输入设备"
        let outName = readDeviceName(deviceID: outID) ?? "未检测到输出设备"

        let inKind = readDeviceKind(deviceID: effectiveInID, isInput: true)
        let outKind = readDeviceKind(deviceID: outID, isInput: false)

        let inRate = readSampleRate(deviceID: effectiveInID)
        let outRate = readSampleRate(deviceID: outID)

        let inCh = readChannelCount(deviceID: effectiveInID, scope: kAudioObjectPropertyScopeInput)
        let outCh = readChannelCount(deviceID: outID, scope: kAudioObjectPropertyScopeOutput)

        return AudioRouteInfo(
            inputDeviceID: effectiveInID,
            outputDeviceID: outID,
            inputName: inName,
            outputName: outName,
            inputKind: inKind,
            outputKind: outKind,
            inputSampleRate: inRate,
            outputSampleRate: outRate,
            inputChannelCount: inCh,
            outputChannelCount: outCh
        )
    }

    private func readDefaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    private func readDeviceName(deviceID: AudioDeviceID) -> String? {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var nameRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &nameRef)
        guard status == noErr, let cfStr = nameRef?.takeRetainedValue() else { return nil }
        return cfStr as String
    }

    private func readDeviceKind(deviceID: AudioDeviceID, isInput: Bool) -> AudioDeviceKind {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else {
            return isInput ? .builtInMic : .builtInSpeaker
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        guard status == noErr else { return .externalOther }

        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetoothHeadset
        case kAudioDeviceTransportTypeUSB:
            return .usbAudio
        case kAudioDeviceTransportTypeAirPlay:
            return .airPlay
        case kAudioDeviceTransportTypeBuiltIn:
            return isInput ? .builtInMic : .builtInSpeaker
        default:
            return .externalOther
        }
    }

    private func readSampleRate(deviceID: AudioDeviceID) -> Double {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return 0 }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        return status == noErr ? rate : 0
    }

    private func readChannelCount(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> UInt32 {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return 0 }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &asbd)
        return status == noErr ? asbd.mChannelsPerFrame : 0
    }

    private func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }
}
