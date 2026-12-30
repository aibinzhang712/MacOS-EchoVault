// Compile with -D OFFLINE_INPUT_FIXTURES and the real CoreAudio sources.
// These fixtures enter only the shared callback consumers. They do not call start().
import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation

@main
enum InputFormatTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func check(_ ok: Bool, _ message: @autoclosure () -> String) throws {
        if !ok { throw Failure(message()) }
    }

    static func toneAmplitude(_ samples: [Float], frequency: Double) -> Double {
        var x = 0.0, y = 0.0
        for i in 4_800..<43_200 {
            let phase = 2 * Double.pi * frequency * Double(i) / 48_000
            x += Double(samples[i]) * cos(phase)
            y += Double(samples[i]) * sin(phase)
        }
        return hypot(x, y) / 19_200
    }

    static func system(_ rate: Double, channels: UInt32, packed: Bool, chunk: Int) throws {
        let ring = RingBuffer(stereo: true)
        let tap = SystemAudioTap(stereoRingBuffer: ring)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                         channels: channels, interleaved: packed),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)),
              let data = input.floatChannelData else { throw Failure("Cannot create offline PCM") }
        let token = try tap.fixtureConfigure(format.streamDescription.pointee)
        let start = Double(CaptureClock.frame(CaptureClock.now - 1.1)) / 48_000
        var position = 0
        while position < Int(rate) {
            let frames = min(chunk, Int(rate) - position)
            input.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames {
                let t = Double(i + position) / rate
                let l = Float(0.3 * sin(2 * Double.pi * 440 * t))
                let r = Float(0.2 * sin(2 * Double.pi * 880 * t))
                data[0][i * input.stride] = l
                if channels == 2 {
                    if packed { data[0][2 * i + 1] = r }
                    else { data[1][i] = r }
                }
            }
            let hostTime = AVAudioTime.hostTime(forSeconds: start + Double(position) / rate)
            tap.fixtureReceive(input.audioBufferList, hostTime: hostTime, token: token)
            position += frames
        }
        let before = ring.availableToRead
        tap.stop()
        let count = ring.availableToRead
        tap.stop()
        tap.fixtureReceive(input.audioBufferList, hostTime: 0, token: token)
        try check(ring.availableToRead == count, "Stale callback or duplicate drain")
        let stats = ring.statistics
        let diagnostic = "\(rate)Hz x \(channels) packed=\(packed) chunk=\(chunk), before=\(before) after=\(count) errors=\(stats.failures)"
        try check(stats.failures == 0 && stats.overflow == 0 && stats.driftTrim == 0, diagnostic)
        try check(abs(count - 48_000) <= 1, "Incorrect converted length: \(diagnostic)")
        try check(abs((stats.firstFrame ?? 0) - CaptureClock.frame(start)) < 2, "Wrong first sample timestamp: \(diagnostic)")
        var left = [Float](repeating: 0, count: count)
        var right = left
        let n = ring.read(into: &left, right: &right, count: count, at: CaptureClock.frame(start))
        try check(n == count && ring.statistics.padded == 0, "Gap in resampled timestamps: \(diagnostic)")
        try check(abs(toneAmplitude(left, frequency: 440) - 0.3) < 0.012, "Lost L tone: \(diagnostic)")
        if channels == 2 {
            try check(abs(toneAmplitude(right, frequency: 880) - 0.2) < 0.012, "Lost R tone: \(diagnostic)")
            try check(toneAmplitude(left, frequency: 880) < 0.005 && toneAmplitude(right, frequency: 440) < 0.005,
                      "Stereo bleed: \(diagnostic)")
        } else {
            try check(left == right, "Mono not mirrored: \(diagnostic)")
        }
        try check(left.suffix(64).contains { abs($0) > 0.2 } && right.suffix(64).contains { abs($0) > 0.13 },
                  "Missing tail samples: \(diagnostic)")
        print("[PASS] \(diagnostic)")
    }

    static func malformed() throws {
        let ring = RingBuffer(stereo: true)
        let tap = SystemAudioTap(stereoRingBuffer: ring)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        var bad = format.streamDescription.pointee
        bad.mSampleRate = .nan
        do {
            _ = try tap.fixtureConfigure(bad)
            throw Failure("Accepted NaN rate")
        } catch SystemAudioTapError.unsupportedFormat {}
        bad = format.streamDescription.pointee
        bad.mBytesPerFrame = 3
        do {
            _ = try tap.fixtureConfigure(bad)
            throw Failure("Accepted bad sample size")
        } catch SystemAudioTapError.unsupportedFormat {}
        let stale = try tap.fixtureConfigure(format.streamDescription.pointee)
        let token = try tap.fixtureConfigure(format.streamDescription.pointee)
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32)!
        input.frameLength = 32
        defer { withExtendedLifetime(input) {} }
        let data = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
        for i in 0..<32 {
            input.floatChannelData![0][i] = 0.5
            input.floatChannelData![1][i] = -0.5
        }
        tap.fixtureReceive(input.audioBufferList, hostTime: 0, token: stale)
        try check(ring.statistics.lastCallback == 0, "Old generation reached consumer")
        tap.fixtureReceive(nil, hostTime: 0, token: token)
        var empty = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil))
        tap.fixtureReceive(&empty, hostTime: 0, token: token)
        try check(ring.statistics.lastCallback > 0 && ring.statistics.failures == 0 && ring.statistics.lastFrame == 0,
                  "Empty callback counted as valid PCM or error")
        empty.mBuffers.mDataByteSize = 8
        tap.fixtureReceive(&empty, hostTime: 0, token: token)
        var single = AudioBufferList(mNumberBuffers: 1, mBuffers: data[0])
        tap.fixtureReceive(&single, hostTime: 0, token: token)
        // AVAudioPCMBuffer can reset byte counts on every audioBufferList access.
        // Inject an independent descriptor while the original PCM storage stays alive.
        let unequal = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(unequal.unsafeMutablePointer) }
        unequal[0] = data[0]
        unequal[1] = data[1]
        unequal[1].mDataByteSize -= 4
        tap.fixtureReceive(unequal.unsafePointer, hostTime: 0, token: token)
        try check(ring.availableToRead == 0 && ring.statistics.failures == 3, "Malformed list accepted \(ring.availableToRead) frames, \(ring.statistics.failures) failures, \(data[0].mDataByteSize) bytes")
        tap.fixtureReceive(input.audioBufferList, hostTime: 0, token: token)
        try check(ring.availableToRead == 32, "Valid data rejected after malformed list")
        print("[PASS] stale system callback, missing plane, nil/empty list, inconsistent lengths and format rejection")
    }

    static func sample(_ samples: [Float], rate: Double, pts: TimeInterval) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        var block: CMBlockBuffer?
        var size = MemoryLayout<Float>.stride
        let bytes = samples.count * size
        let allocated = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: bytes, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block)
        guard allocated == noErr, let block else { throw Failure("CMBlockBuffer \(allocated)") }
        let copied = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: bytes)
        }
        try check(copied == noErr, "PCM copy \(copied)")
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(rate)),
            presentationTimeStamp: CMTime(value: CaptureClock.frame(pts), timescale: 48_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format.formatDescription, sampleCount: samples.count,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw Failure("CMSampleBuffer \(status)") }
        return sample
    }

    static func microphone() throws {
        let ring = RingBuffer()
        let mic = MicCaptureEngine(ringBuffer: ring)
        let stale = NSObject(), current = NSObject()
        let source = (0..<4_800).map { Float($0 - 2_400) / 4_800 }
        let first = Double(CaptureClock.frame(CaptureClock.now - 0.1)) / 48_000
        let good = try sample(source, rate: 48_000, pts: first)
        mic.fixtureActivate(stale)
        mic.fixtureActivate(current)
        mic.fixtureReceive(good, from: stale)
        try check(!mic.isCapturingFrames && ring.statistics.lastCallback == 0, "Stale microphone callback")
        mic.fixtureReceive(try sample(source, rate: 44_100, pts: first), from: current)
        try check(ring.statistics.failures == 1 && !mic.isCapturingFrames, "Accepted wrong microphone rate")
        mic.fixtureReceive(good, from: current)
        mic.stop()
        mic.fixtureReceive(good, from: current)
        try check(mic.totalFramesCaptured == Int64(source.count) && ring.availableToRead == source.count, "Mic frame count")
        var output = [Float](repeating: 0, count: source.count)
        let count = ring.read(into: &output, count: source.count, at: CaptureClock.frame(first))
        try check(count == source.count && output == source, "Mic PCM altered or shifted. Count \(count) first \(ring.statistics.firstFrame ?? -1) expected \(CaptureClock.frame(first)), first samples \(output.prefix(3))")
        print("[PASS] 4800 exact mono Float32 CMSampleBuffer frames, stale and stopped microphone, wrong format")
    }

    static func main() {
        do {
            try check(SystemAudioPermissionHelper.currentStatus(usePrivateAPI: false) == .unknown, "Private API fallback status")
            var status: AudioCapturePermissionStatus?
            SystemAudioPermissionHelper.requestIfNeeded(usePrivateAPI: false) { status = $0 }
            try check(status == .unknown, "Private API fallback completion")
            print("[PASS] disabled private permission query and request return unknown")
            try malformed()
            try microphone()
            try system(48_000, channels: 2, packed: false, chunk: 480)
            try system(48_000, channels: 2, packed: true, chunk: 22_000)
            try system(48_000, channels: 1, packed: false, chunk: 1_023)
            try system(44_100, channels: 2, packed: false, chunk: 441)
            try system(96_000, channels: 2, packed: true, chunk: 961)
            try system(44_100, channels: 1, packed: false, chunk: 513)
        } catch {
            fputs("[FAIL] input format: \(error)\n", stderr)
            exit(1)
        }
    }
}
