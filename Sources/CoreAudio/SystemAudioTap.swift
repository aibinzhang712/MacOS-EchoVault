import AudioToolbox
import AVFoundation
import CoreAudio
import Darwin
import Foundation
import OSLog
import os

/// Authorization state for macOS System Audio Recording (`kTCCServiceAudioCapture`).
enum AudioCapturePermissionStatus: Equatable {
    case unknown
    case authorized
    case denied
}

/// Checks and requests macOS System Audio Capture permission using TCC preflight SPI when available.
enum SystemAudioPermissionHelper {
    private static let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "SystemAudioPermission")

    private typealias PreflightFunc = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFunc = @convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void

    private static let tccHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    }()

    private static let preflightFn: PreflightFunc? = {
        guard let handle = tccHandle,
              let sym = dlsym(handle, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(sym, to: PreflightFunc.self)
    }()

    private static let requestFn: RequestFunc? = {
        guard let handle = tccHandle,
              let sym = dlsym(handle, "TCCAccessRequest") else { return nil }
        return unsafeBitCast(sym, to: RequestFunc.self)
    }()

    static func currentStatus(usePrivateAPI: Bool = true) -> AudioCapturePermissionStatus {
        guard usePrivateAPI, let preflightFn else { return .unknown }
        let code = preflightFn("kTCCServiceAudioCapture" as CFString, nil)
        switch code {
        case 0:
            return .authorized
        case 1:
            return .denied
        default:
            return .unknown
        }
    }

    static func requestIfNeeded(usePrivateAPI: Bool = true, completion: @escaping (AudioCapturePermissionStatus) -> Void) {
        guard usePrivateAPI else { completion(.unknown); return }
        let current = currentStatus(usePrivateAPI: usePrivateAPI)
        if current == .authorized {
            completion(.authorized)
            return
        }
        guard let requestFn else {
            logger.debug("TCCAccessRequest SPI unavailable; deferring prompt to Core Audio tap creation.")
            completion(current)
            return
        }
        requestFn("kTCCServiceAudioCapture" as CFString, nil) { granted in
            completion(granted ? .authorized : .denied)
        }
    }
}

enum SystemAudioTapError: LocalizedError {
    case tapCreationFailed(OSStatus)
    case tapFormatUnavailable(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)
    case unsupportedFormat

    var errorDescription: String? {
        switch self {
        case .tapCreationFailed(let status):
            return "创建系统音频 Process Tap 失败 (OSStatus: \(status))，请确认已授予“系统音频录制”权限。"
        case .tapFormatUnavailable(let status):
            return "无法读取系统音频 Tap 流格式 (OSStatus: \(status))。"
        case .aggregateCreationFailed(let status):
            return "创建私有聚合音频设备失败 (OSStatus: \(status))。"
        case .ioProcCreationFailed(let status):
            return "绑定音频 IOProc 回调失败 (OSStatus: \(status))。"
        case .unsupportedFormat:
            return "无法将系统音频格式转换为 48 kHz。"
        case .deviceStartFailed(let status):
            return "启动系统音频 Tap 设备失败 (OSStatus: \(status))。"
        }
    }
}

/// Captures global macOS system output audio via Core Audio Process Tap (macOS 14.2+),
/// preserving true Left and Right stereo channels (and duplicating mono sources into both channels),
/// resamples to 48000 Hz Float32 if needed, and publishes synchronized stereo frames.
final class SystemAudioTap: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "SystemAudioTap")
    private let ring: RingBuffer
    private let targetSampleRate: Double = 48_000.0
    private let maxScratchFrames: Int = 16_384

    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    // Capture-side state stays valid until the last callback has left this gate.
    private let activeGeneration = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var generation: UInt64 = 0

    private let scratchLeftPtr: UnsafeMutablePointer<Float>
    private let scratchRightPtr: UnsafeMutablePointer<Float>
    private var tapSampleRate: Double = 48_000.0
    private var tapChannelCount: Int = 2
    private var tapIsFloat: Bool = true
    private var tapIsInterleaved: Bool = true
    private var tapBitsPerChannel: UInt32 = 32

    private var converter: AVAudioConverter?
    private var hasConvertedInput = false
    private var converterInputBuffer: AVAudioPCMBuffer?
    private var converterOutputBuffer: AVAudioPCMBuffer?

    init(stereoRingBuffer: RingBuffer) {
        self.ring = stereoRingBuffer
        self.scratchLeftPtr = UnsafeMutablePointer<Float>.allocate(capacity: maxScratchFrames)
        self.scratchLeftPtr.initialize(repeating: 0.0, count: maxScratchFrames)
        self.scratchRightPtr = UnsafeMutablePointer<Float>.allocate(capacity: maxScratchFrames)
        self.scratchRightPtr.initialize(repeating: 0.0, count: maxScratchFrames)
    }

    deinit {
        stop()
        scratchLeftPtr.deinitialize(count: maxScratchFrames)
        scratchLeftPtr.deallocate()
        scratchRightPtr.deinitialize(count: maxScratchFrames)
        scratchRightPtr.deallocate()
    }

    func start() throws {
        stop()

        let excludedProcesses = Self.translateCurrentProcessObjectID()
        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        tapDescription.uuid = UUID()
        tapDescription.name = "EchoVault System Audio Tap"
        tapDescription.isPrivate = true
        tapDescription.isExclusive = true
        tapDescription.muteBehavior = CATapMuteBehavior.unmuted

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
            throw SystemAudioTapError.tapCreationFailed(tapStatus)
        }
        self.tapID = createdTapID

        do {
            try configureFormatAndConverter(from: Self.readTapStreamFormat(tapID: createdTapID))
        } catch {
            stop()
            throw error
        }

        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "EchoVault-PrivateTapAggregate",
            kAudioAggregateDeviceUIDKey: "com.aibinzhang.EchoVault.agg.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var createdAggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &createdAggregateID)
        guard aggStatus == noErr, createdAggregateID != AudioObjectID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(createdTapID)
            self.tapID = AudioObjectID(kAudioObjectUnknown)
            throw SystemAudioTapError.aggregateCreationFailed(aggStatus)
        }
        self.aggregateDeviceID = createdAggregateID

        generation &+= 1
        let token = generation
        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProcID, createdAggregateID, nil) {
            [weak self] _, inInputData, inputTime, _, _ in
            self?.receive(inInputData, hostTime: inputTime.pointee.mHostTime, token: token)
        }

        guard ioStatus == noErr, let createdIOProcID else {
            cleanupKernelObjects()
            throw SystemAudioTapError.ioProcCreationFailed(ioStatus)
        }
        self.ioProcID = createdIOProcID

        activeGeneration.withLock { $0 = token }
        let startStatus = AudioDeviceStart(createdAggregateID, createdIOProcID)
        guard startStatus == noErr else {
            stop()
            throw SystemAudioTapError.deviceStartFailed(startStatus)
        }

        logger.info("SystemAudioTap started at \(self.tapSampleRate, privacy: .public) Hz, \(self.tapChannelCount, privacy: .public) ch")
    }

    func stop() {
        activeGeneration.withLock { $0 = 0 }
        cleanupKernelObjects()
        // The callback gate is closed. Preserve the final delayed samples on
        // both ordinary stops and hardware-rate changes before releasing SRC.
        drainConverter()
        hasConvertedInput = false
        converter = nil
        converterInputBuffer = nil
        converterOutputBuffer = nil
    }

    private func drainConverter() {
        guard hasConvertedInput, let converter, let output = converterOutputBuffer,
              let data = output.floatChannelData else { return }
        for _ in 0..<4 {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                state.pointee = .endOfStream
                return nil
            }
            guard status != .error, error == nil else { ring.noteCallback(failed: true); return }
            if output.frameLength > 0 {
                ring.write(data[0], right: data[1], count: Int(output.frameLength))
            }
            if status == .endOfStream || output.frameLength == 0 { return }
        }
        ring.noteCallback(failed: true)
    }

    private func cleanupKernelObjects() {
        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            if let procID = ioProcID {
                _ = AudioDeviceStop(aggregateDeviceID, procID)
                _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
                ioProcID = nil
            }
            let aggErr = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            if aggErr != noErr {
                logger.warning("AudioHardwareDestroyAggregateDevice returned \(aggErr, privacy: .public)")
            }
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID != AudioObjectID(kAudioObjectUnknown) {
            let tapErr = AudioHardwareDestroyProcessTap(tapID)
            if tapErr != noErr {
                logger.warning("AudioHardwareDestroyProcessTap returned \(tapErr, privacy: .public)")
            }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func configureFormatAndConverter(from asbd: AudioStreamBasicDescription) throws {
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate.isFinite,
              (8_000...384_000).contains(asbd.mSampleRate), asbd.mChannelsPerFrame > 0 else {
            throw SystemAudioTapError.unsupportedFormat
        }
        tapSampleRate = asbd.mSampleRate
        tapChannelCount = Int(asbd.mChannelsPerFrame)
        tapIsFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        tapIsInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        tapBitsPerChannel = asbd.mBitsPerChannel
        let bytes = Int(tapBitsPerChannel / 8) * (tapIsInterleaved ? tapChannelCount : 1)
        guard (tapIsFloat ? tapBitsPerChannel == 32 : (tapBitsPerChannel == 16 || tapBitsPerChannel == 32)),
              tapIsFloat || asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              Int(asbd.mBytesPerFrame) == bytes, asbd.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else {
            throw SystemAudioTapError.unsupportedFormat
        }
        guard abs(tapSampleRate - targetSampleRate) > 1 else { return }
        let outputCapacity = AVAudioFrameCount(ceil(Double(maxScratchFrames) * targetSampleRate / tapSampleRate) + 512)
        guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: tapSampleRate, channels: 2, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate, channels: 2, interleaved: false),
              let resampler = AVAudioConverter(from: input, to: output),
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(maxScratchFrames)),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: outputCapacity) else {
            throw SystemAudioTapError.unsupportedFormat
        }
        converter = resampler
        converterInputBuffer = inputBuffer
        converterOutputBuffer = outputBuffer
    }

    private func receive(_ inputData: UnsafePointer<AudioBufferList>?, hostTime: UInt64, token: UInt64) {
        activeGeneration.withLockUnchecked { active in
            guard active != 0 && active == token else { return }
            handleIOInput(inputData, hostTime: hostTime)
        }
    }

    private func handleIOInput(_ inputData: UnsafePointer<AudioBufferList>?, hostTime: UInt64) {
        guard let inputData else { ring.noteCallback(); return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let first = buffers.first, first.mDataByteSize > 0 else {
            ring.noteCallback(failed: buffers.contains { $0.mDataByteSize > 0 })
            return
        }
        // The aggregate may expose a packed list even for a planar tap. Validate
        // the actual layout before touching pointers or duplicating a mono input.
        let planar = buffers.count > 1
        let channels = planar ? 1 : tapChannelCount
        let stride = Int(tapBitsPerChannel / 8) * channels
        guard first.mData != nil, Int(first.mNumberChannels) == channels,
              Int(first.mDataByteSize) % stride == 0,
              !planar || (buffers.count == tapChannelCount && buffers.allSatisfy({
                  $0.mNumberChannels == 1 && $0.mData != nil && $0.mDataByteSize == first.mDataByteSize
              })) else {
            ring.noteCallback(failed: true)
            return
        }
        let total = Int(first.mDataByteSize) / stride
        let now = CaptureClock.now
        let pts = AVAudioTime.seconds(forHostTime: hostTime)
        let start = abs(pts - now) < 2 ? pts : now - Double(total) / tapSampleRate
        var offset = 0
        while offset < total {
            let count = min(maxScratchFrames, total - offset)
            let frames = extractStereoFloat32(bufferList: buffers, byteOffset: offset * stride, frames: count)
            guard frames > 0 else { ring.noteCallback(failed: true); return }
            publishScratch(frames, at: start + Double(offset) / tapSampleRate)
            offset += frames
        }
    }

    private func publishScratch(_ frames: Int, at start: TimeInterval) {
        guard let converter else {
            ring.write(scratchLeftPtr, right: scratchRightPtr, count: frames, at: start)
            return
        }
        guard let input = converterInputBuffer, let output = converterOutputBuffer,
              let dst = input.floatChannelData, let src = output.floatChannelData else {
            ring.noteCallback(failed: true)
            return
        }
        input.frameLength = AVAudioFrameCount(frames)
        dst[0].update(from: scratchLeftPtr, count: frames)
        dst[1].update(from: scratchRightPtr, count: frames)
        output.frameLength = 0
        var provided = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, error == nil else { ring.noteCallback(failed: true); return }
        if provided { hasConvertedInput = true }
        guard output.frameLength > 0 else { ring.noteCallback(); return }
        ring.write(src[0], right: src[1], count: Int(output.frameLength), at: start)
    }

    private func extractStereoFloat32(bufferList: UnsafeMutableAudioBufferListPointer,
                                     byteOffset: Int, frames: Int) -> Int {
        guard let buf0 = bufferList.first, let raw0 = buf0.mData?.advanced(by: byteOffset) else { return 0 }
        if bufferList.count >= 2 {
            guard let raw1 = bufferList[1].mData?.advanced(by: byteOffset) else { return 0 }
            if tapIsFloat && tapBitsPerChannel == 32 {
                scratchLeftPtr.update(from: raw0.assumingMemoryBound(to: Float.self), count: frames)
                scratchRightPtr.update(from: raw1.assumingMemoryBound(to: Float.self), count: frames)
                return frames
            } else if !tapIsFloat && tapBitsPerChannel == 16 {
                let p0 = raw0.assumingMemoryBound(to: Int16.self)
                let p1 = raw1.assumingMemoryBound(to: Int16.self)
                let scale: Float = 1.0 / 32768.0
                for i in 0..<frames {
                    scratchLeftPtr[i] = Float(p0[i]) * scale
                    scratchRightPtr[i] = Float(p1[i]) * scale
                }
                return frames
            }
            if !tapIsFloat && tapBitsPerChannel == 32 {
                let p0 = raw0.assumingMemoryBound(to: Int32.self)
                let p1 = raw1.assumingMemoryBound(to: Int32.self)
                let scale: Float = 1.0 / 2_147_483_648.0
                for i in 0..<frames {
                    scratchLeftPtr[i] = Float(p0[i]) * scale
                    scratchRightPtr[i] = Float(p1[i]) * scale
                }
                return frames
            }
        } else {
            let channels = max(1, Int(buf0.mNumberChannels))
            if tapIsFloat && tapBitsPerChannel == 32 {
                let ptr = raw0.assumingMemoryBound(to: Float.self)
                if channels == 1 {
                    scratchLeftPtr.update(from: ptr, count: frames)
                    scratchRightPtr.update(from: ptr, count: frames)
                } else {
                    for i in 0..<frames {
                        let base = i * channels
                        scratchLeftPtr[i] = ptr[base]
                        scratchRightPtr[i] = ptr[base + 1]
                    }
                }
                return frames
            } else if !tapIsFloat && tapBitsPerChannel == 16 {
                let ptr = raw0.assumingMemoryBound(to: Int16.self)
                let scale: Float = 1.0 / 32768.0
                if channels == 1 {
                    for i in 0..<frames {
                        let v = Float(ptr[i]) * scale
                        scratchLeftPtr[i] = v
                        scratchRightPtr[i] = v
                    }
                } else {
                    for i in 0..<frames {
                        let base = i * channels
                        scratchLeftPtr[i] = Float(ptr[base]) * scale
                        scratchRightPtr[i] = Float(ptr[base + 1]) * scale
                    }
                }
                return frames
            } else if !tapIsFloat && tapBitsPerChannel == 32 {
                let ptr = raw0.assumingMemoryBound(to: Int32.self)
                let scale: Float = 1.0 / Float(Int32.max)
                if channels == 1 {
                    for i in 0..<frames {
                        let v = Float(ptr[i]) * scale
                        scratchLeftPtr[i] = v
                        scratchRightPtr[i] = v
                    }
                } else {
                    for i in 0..<frames {
                        let base = i * channels
                        scratchLeftPtr[i] = Float(ptr[base]) * scale
                        scratchRightPtr[i] = Float(ptr[base + 1]) * scale
                    }
                }
                return frames
            }
        }

        return 0
    }

    private static func translateCurrentProcessObjectID() -> [AudioObjectID] {
        var pid = getpid()
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var processObjectID = AudioObjectID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &dataSize,
            &processObjectID
        )
        if status == noErr && processObjectID != AudioObjectID(kAudioObjectUnknown) {
            return [processObjectID]
        }
        return []
    }

    private static func readTapStreamFormat(tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr else {
            throw SystemAudioTapError.tapFormatUnavailable(status)
        }
        return asbd
    }
}

#if OFFLINE_INPUT_FIXTURES
extension SystemAudioTap {
    /// Configure only the converter and callback generation. The tap and aggregate
    /// stay unallocated, including when stop() drains a synthetic resampler.
    func fixtureConfigure(_ format: AudioStreamBasicDescription) throws -> UInt64 {
        stop()
        try configureFormatAndConverter(from: format)
        generation &+= 1
        let token = generation
        activeGeneration.withLock { $0 = token }
        return token
    }

    func fixtureReceive(_ list: UnsafePointer<AudioBufferList>?, hostTime: UInt64, token: UInt64) {
        receive(list, hostTime: hostTime, token: token)
    }
}
#endif
