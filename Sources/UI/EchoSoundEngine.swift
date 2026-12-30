import AVFoundation
import Foundation

/// Synthesizes Codex-inspired harmonic interaction chimes in memory as 48kHz stereo 16-bit PCM WAV data.
/// - Start (`playStart`): grounded C-major fourth lift (`G4 -> C5`)
/// - Complete/Stop (`playStop`): sparkling Codex-style octave bell chime (`C5 -> C6` with 2.65x crystal partial & stereo shimmer)
/// - Error (`playError`): soft muted low double-pulse (`F4 -> D4`)
@MainActor
final class EchoSoundEngine: NSObject, AVAudioPlayerDelegate {
    static let shared = EchoSoundEngine()

    private static let sampleRate: Double = 48_000.0
    private var activePlayers: [AVAudioPlayer] = []

    /// Grounded C-major fourth lift (`G4 -> C5`), pairing naturally with the `C5 -> C6` completion chime.
    private lazy var startChimeData: Data = Self.synthesizeSequence(
        notes: [
            .init(
                frequency: 392.00, // G4
                startTime: 0.0,
                attackTime: 0.003,
                decayTau: 0.046,
                gain: 0.78,
                rightDetuneHz: 0.0,
                rightDelay: 0.0,
                bellPartialRatio: 2.0,
                bellPartialGain: 0.05,
                bellDecayTau: 0.030,
                subOctaveGain: 0.0,
                glassUpperPartials: false
            ),
            .init(
                frequency: 523.25, // C5
                startTime: 0.072,
                attackTime: 0.007,
                decayTau: 0.084,
                gain: 1.00,
                rightDetuneHz: 1.1,
                rightDelay: 0.0005,
                bellPartialRatio: 2.65,
                bellPartialGain: 0.06,
                bellDecayTau: 0.040,
                subOctaveGain: 0.05,
                glassUpperPartials: false
            )
        ],
        totalDuration: 0.42,
        masterPeak: 0.21
    )

    /// Codex-inspired sparkling octave completion chime (`C5 -> C6` with crystalline 2.65x bell partial & micro-detuned stereo bloom).
    private lazy var stopChimeData: Data = Self.synthesizeSequence(
        notes: [
            .init(
                frequency: 523.25, // C5
                startTime: 0.0,
                attackTime: 0.0025,
                decayTau: 0.044,
                gain: 0.72,
                rightDetuneHz: 0.0,
                rightDelay: 0.0,
                bellPartialRatio: 0.0,
                bellPartialGain: 0.0,
                bellDecayTau: 0.030,
                subOctaveGain: 0.0,
                glassUpperPartials: true
            ),
            .init(
                frequency: 1046.50, // C6 (sparkling octave lift)
                startTime: 0.085,
                attackTime: 0.010,
                decayTau: 0.096,
                gain: 1.00,
                rightDetuneHz: 1.6,
                rightDelay: 0.0007,
                bellPartialRatio: 2.65,
                bellPartialGain: 0.092,
                bellDecayTau: 0.048,
                subOctaveGain: 0.08,
                glassUpperPartials: false
            )
        ],
        totalDuration: 0.48,
        masterPeak: 0.24
    )

    private lazy var errorChimeData: Data = Self.synthesizeSequence(
        notes: [
            .init(
                frequency: 349.23, // F4
                startTime: 0.0,
                attackTime: 0.004,
                decayTau: 0.12,
                gain: 0.90,
                rightDetuneHz: 0.0,
                rightDelay: 0.0,
                bellPartialRatio: 2.0,
                bellPartialGain: 0.04,
                bellDecayTau: 0.04,
                subOctaveGain: 0.0,
                glassUpperPartials: false
            ),
            .init(
                frequency: 293.66, // D4
                startTime: 0.090,
                attackTime: 0.004,
                decayTau: 0.14,
                gain: 1.00,
                rightDetuneHz: 0.0,
                rightDelay: 0.0004,
                bellPartialRatio: 2.0,
                bellPartialGain: 0.04,
                bellDecayTau: 0.04,
                subOctaveGain: 0.0,
                glassUpperPartials: false
            )
        ],
        totalDuration: 0.36,
        masterPeak: 0.18
    )

    private override init() {
        super.init()
    }

    func playStart() {
        play(data: startChimeData)
    }

    func playStop() {
        play(data: stopChimeData)
    }

    func playError() {
        play(data: errorChimeData)
    }

    private func play(data: Data) {
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.volume = 1.0
            player.prepareToPlay()
            activePlayers.append(player)
            player.play()
        } catch {
            // Silently ignore if audio output is momentarily unavailable
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.activePlayers.removeAll { $0 === player }
        }
    }

    // MARK: - Harmonic Acoustic Synthesis

    private struct NoteSpec {
        let frequency: Double
        let startTime: Double
        let attackTime: Double
        let decayTau: Double
        let gain: Double
        let rightDetuneHz: Double
        let rightDelay: Double
        let bellPartialRatio: Double
        let bellPartialGain: Double
        let bellDecayTau: Double
        let subOctaveGain: Double
        let glassUpperPartials: Bool
    }

    private static func synthesizeSequence(
        notes: [NoteSpec],
        totalDuration: Double,
        masterPeak: Double
    ) -> Data {
        let frameCount = Int((totalDuration * sampleRate).rounded())
        var left = [Double](repeating: 0, count: frameCount)
        var right = [Double](repeating: 0, count: frameCount)

        for i in 0..<frameCount {
            let tBase = Double(i) / sampleRate
            var sampleL = 0.0
            var sampleR = 0.0

            for note in notes {
                let dtL = tBase - note.startTime
                if dtL >= 0 {
                    sampleL += renderNoteSample(note: note, dt: dtL, freqOffsetHz: 0.0)
                }
                let dtR = tBase - note.startTime - note.rightDelay
                if dtR >= 0 {
                    sampleR += renderNoteSample(note: note, dt: dtR, freqOffsetHz: note.rightDetuneHz)
                }
            }

            left[i] = sampleL
            right[i] = sampleR
        }

        // Normalize to masterPeak with smooth fade-out on final 18ms
        let fadeOutFrames = min(frameCount, Int(0.018 * sampleRate))
        var maxAbs = 1e-6
        for i in 0..<frameCount {
            if i >= frameCount - fadeOutFrames {
                let rem = Double(frameCount - 1 - i) / Double(max(1, fadeOutFrames))
                let fade = 0.5 * (1.0 - cos(.pi * rem))
                left[i] *= fade
                right[i] *= fade
            }
            maxAbs = max(maxAbs, abs(left[i]), abs(right[i]))
        }

        let normScale = masterPeak / maxAbs
        var pcm = Data(capacity: frameCount * 4)
        for i in 0..<frameCount {
            let lInt = Int16(max(-32767.0, min(32767.0, (left[i] * normScale) * 32767.0)))
            let rInt = Int16(max(-32767.0, min(32767.0, (right[i] * normScale) * 32767.0)))
            var lLE = lInt.littleEndian
            var rLE = rInt.littleEndian
            withUnsafeBytes(of: &lLE) { pcm.append(contentsOf: $0) }
            withUnsafeBytes(of: &rLE) { pcm.append(contentsOf: $0) }
        }

        return wrapWAV(pcmData: pcm, sampleRate: UInt32(sampleRate), channels: 2, bitsPerSample: 16)
    }

    private static func renderNoteSample(note: NoteSpec, dt: Double, freqOffsetHz: Double) -> Double {
        let envAttack = dt < note.attackTime
            ? 0.5 * (1.0 - cos(.pi * dt / max(1e-5, note.attackTime)))
            : 1.0
        let envMain = exp(-dt / note.decayTau)
        let f = note.frequency + freqOffsetHz
        let w = 2.0 * .pi * f * dt

        var sig = sin(w)

        if note.bellPartialRatio > 0 && note.bellPartialGain > 0 {
            sig += note.bellPartialGain * exp(-dt / note.bellDecayTau) * sin(note.bellPartialRatio * w)
        }

        if note.subOctaveGain > 0 {
            sig += note.subOctaveGain * exp(-dt / (note.decayTau * 0.85)) * sin(0.5 * w)
        }

        if note.glassUpperPartials {
            // Subtle glassy pluck overtones on the initial C5 impulse
            sig += 0.035 * exp(-dt / 0.022) * sin(3.0 * w)
            sig += 0.045 * exp(-dt / 0.018) * sin(4.0 * w)
            sig += 0.025 * exp(-dt / 0.014) * sin(5.0 * w)
        }

        return note.gain * envAttack * envMain * sig
    }

    private static func wrapWAV(
        pcmData: Data,
        sampleRate: UInt32,
        channels: UInt16,
        bitsPerSample: UInt16
    ) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 + dataSize

        var wav = Data(capacity: 44 + pcmData.count)
        wav.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize, to: &wav)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &wav)        // PCM fmt chunk size
        appendLE(UInt16(1), to: &wav)         // AudioFormat = PCM
        appendLE(channels, to: &wav)
        appendLE(sampleRate, to: &wav)
        appendLE(byteRate, to: &wav)
        appendLE(blockAlign, to: &wav)
        appendLE(bitsPerSample, to: &wav)
        wav.append(contentsOf: "data".utf8)
        appendLE(dataSize, to: &wav)
        wav.append(pcmData)
        return wav
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
