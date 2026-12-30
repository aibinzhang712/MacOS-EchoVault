// Post-process only the synthetic M4A created by profile_full_app.py.
// Stream sequentially so every 20 ms block is checked, without random AAC seeks.
import Accelerate
import AVFoundation
import Foundation

@main
enum ProfileCheck {
    struct Failure: Error { var reason: String }
    static let frames = 960
    struct Tone {
        let sine: [Float]
        let cosine: [Float]
        init(_ hz: Int) {
            let step = Double(hz) * 2 * Double.pi / 48_000
            sine = (0..<frames).map { Float(sin(Double($0) * step)) }
            cosine = (0..<frames).map { Float(cos(Double($0) * step)) }
        }
        func power(_ ptr: UnsafePointer<Float>) -> Float {
            var a: Float = 0, b: Float = 0
            vDSP_dotpr(ptr, 1, sine, 1, &a, vDSP_Length(frames))
            vDSP_dotpr(ptr, 1, cosine, 1, &b, vDSP_Length(frames))
            return hypotf(a, b) * 2 / Float(frames)
        }
    }

    static func inspect(_ path: String, seconds: Int) throws {
        let folder = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard folder.path.contains("/build/qa293/"), folder.lastPathComponent.hasPrefix("run-") else {
            throw Failure(reason: "Expected isolated test folder")
        }
        let files = try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("Saved"),
            includingPropertiesForKeys: [.isSymbolicLinkKey]).filter { $0.pathExtension == "m4a" }
        guard files.count == 1, try files[0].resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw Failure(reason: "Expected one synthetic file")
        }
        let file = try AVAudioFile(forReading: files[0])
        let fmt = file.processingFormat
        guard fmt.sampleRate == 48_000, fmt.channelCount == 2, abs(Int(file.length) - seconds * 48_000) <= 1024,
              let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48_000),
              let channels = pcm.floatChannelData else {
            throw Failure(reason: "Format or duration mismatch, frame count \(file.length)")
        }
        let mic = (0..<13).map { Tone(250 + $0 * 50) }
        let left = (0..<41).map { Tone(1_000 + $0 * 50) }
        let right = (0..<43).map { Tone(3_500 + $0 * 50) }
        var minimum = [Float](repeating: .infinity, count: 4)
        var bad = 0
        for second in 0..<seconds {
            try file.read(into: pcm, frameCount: 48_000)
            guard pcm.frameLength == 48_000 else { throw Failure(reason: "Missing frames at second \(second)") }
            for tick in 0..<50 {
                let l = channels[0] + frames * tick, r = channels[1] + frames * tick
                let signal = [mic[second % 13].power(l), mic[second % 13].power(r),
                              left[(second * 7) % 41].power(l), right[(second * 11) % 43].power(r)]
                for i in signal.indices { minimum[i] = min(minimum[i], signal[i]) }
                if !signal.allSatisfy({ $0.isFinite }) || signal[0] < 0.007 || signal[1] < 0.007 ||
                    signal[2] < 0.030 || signal[3] < 0.030 {
                    if bad < 6 { print("Weak or missing marker at \(second)s + \(20*tick)ms \(signal)") }
                    bad += 1
                }
            }
        }
        print("seconds=\(seconds) blocks=\(seconds*50) missing=\(bad) frames=\(file.length) minimum_amplitudes=\(minimum)")
        if bad != 0 { throw Failure(reason: "Full sequential marker check failed") }
    }
    static func main() {
        do {
            let args = CommandLine.arguments
            guard args.count == 3, let seconds = Int(args[2]), (2...7200).contains(seconds) else {
                throw Failure(reason: "Provide an isolated run folder and expected seconds")
            }
            try inspect(args[1], seconds: seconds)
        } catch {
            print("[FAIL] \(error)")
            exit(1)
        }
        print("[PASS] every 20 ms of synthetic recording, microphone in both channels plus independent left and right")
    }
}
