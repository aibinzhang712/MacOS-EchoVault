import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import OSLog
import os

enum MicCaptureError: LocalizedError {
    case noInputDeviceAvailable
    case cannotCreateCaptureInput(Error)
    case cannotAddAudioInput
    case cannotAddAudioOutput

    var errorDescription: String? {
        switch self {
        case .noInputDeviceAvailable:
            return "未检测到可用的麦克风输入设备。"
        case .cannotCreateCaptureInput(let error):
            return "无法打开麦克风输入设备：\(error.localizedDescription)"
        case .cannotAddAudioInput:
            return "无法将麦克风输入加入采集会话。"
        case .cannotAddAudioOutput:
            return "无法配置 48kHz 麦克风输出流。"
        }
    }
}

/// Captures microphone audio via an input-only `AVCaptureSession` + `AVCaptureAudioDataOutput`
/// matched to Core Audio's current default input device UID.
///
/// Using `AVCaptureSession` instead of `AVAudioEngine` completely decouples mic capture from
/// output device clock transitions (Bluetooth A2DP -> 16kHz HFP SCO) and concurrent VoIP
/// `VoiceProcessingIO` channel layout changes (WeChat / Feishu / Tencent Meeting).
final class MicCaptureEngine: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "MicCaptureEngine")
    private let ringBuffer: RingBuffer
    private let captureQueue = DispatchQueue(label: "com.aibinzhang.EchoVault.micCapture", qos: .userInteractive)

    private(set) var activeDeviceUID: String?
    private var session: AVCaptureSession?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var runtimeErrorObserver: NSObjectProtocol?

    private let stateLock = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
    private var _isRunning = false
    private var _totalFramesCaptured: Int64 = 0
    private var _lastFrameTimestamp: TimeInterval = 0

    private let captureQueueKey = DispatchSpecificKey<Bool>()
    private var activeOutputID: ObjectIdentifier?

    init(ringBuffer: RingBuffer) {
        self.ringBuffer = ringBuffer
        self.stateLock.initialize(to: os_unfair_lock_s())
        super.init()
        captureQueue.setSpecific(key: captureQueueKey, value: true)
    }

    deinit {
        stop()
        stateLock.deinitialize(count: 1)
        stateLock.deallocate()
    }

    var totalFramesCaptured: Int64 {
        os_unfair_lock_lock(stateLock)
        let val = _totalFramesCaptured
        os_unfair_lock_unlock(stateLock)
        return val
    }

    var secondsSinceLastFrame: TimeInterval {
        os_unfair_lock_lock(stateLock)
        let running = _isRunning
        let lastTs = _lastFrameTimestamp
        os_unfair_lock_unlock(stateLock)
        guard running, lastTs > 0 else { return 0 }
        return max(0, CaptureClock.now - lastTs)
    }

    var isCapturingFrames: Bool {
        totalFramesCaptured > 0
    }

    func start(preferBuiltInOverBluetooth: Bool = true) throws {
        stop()

        guard let micDevice = Self.resolveCaptureDevice(preferBuiltInOverBluetooth: preferBuiltInOverBluetooth) else {
            throw MicCaptureError.noInputDeviceAvailable
        }

        let newSession = AVCaptureSession()
        newSession.beginConfiguration()

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: micDevice)
        } catch {
            newSession.commitConfiguration()
            throw MicCaptureError.cannotCreateCaptureInput(error)
        }

        guard newSession.canAddInput(input) else {
            newSession.commitConfiguration()
            throw MicCaptureError.cannotAddAudioInput
        }
        newSession.addInput(input)

        let output = AVCaptureAudioDataOutput()
        // Request 48kHz mono Float32 PCM directly from CoreMedia/HAL so 16kHz HFP Bluetooth
        // and multi-channel VoiceProcessing mics are cleanly resampled & downmixed.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        output.setSampleBufferDelegate(self, queue: captureQueue)

        guard newSession.canAddOutput(output) else {
            newSession.commitConfiguration()
            throw MicCaptureError.cannotAddAudioOutput
        }
        newSession.addOutput(output)
        newSession.commitConfiguration()

        os_unfair_lock_lock(stateLock)
        _isRunning = true
        activeOutputID = ObjectIdentifier(output)
        _totalFramesCaptured = 0
        _lastFrameTimestamp = CaptureClock.now
        os_unfair_lock_unlock(stateLock)

        let outputID = ObjectIdentifier(output)
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: newSession,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            // Session mutation is serialized by the coordinator. A notification
            // can arrive on any queue, so it must never restart an old session here.
            os_unfair_lock_lock(self.stateLock)
            let current = self._isRunning && self.activeOutputID == outputID
            if current { self.ringBuffer.noteCallback(failed: true) }
            os_unfair_lock_unlock(self.stateLock)
            guard current else { return }
            let code = (notification.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.code ?? 0
            self.logger.warning("Mic runtime error: \(code, privacy: .public)")
        }

        newSession.startRunning()
        self.session = newSession
        activeDeviceUID = micDevice.uniqueID
        self.audioOutput = output
        logger.info("Microphone session started")
    }

    func stop() {
        // Stop scheduling new callbacks first. Allow the capture queue to
        // deliver samples that were already enqueued for this generation.
        if let observer = runtimeErrorObserver {
            NotificationCenter.default.removeObserver(observer)
            runtimeErrorObserver = nil
        }

        if let audioOutput {
            audioOutput.setSampleBufferDelegate(nil, queue: nil)
        }
        if let session {
            if session.isRunning {
                session.stopRunning()
            }
        }
        if audioOutput != nil, DispatchQueue.getSpecific(key: captureQueueKey) == nil {
            captureQueue.sync {}
        }
        os_unfair_lock_lock(stateLock)
        _isRunning = false
        activeOutputID = nil
        os_unfair_lock_unlock(stateLock)
        audioOutput = nil
        session = nil
        activeDeviceUID = nil
    }

    // MARK: - AVCaptureAudioDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        receive(sampleBuffer, from: ObjectIdentifier(output))
    }

    private func receive(_ sampleBuffer: CMSampleBuffer, from outputID: ObjectIdentifier) {
        os_unfair_lock_lock(stateLock)
        let active = _isRunning && activeOutputID == outputID
        os_unfair_lock_unlock(stateLock)
        guard active else { return }

        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { ringBuffer.noteCallback(); return }
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mFormatID == kAudioFormatLinearPCM,
              abs(format.mSampleRate - CaptureClock.sampleRate) < 1,
              format.mChannelsPerFrame == 1, format.mBitsPerChannel == 32,
              format.mBytesPerFrame == 4, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else {
            ringBuffer.noteCallback(failed: true)
            return
        }

        var block: CMBlockBuffer?
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil))
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: &list,
            bufferListSize: MemoryLayout<AudioBufferList>.size, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &block
        )
        guard status == noErr, list.mNumberBuffers == 1, list.mBuffers.mNumberChannels == 1,
              let data = list.mBuffers.mData, frames <= Int.max / MemoryLayout<Float>.stride,
              Int(list.mBuffers.mDataByteSize) >= frames * MemoryLayout<Float>.stride else {
            ringBuffer.noteCallback(failed: true)
            return
        }
        let now = CaptureClock.now
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let start = pts.isFinite && abs(pts - now) < 2 ? pts : now - Double(frames) / CaptureClock.sampleRate
        withExtendedLifetime(block) {
            _ = ringBuffer.write(data.assumingMemoryBound(to: Float.self), count: frames, at: start)
        }
        os_unfair_lock_lock(stateLock)
        _totalFramesCaptured += Int64(frames)
        _lastFrameTimestamp = now
        os_unfair_lock_unlock(stateLock)
    }

    // MARK: - Device Matching

    private static func resolveCaptureDevice(preferBuiltInOverBluetooth: Bool) -> AVCaptureDevice? {
        let defaultDevID = readCoreAudioDefaultInputDeviceID()
        var targetDeviceID = defaultDevID

        if preferBuiltInOverBluetooth,
           let defaultDevID,
           isBluetoothDevice(defaultDevID),
           let builtInID = AudioDeviceMonitor.findBuiltInInputDeviceID() {
            targetDeviceID = builtInID
        }

        if let devID = targetDeviceID,
           let uid = readDeviceUID(for: devID),
           !uid.isEmpty,
           let matched = findCaptureDevice(uid: uid) {
            return matched
        }

        if let fallbackID = defaultDevID,
           let uid = readDeviceUID(for: fallbackID),
           !uid.isEmpty,
           let matched = findCaptureDevice(uid: uid) {
            return matched
        }

        return AVCaptureDevice.default(for: .audio)
    }

    private static func findCaptureDevice(uid: String) -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        if let matched = discovery.devices.first(where: { $0.uniqueID == uid }) {
            return matched
        }
        return AVCaptureDevice(uniqueID: uid)
    }

    private static func readCoreAudioDefaultInputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID = AudioDeviceID(kAudioObjectUnknown)
        var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &sz, &devID) == noErr,
              devID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }
        return devID
    }

    private static func isBluetoothDevice(_ devID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var sz = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &sz, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func readDeviceUID(for devID: AudioDeviceID) -> String? {
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uidRef: Unmanaged<CFString>?
        var uSz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &uSz, &uidRef) == noErr,
              let cfStr = uidRef?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }
}

#if OFFLINE_INPUT_FIXTURES
extension MicCaptureEngine {
    /// Synthetic tokens provide identity only. No capture session or device is created.
    func fixtureActivate(_ source: NSObject) {
        os_unfair_lock_lock(stateLock)
        _isRunning = true
        activeOutputID = ObjectIdentifier(source)
        _totalFramesCaptured = 0
        _lastFrameTimestamp = CaptureClock.now
        os_unfair_lock_unlock(stateLock)
    }

    func fixtureReceive(_ sample: CMSampleBuffer, from source: NSObject) {
        receive(sample, from: ObjectIdentifier(source))
    }
}
#endif
