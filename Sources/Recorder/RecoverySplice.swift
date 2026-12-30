import AVFoundation
import Foundation

/// Runs only during recovery. The trusted host-frame origin fixes the timeline.
/// Acoustic matching confirms the proposed overlap before the join is accepted.
/// The caller owns both the source and the temporary output, including rollback.
enum RecoverySplice {
    private struct Fit {
        let lag: Int
        let mic: Double
        let system: Double
        let score: Double
        let windows: Int
    }

    private static func limit(_ sample: Float) -> Float {
        let a = abs(sample)
        if a <= 0.72 { return sample }
        return (sample < 0 ? -1 : 1) * (0.72 + 0.23 * tanhf((a - 0.72) / 0.23))
    }

    /// Phase-centred half-rate FIR. We have both sides of every interior sample,
    /// so there is no converter startup delay or separate tail to drain.
    private static let taps: [Float] = {
        let raw = (-32...32).map { k -> Double in
            let t = Double(k) * Double.pi
            let sinc = k == 0 ? 0.46 : sin(0.46 * t) / t
            let window = 0.42 + 0.5 * cos(t / 32) + 0.08 * cos(t / 16)
            return sinc * window
        }
        let sum = raw.reduce(0, +)
        return raw.map { Float($0 / sum) }
    }()

    private static func halve(_ input: [Float], phase: Int) -> [Float] {
        let count = (input.count - phase + 1) / 2
        var result = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let center = 2 * i + phase
            var value: Float = 0
            for j in taps.indices {
                let p = min(input.count - 1, max(0, center + j - 32))
                value += taps[j] * input[p]
            }
            result[i] = value
        }
        return result
    }

    private static func mix(_ tracks: [[Float]], spec: OutputSpec, phase: Int,
                            micGain: Float, systemGain: Float) -> [[Float]] {
        var left = [Float](repeating: 0, count: tracks[0].count)
        var right = left
        for i in left.indices {
            let mic = tracks[0][i] * micGain
            let l = tracks[1][i] * systemGain
            let r = tracks[2][i] * systemGain
            switch spec {
            case .naturalStereo:
                left[i] = limit(mic + l)
                right[i] = limit(mic + r)
            case .hdStereo:
                left[i] = min(0.95, max(-0.95, mic))
                right[i] = (l + r) * 0.5
            case .compactMono:
                left[i] = limit(mic * 0.75 + (l + r) * 0.375)
            }
        }
        return spec == .compactMono ? [halve(left, phase: phase)] : [left, right]
    }

    /// Fit the two source gains jointly. AGC may amplify the microphone while
    /// attenuating system playback, so one scalar for an entire mix is unsafe.
    /// A bounded fit also prevents a quiet overlap from amplifying a new speaker.
    private static func fit(_ audio: [[Float]], mic: [[Float]], system: [[Float]],
                            lag: Int, region: Range<Int>, window: Int) -> Fit {
        var mm = 0.0, ss = 0.0, ms = 0.0, my = 0.0, sy = 0.0
        for c in audio.indices {
            let a = audio[c], m = mic[c], s = system[c]
            for i in region {
                let x = Double(m[i]), z = Double(s[i]), y = Double(a[i + lag])
                mm += x * x
                ss += z * z
                ms += x * z
                my += x * y
                sy += z * y
            }
        }
        // A small ridge towards unity stabilizes the single-source case.
        let ridge = max(1e-9, (mm + ss) * 1e-6)
        mm += ridge
        ss += ridge
        my += ridge
        sy += ridge
        let det = mm * ss - ms * ms
        let g = min(45, max(0.65, (my * ss - sy * ms) / det))
        let h = min(1.35, max(0.55, (sy * mm - my * ms) / det))
        var sum = 0.0, active = 0
        for start in stride(from: region.lowerBound, to: region.upperBound, by: window) {
            let end = min(start + window, region.upperBound)
            if end - start < window / 2 { continue }
            var xy = 0.0, xx = 0.0, yy = 0.0
            for c in audio.indices {
                let a = audio[c], m = mic[c], s = system[c]
                var sx = 0.0, sy = 0.0
                for i in start..<end {
                    let x = Double(m[i]) * g + Double(s[i]) * h
                    let y = Double(a[i + lag])
                    sx += x
                    sy += y
                    xy += x * y
                    xx += x * x
                    yy += y * y
                }
                let n = Double(end - start)
                xy -= sx * sy / n
                xx -= sx * sx / n
                yy -= sy * sy / n
            }
            guard max(xx, yy) > Double(end - start) * 1e-8 else { continue }
            active += 1
            if xx > 0 && yy > 0 { sum += xy / sqrt(xx * yy) }
        }
        return Fit(lag: lag, mic: g, system: h, score: sum / Double(max(1, active)), windows: active)
    }

    private static func align(_ audio: [[Float]], tracks: [[Float]], spec: OutputSpec,
                              rate: Int, phase: Int) throws -> Fit {
        let mic = mix(tracks, spec: spec, phase: phase, micGain: 1, systemGain: 0)
        let system = mix(tracks, spec: spec, phase: phase, micGain: 0, systemGain: 1)
        let edge = rate / 100
        let end = audio[0].count - edge
        let window = rate / 25
        guard end - edge >= 2 * window else { throw RecoveryError.unreadable }
        // The packaged ADTS stream normally decodes at the original sample
        // origin. Only compensate a small residual phase error. Never match a
        // later period of a repeating tone to compensate for a missing packet.
        let radius = rate / 3000
        var zero: Fit?
        var best: Fit?
        for lag in -radius...radius {
            let candidate = fit(audio, mic: mic, system: system, lag: lag,
                                region: edge..<end, window: window)
            if lag == 0 { zero = candidate }
            if candidate.score > (best?.score ?? -1) { best = candidate }
        }
        guard let peak = best, let nominal = zero, peak.windows >= 2, peak.score >= 0.72 else {
            throw RecoveryError.unreadable
        }
        if nominal.windows >= 2 && nominal.score >= 0.72 && nominal.score >= peak.score - 0.025 {
            return nominal
        }
        guard abs(peak.lag) <= radius / 2, peak.score >= 0.82 else { throw RecoveryError.unreadable }
        return peak
    }

    static func render(primary: URL?, output: URL, spec: OutputSpec, offset48: Int64,
                       tracks: [[Float]]) throws -> Int64 {
        guard tracks.count == 3, !tracks[0].isEmpty, tracks[0].count <= 48_000 * 2,
              tracks.allSatisfy({ $0.count == tracks[0].count && $0.allSatisfy(\.isFinite) }),
              offset48 >= 0, offset48 <= Int64.max - Int64(tracks[0].count) - 2,
              offset48 == 0 || primary != nil,
              !FileManager.default.fileExists(atPath: output.path) else { throw RecoveryError.unreadable }
        let scale = spec == .compactMono ? 2 : 1
        let rate = 48_000 / scale
        let channels = scale == 2 ? 1 : 2
        let target48 = offset48 + Int64(tracks[0].count)
        // The first local sample on the even 48 kHz grid may be sample 1.
        let phase = Int(offset48 % Int64(scale))
        let base = (offset48 + Int64(phase)) / Int64(scale)
        let total = (target48 + Int64(scale - 1)) / Int64(scale)
        guard total > base else { throw RecoveryError.unreadable }

        let identity = try primary.map { try RecordingFileIdentity($0) }
        let source = try primary.map {
            try AVAudioFile(forReading: $0, commonFormat: .pcmFormatFloat32, interleaved: false)
        }
        let sourceLength = source?.length ?? 0
        if let source {
            guard source.fileFormat.sampleRate == Double(rate), Int(source.fileFormat.channelCount) == channels,
                  sourceLength < total, sourceLength > base || base == 0 else {
                throw RecoveryError.unreadable
            }
        }
        let bitrate = spec == .compactMono ? 64_000 : (spec == .hdStereo ? 96_000 : 128_000)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Double(rate),
                                     AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: bitrate]
        let dest = try AVAudioFile(forWriting: output, settings: settings, commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        defer { dest.close() }
        let block = 16_384
        guard let io = AVAudioPCMBuffer(pcmFormat: dest.processingFormat, frameCapacity: AVAudioFrameCount(block)),
              let pcm = io.floatChannelData else { throw RecoveryError.unreadable }

        // Decode sequentially. Seeking to an arbitrary AAC packet can shift the
        // overlap by a decoder's preroll. Keep only the overlap in memory.
        var suffix = Array(repeating: [Float](), count: channels)
        if let source, offset48 > 0 {
            var position: Int64 = 0
            while position < sourceLength {
                let boundary = position < base ? base : sourceLength
                let count = Int(min(Int64(block), boundary - position))
                try source.read(into: io, frameCount: AVAudioFrameCount(count))
                let n = Int(io.frameLength)
                guard n > 0 && n <= count else { throw RecoveryError.unreadable }
                if position < base {
                    try dest.write(from: io)
                } else {
                    for c in 0..<channels {
                        suffix[c].append(contentsOf: UnsafeBufferPointer(start: pcm[c], count: n))
                    }
                }
                position += Int64(n)
            }
        }

        let gain: Fit
        if offset48 == 0 {
            gain = Fit(lag: 0, mic: 1, system: 1, score: 1, windows: 0)
        } else {
            gain = try align(suffix, tracks: tracks, spec: spec, rate: rate, phase: phase)
        }
        let tail = mix(tracks, spec: spec, phase: phase, micGain: Float(gain.mic), systemGain: Float(gain.system))
        let overlap = suffix[0].count
        guard Int64(tail[0].count) == total - base else { throw RecoveryError.unreadable }
        let fade = rate / 100
        let fadeEnd = max(0, overlap - min(1024, overlap / 5))
        let fadeStart = max(0, fadeEnd - fade)
        var cursor = 0
        while cursor < tail[0].count {
            let n = min(block, tail[0].count - cursor)
            io.frameLength = AVAudioFrameCount(n)
            for c in 0..<channels {
                for j in 0..<n {
                    let i = cursor + j
                    if i < fadeStart {
                        pcm[c][j] = suffix[c][i]
                    } else if i < fadeEnd {
                        // Reconcile sub-millisecond phase differences only
                        // within the fade. The final timeline stays exact.
                        let t = Double(i - fadeStart) / Double(fadeEnd - fadeStart)
                        let weight = 0.5 - 0.5 * cos(.pi * t)
                        let index = Double(i) - Double(gain.lag) * (1 - weight)
                        let p = Int(index.rounded(.down))
                        guard p >= 0 && p + 1 < tail[c].count else { throw RecoveryError.unreadable }
                        let value = tail[c][p] + Float(index - Double(p)) * (tail[c][p + 1] - tail[c][p])
                        pcm[c][j] = suffix[c][i] * Float(1 - weight) + value * Float(weight)
                    } else {
                        pcm[c][j] = tail[c][i]
                    }
                }
            }
            try dest.write(from: io)
            cursor += n
        }
        if let primary, let identity, !identity.matches(primary) { throw RecoveryError.fileChanged }
        return target48
    }
}
