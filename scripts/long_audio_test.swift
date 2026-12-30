// Accelerated signal, 26 minutes of actual frames. No capture, user paths, or external scripts.
import AVFoundation
import Foundation

@main
enum LongAudioTest {
    static let seconds = 1560
    static let rate = 48_000
    struct Failure: Error { let message: String }
    static func require(_ ok: Bool, _ message: String) throws {
        guard ok else { throw Failure(message: message) }
    }

    static func tones(_ channel: Int, _ i: Int) -> Double { Double((channel == 0 ? 300 : 2100) + (i % (channel == 0 ? 29 : 31)) * 50) }
    static func signal(_ hz: Double) -> [Float] {
        let w = 2 * Double.pi * hz / Double(rate)
        return (0..<rate).map { Float(0.26 * sin(w * Double($0))) }
    }
    static func amplitude(_ data: UnsafeMutablePointer<Float>, _ hz: Double, _ rate: Int) -> Double {
        let w = 2 * Double.pi * hz / Double(rate), size = rate / 50
        var x = 0.0, y = 0.0
        for i in 0..<size {
            x += Double(data[i]) * cos(w * Double(i))
            y += Double(data[i]) * sin(w * Double(i))
        }
        return hypot(x, y) / Double(size) * 2
    }
    static func verify(_ file: URL, first: Int, seconds: Int, stereo: Bool) throws {
        let input = try AVAudioFile(forReading: file)
        let sampleRate = stereo ? rate : 24_000
        try require(input.processingFormat.sampleRate == Double(sampleRate) && input.processingFormat.channelCount == (stereo ? 2 : 1), "wrong format")
        try require(abs(input.length - Int64(sampleRate * seconds)) < 4096, "unexpected duration \(input.length)")
        let buf = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(sampleRate))!
        for i in 0..<seconds {
            try input.read(into: buf, frameCount: AVAudioFrameCount(sampleRate))
            try require(buf.frameLength > sampleRate * 3 / 4, "short decode at \(i)")
            let pcm = buf.floatChannelData!
            let l = pcm[0] + sampleRate / 2, r = stereo ? pcm[1] + sampleRate / 2 : l
            let a = tones(0, i + first), b = tones(1, i + first)
            try require(amplitude(l, a, sampleRate) > 0.065 && amplitude(r, b, sampleRate) > 0.065, "missing marker \(first+i)")
            if stereo {
                try require(amplitude(l, b, sampleRate) < 0.02 && amplitude(r, a, sampleRate) < 0.02, "channel crossover \(first+i)")
            }
        }
        print("[PASS] \(stereo ? "vault" : "mono") \(first)..<\(first+seconds), \(seconds) ordered marker pairs, frames \(input.length)")
    }
    static func main() {
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("EV-Long-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let writer = AudioFileArchiver(recoveryRoot: root.appendingPathComponent("Recovery"))
            let m = (0..<29).map { signal(tones(0, $0)) }
            let s = (0..<31).map { signal(tones(1, $0)) }
            _ = try writer.beginSession(spec: .hdStereo)
            try writer.writerQueue.sync {
                for i in 0..<seconds {
                    if let error = writer.writeAlignedFramesOnWriterQueue(mic: m[i%29], systemLeft: s[i%31],
                                                                          systemRight: s[i%31], frameCount: rate) { throw error }
                }
            }
            guard let ready = writer.finalizeTempFile(), writer.warning(for: ready) == nil else { throw Failure(message: "unexpected warning or packaging failure") }
            let url = try writer.quickSaveFile(at: ready, to: root.appendingPathComponent("vault"), topic: "long", recordingDate: Date())
            try verify(url, first: 0, seconds: seconds, stereo: true)
            let original = try RecordingFileIdentity(url)
            let source = root.appendingPathComponent("copy.m4a")
            try FileManager.default.copyItem(at: url, to: source)
            let result = try InboxAudioPreprocessor().preprocessSync(inboxSourceURL: source,
                inboxRootURL: root.appendingPathComponent("inbox"), scriptURL: root.appendingPathComponent("missing"))
            try require(result.outputFiles.count == 2 && original.matches(url), "expected two outputs and unchanged vault")
            try verify(result.outputFiles[0], first: 0, seconds: 1500, stereo: false)
            try verify(result.outputFiles[1], first: 1500, seconds: 60, stereo: false)
        } catch {
            fputs("[FAIL] Long audio \(error)\n", stderr)
            exit(1)
        }
    }
}
