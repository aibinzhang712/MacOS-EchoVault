import Accelerate
import Foundation

/// Zero-allocation, echo-aware broadcast Voice AGC and stereo loudness balancer running on `writerQueue` (48kHz Float32).
final class VoiceLevelBalancer: @unchecked Sendable {
    private var hpfPrevIn: Float = 0
    private var hpfPrevOut: Float = 0
    private let hpfAlpha: Float = 0.9896 // ~80 Hz at 48kHz

    private var currentGain: Float = 10.0
    private var speechEnvRMS: Float = 0.0025
    private var noiseFloor: Float = 0.00025
    private var holdFramesRemaining: Int = 0

    private let holdDurationFrames: Int = 48_000 * 6 / 10 // 600ms speech hold across inter-word pauses
    private let targetRMS: Float = 0.068 // ~ -23.3 dBFS
    private let minGain: Float = 1.5
    private let maxGain: Float = 45.0
    private let systemHeadroomScale: Float = 0.82 // ~ -1.7 dB headroom pad on hot VoIP playback

    init() {}

    func reset() {
        hpfPrevIn = 0
        hpfPrevOut = 0
        currentGain = 10.0
        speechEnvRMS = 0.0025
        noiseFloor = 0.00025
        holdFramesRemaining = 0
    }

    /// Processes `frameCount` aligned 48kHz Float32 samples in place for `mic`, `systemLeft`, and `systemRight`.
    /// Returns the post-balance `(micRMS, systemRMS)` for UI level metering.
    @discardableResult
    func processInPlace(
        mic: UnsafeMutablePointer<Float>,
        systemLeft: UnsafeMutablePointer<Float>,
        systemRight: UnsafeMutablePointer<Float>,
        frameCount: Int,
        isUsingBuiltInSpeaker: Bool
    ) -> (micRMS: Float, systemRMS: Float) {
        guard frameCount > 0 else { return (0, 0) }

        // 1. Apply 80 Hz HPF to mic samples before RMS measurement
        for i in 0..<frameCount {
            let x = mic[i]
            let y = hpfAlpha * (hpfPrevOut + x - hpfPrevIn)
            hpfPrevIn = x
            hpfPrevOut = y
            mic[i] = y
        }

        var rawMicRMS: Float = 0
        var rawSysLRMS: Float = 0
        var rawSysRRMS: Float = 0
        vDSP_rmsqv(mic, 1, &rawMicRMS, vDSP_Length(frameCount))
        vDSP_rmsqv(systemLeft, 1, &rawSysLRMS, vDSP_Length(frameCount))
        vDSP_rmsqv(systemRight, 1, &rawSysRRMS, vDSP_Length(frameCount))
        let rawSysRMS = sqrtf((rawSysLRMS * rawSysLRMS + rawSysRRMS * rawSysRRMS) * 0.5)

        // 2. Track ambient room noise floor during quiet non-playback segments
        if rawSysRMS < 0.003 && rawMicRMS < noiseFloor * 1.6 {
            noiseFloor = noiseFloor * 0.94 + max(0.00012, rawMicRMS) * 0.06
        }

        let isSpeakerBleed = isUsingBuiltInSpeaker && (rawSysRMS > 0.012) && (rawMicRMS < rawSysRMS * 0.075)
        let isVoicedChunk = !isSpeakerBleed && (rawMicRMS > max(0.00050, noiseFloor * 2.2))

        let desiredGain: Float
        if isSpeakerBleed {
            desiredGain = 1.8
            holdFramesRemaining = 0
        } else if isVoicedChunk {
            speechEnvRMS = speechEnvRMS * 0.65 + rawMicRMS * 0.35
            desiredGain = min(maxGain, max(minGain, targetRMS / max(speechEnvRMS, 0.0008)))
            holdFramesRemaining = holdDurationFrames
        } else if holdFramesRemaining > 0 {
            holdFramesRemaining = max(0, holdFramesRemaining - frameCount)
            desiredGain = currentGain
        } else {
            desiredGain = max(6.0, currentGain * 0.90)
        }

        let startGain = currentGain
        let smoothing: Float = isSpeakerBleed ? 0.65 : (desiredGain < currentGain ? 0.40 : 0.32)
        let endGain = currentGain + (desiredGain - currentGain) * smoothing
        currentGain = endGain

        // 3. Apply per-sample linear gain ramp + soft-knee tanh limiter on mic, and gentle headroom pad on stereo system audio
        let count = vDSP_Length(frameCount)
        var gain = startGain
        var slope = (endGain - startGain) / Float(frameCount)
        vDSP_vrampmul(mic, 1, &gain, &slope, mic, 1, count)
        var scale = systemHeadroomScale
        vDSP_vsmul(systemLeft, 1, &scale, systemLeft, 1, count)
        vDSP_vsmul(systemRight, 1, &scale, systemRight, 1, count)
        var peak: Float = 0
        vDSP_maxmgv(mic, 1, &peak, count)
        if peak > 0.60 {
            for i in 0..<frameCount where abs(mic[i]) > 0.60 {
                let sign: Float = mic[i] >= 0 ? 1.0 : -1.0
                mic[i] = sign * (0.60 + 0.30 * tanhf((abs(mic[i]) - 0.60) / 0.30))
            }
        }

        var balancedMicRMS: Float = 0
        vDSP_rmsqv(mic, 1, &balancedMicRMS, vDSP_Length(frameCount))
        // Both channels received the same constant gain.
        let balancedSysRMS = rawSysRMS * systemHeadroomScale
        return (balancedMicRMS, balancedSysRMS)
    }
}
