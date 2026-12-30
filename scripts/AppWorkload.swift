// Test-only app driver. Copied into a separate bundle by profile_full_app.py.
// No live audio sources, permissions, preferences or existing recordings.
import AppKit
import AVFoundation
import Foundation

enum AppWorkload {
    static let isProfile = true
    static let root: URL = {
        precondition(Bundle.main.bundleIdentifier == "com.aibinzhang.EchoVault.Profile")
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["EV_LAB"]!, isDirectory: true)
        precondition(url.lastPathComponent.hasPrefix("run-") && url.path.contains("/build/qa293/"))
        return url
    }()
    static let source = Input()
    static let seconds = Int(ProcessInfo.processInfo.environment["EV_ACTIVE"]!)!
    static func log(_ message: String) {
        let line = "EV_EVENT \(message) \(CaptureClock.now)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
    }
    static func fail(_ why: String) -> Never {
        log("failed " + why)
        exit(1)
    }

    final class Input: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.aibinzhang.EchoVault.ProfileInput", qos: .userInitiated)
        private let identity = NSObject()
        private let stereo = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        private let mono = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        private var microphone: MicCaptureEngine?
        private var active: DispatchSourceTimer?
        private var ticks = 0
        private var origin: Int64 = 0
        private var token: UInt64 = 0
        private static let n = 960
        private var blocks = [CMBlockBuffer]()
        private var sounds = [AVAudioPCMBuffer]()
        private var l = [[Float]](), r = [[Float]]()
        private var done = false
        var finished: Bool { queue.sync { done } }
        func activate(_ mic: MicCaptureEngine) {
            guard microphone == nil else { fail("unexpected microphone restart") }
            mic.fixtureActivate(identity)
            microphone = mic
        }
        func activate(_ tap: SystemAudioTap) throws {
            guard let mic = microphone, active == nil else { fail("unexpected playback restart") }
            token = try tap.fixtureConfigure(stereo.streamDescription.pointee)
            let n = Self.n
            var seed: UInt32 = 7931
            // Three distinct frequency families and deterministic low-level noise.
            // Prepare outside the measurement interval. Reuse buffers during callbacks.
            func tone(_ frequency: Int, _ amplitude: Float) -> [Float] {
                let phase = 2 * Double.pi * Double(frequency) / 48_000
                return (0..<n).map { i in
                    seed = seed &* 1664525 &+ 1013904223
                    return amplitude * Float(sin(Double(i)*phase)) + 0.0015 * Float(Int32(bitPattern: seed)) / 2147483648
                }
            }
            for j in 0..<13 {
                let samples = tone(250 + j * 50, 0.028)
                var block: CMBlockBuffer?
                let status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                    blockLength: n*4, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                    offsetToData: 0, dataLength: n*4, flags: 0, blockBufferOut: &block)
                guard status == noErr, let block else { fail("allocate input") }
                let copied = samples.withUnsafeBytes { raw in
                    CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                                  offsetIntoDestination: 0, dataLength: n*4)
                }
                guard copied == noErr else { fail("fill input") }
                blocks.append(block)
            }
            for i in 0..<41 { l.append(tone(1_000+i*50, 0.11)) }
            for i in 0..<43 { r.append(tone(3_500+i*50, 0.12)) }
            for _ in 0..<2 {
                let buf = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: AVAudioFrameCount(n))!
                buf.frameLength = AVAudioFrameCount(n)
                sounds.append(buf)
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            active = timer
            origin = CaptureClock.frame(CaptureClock.now)
            timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let due = min(Int((CaptureClock.frame(CaptureClock.now) - self.origin + 96) / Int64(n)), seconds * 50)
                while self.ticks < due {
                    autoreleasepool { self.emit(mic, tap, self.ticks) }
                    self.ticks += 1
                }
                if self.ticks == seconds * 50 {
                    self.active?.cancel()
                    self.done = true
                    log("inputDone")
                }
            }
            log("inputStart")
            timer.resume()
        }

        private func emit(_ mic: MicCaptureEngine, _ tap: SystemAudioTap, _ tick: Int) {
            let frame = origin + Int64(tick * Self.n)
            let marker = tick / 50
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                presentationTimeStamp: CMTime(value: frame, timescale: 48_000), decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            var size = 4
            let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: blocks[marker % 13],
                formatDescription: mono.formatDescription, sampleCount: Self.n, sampleTimingEntryCount: 1,
                sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
            guard status == noErr, let sample else { fail("sample buffer") }
            mic.fixtureReceive(sample, from: identity)
            let buf = sounds[tick % 2]
            buf.floatChannelData![0].update(from: l[(marker * 7) % 41], count: Self.n)
            buf.floatChannelData![1].update(from: r[(marker * 11) % 43], count: Self.n)
            tap.fixtureReceive(buf.audioBufferList, hostTime: AVAudioTime.hostTime(forSeconds: Double(frame)/48_000), token: token)
        }
    }

    @MainActor static func run(_ state: AppState, _ coord: RecordingCoordinator) {
        log("launch")
        Task { @MainActor in
            let idle = Int(ProcessInfo.processInfo.environment["EV_IDLE"]!)!
            let cool = Int(ProcessInfo.processInfo.environment["EV_COOL"]!)!
            do {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("Saved"), withIntermediateDirectories: false)
                try await Task.sleep(for: .seconds(idle))
                guard !coord.needsRecovery, !state.phase.isRecording, !state.hasPendingArchiveWindow else { fail("idle") }
                log("request")
                coord.startRecording()
                try await Task.sleep(for: .seconds(2))
                guard state.phase.isRecording else { fail("startup") }
                log("recording island=\(NotchIslandController.shared.prefersIsland)")
                try await Task.sleep(for: .seconds(max(0,seconds - 2)))
                for _ in 0..<100 where !source.finished { try await Task.sleep(for: .milliseconds(25)) }
                guard source.finished, state.phase.isRecording, state.captureWarning == nil else { fail("input not continuous") }
                log("stop")
                coord.stopAndQuickSave()
                for _ in 0..<600 where state.isFinishingRecording { try await Task.sleep(for: .milliseconds(50)) }
                guard !state.isFinishingRecording, !state.phase.isRecording, !state.hasPendingArchiveWindow else { fail("stop") }
                let result = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Saved"), includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "m4a" }
                guard result.count == 1 else { fail("archive") }
                log("saved")
                try await Task.sleep(for: .seconds(cool))
                log("cooled")
                try validate(result[0])
                log("passed")
                NSApp.terminate(nil)
            } catch { fail("error \((error as NSError).code)") }
        }
    }

    static func validate(_ url: URL) throws {
        let duration = try RecordingRecovery.verify(url, fullDecode: true)
        let file = try AVAudioFile(forReading: url)
        guard abs(duration - Double(seconds)) < 0.075, file.fileFormat.sampleRate == 48_000,
              file.processingFormat.channelCount == 2,
              let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4800),
              let channels = pcm.floatChannelData else { fail("format \(duration)") }
        func amplitude(_ ptr: UnsafeMutablePointer<Float>, _ hz: Int) -> Double {
            let step = 2 * Double.pi * Double(hz) / 48_000
            var a = 0.0, b = 0.0
            for j in 480..<4320 {
                a += Double(ptr[j]) * sin(step * Double(j))
                b += Double(ptr[j]) * cos(step * Double(j))
            }
            return hypot(a,b)/1920
        }
        // Check the start, middle, and end against one absolute sample clock.
        for second in 0..<seconds {
            for offset in [0, 24_000, 43_200] {
                file.framePosition = Int64(second * 48_000 + offset)
                try file.read(into: pcm, frameCount: 4800)
                guard pcm.frameLength >= 4320 else { fail("short decoded window \(second)") }
                let left = amplitude(channels[0], 1000 + second * 7 % 41 * 50)
                let right = amplitude(channels[1], 3500 + second * 11 % 43 * 50)
                let mic = amplitude(channels[0], 250 + second % 13 * 50)
                guard left > 0.04, right > 0.04, mic > 0.01 else { fail("marker \(second) \(offset) \(mic) \(left) \(right)") }
            }
        }
        log("validated \(seconds) seconds \(seconds*3) windows \(duration)")
    }
}
