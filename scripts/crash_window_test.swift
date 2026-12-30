// Real child-process SIGKILL. Input is deterministic and never uses devices.
import AVFoundation
import Darwin
import Foundation
import CryptoKit
import Compression

@main
enum CrashWindowTest {
    struct Failure: Error { let message: String }
    static let n = 2400
    static func check(_ ok: Bool, _ message: String) throws {
        guard ok else { throw Failure(message: message) }
    }
    enum Mode: String { case normal, agc, silence, mismatch, legacyV2 }
    static func frequency(_ index: Int, _ channel: Int) -> Int {
        220 + index * 20 + channel * 2300
    }
    static func signal(_ index: Int, _ channel: Int, _ mode: Mode) -> [Float] {
        if mode == .silence { return [Float](repeating: 0, count: n) }
        let step = 2.0 * Double.pi * Double(frequency(index, channel)) / 48_000
        // Require real gain recovery. The unprocessed mic is much quieter than playback.
        let amplitude = mode == .agc && channel == 0 ? 0.012 : 0.23
        return (0..<n).map { Float(amplitude * sin(Double($0) * step)) }
    }
    static func writeAndKill(_ root: URL, _ spec: OutputSpec, _ ticks: Int, _ mode: Mode) throws {
        let archiver = AudioFileArchiver(recoveryRoot: root)
        let pipe = WriterPipelineState()
        pipe.resetForNewSession(smartAGC: mode == .agc, builtInSpeaker: false)
        let stream = try archiver.beginSession(spec: spec)
        pipe.attachTail(to: stream)
        let begin = CaptureClock.frame(CaptureClock.now) - Int64(ticks * n)
        for i in 0..<ticks {
            let t = Double(begin + Int64(i * n)) / 48_000
            // Keep a non-silent prefix so AAC has written real packets before
            // the kill. Silence covers the full one-second matching interval.
            let input: Mode = mode == .silence && i < ticks - 20 ? .normal : mode
            pipe.micRingBuffer.write(signal(i, 0, input), count: n, at: t)
            pipe.systemRingBuffer.write(signal(i, 1, input), right: signal(i, 2, input), count: n, at: t)
            let update = archiver.writerQueue.sync { pipe.drain(into: archiver, final: false) }
            if let error = update.error { throw error }
        }
        _ = withExtendedLifetime((pipe, archiver)) { kill(getpid(), SIGKILL) }
        throw Failure(message: "SIGKILL did not fire")
    }

    static func checkTail(_ file: URL, _ ticks: Int, _ mode: Mode) throws {
        let caf = try AVAudioFile(forReading: file)
        let slots = min(20, ticks)
        try check(caf.length == Int64(n * slots) && caf.fileFormat.channelCount == 3, "Lost tail samples")
        let audio = AVAudioPCMBuffer(pcmFormat: caf.processingFormat, frameCapacity: AVAudioFrameCount(caf.length))!
        try caf.read(into: audio)
        try check(audio.frameLength == n * slots, "Short CAF read")
        for c in 0..<3 {
            for i in 0..<slots {
                let tone = signal(ticks - slots + i + (mode == .mismatch ? 31 : 0), c, mode)
                let real = audio.floatChannelData![c] + i * n
                for j in 0..<n where abs(real[j] - tone[j]) > 0.000032 {
                    throw Failure(message: "Wrong tail sample at \(c):\(i):\(j)")
                }
            }
        }
    }

    // Each 50 ms marker occupies an exact DFT bin. Project onto sine AND cosine
    // to tolerate AAC phase shifts, but not a lost, repeated or reordered tick.
    // Test each expected source separately, then check the fraction of total
    // signal power explained by the expected mix. No search over adjacent ticks.
    static func checkMarkers(_ url: URL, _ spec: OutputSpec, _ ticks: Int, _ mode: Mode) throws {
        let audio = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let rate = spec == .compactMono ? 24_000 : 48_000
        let frames = rate / 20
        let mix: [[Int]]
        switch spec {
        case .naturalStereo: mix = [[0, 1], [0, 2]]
        case .hdStereo: mix = [[0], [1, 2]]
        case .compactMono: mix = [[0, 1, 2]]
        }
        try check(audio.fileFormat.sampleRate == Double(rate) && Int(audio.fileFormat.channelCount) == mix.count,
                  "Wrong marker format \(spec.rawValue)")
        try check(audio.length == Int64(frames * ticks), "Marker timeline shifted by \(audio.length - Int64(frames * ticks)) frames")
        guard let pcm = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(frames)),
              let samples = pcm.floatChannelData else { throw Failure(message: "No decoded marker samples") }
        for i in 0..<ticks {
            try audio.read(into: pcm, frameCount: AVAudioFrameCount(frames))
            try check(Int(pcm.frameLength) == frames, "Short marker \(i)")
            for (channel, sources) in mix.enumerated() {
                let label = "\(spec.rawValue) \(mode.rawValue) tick \(i) channel \(channel)"
                let x = samples[channel]
                var energy = 0.0
                for j in 0..<frames { energy += Double(x[j]) * Double(x[j]) }
                var explained = 0.0
                for source in sources {
                    let step = 2 * Double.pi * Double(frequency(i, source)) / Double(rate)
                    var sine = 0.0, cosine = 0.0
                    for j in 0..<frames {
                        let phase = Double(j) * step
                        sine += Double(x[j]) * sin(phase)
                        cosine += Double(x[j]) * cos(phase)
                    }
                    let amplitude = 2 * hypot(sine, cosine) / Double(frames)
                    let minimum = mode == .agc && source == 0 ? 0.035 : 0.024
                    try check(amplitude > minimum, "Missing marker \(label) source \(source) amplitude \(amplitude)")
                    explained += amplitude * amplitude * Double(frames) * 0.5
                }
                try check(explained / energy > 0.72, "Wrong marker \(label) power ratio \(explained / energy)")
            }
        }
    }

    // Give the synthetic recording a correctly timestamped journal with valid
    // per-block checksums, but entirely unrelated frequencies in the overlap.
    static func mismatchedJournal(_ directory: URL, _ ticks: Int) throws {
        let original = directory.appendingPathComponent(CrashTail.name)
        try FileManager.default.moveItem(at: original, to: directory.appendingPathComponent(".saved-pcm"))
        guard let journal = CrashTail(directory: directory), journal.begin(at: 0) else {
            throw Failure(message: "Cannot prepare negative control")
        }
        for i in 0..<ticks {
            let start = Int64(i * n)
            try check(journal.save(start: start, count: n, first: signal(i + 31, 0, .normal), second: nil),
                      "Cannot save alternate mic")
            try check(journal.save(start: start, count: n, first: signal(i + 31, 1, .normal),
                                   second: signal(i + 31, 2, .normal)), "Cannot save alternate playback")
        }
    }

    static func scenario(_ base: URL, _ spec: OutputSpec, _ ticks: Int, _ mode: Mode = .normal) throws {
        let root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--synthesize", root.path, spec.rawValue, String(ticks), mode.rawValue]
        try child.run()
        child.waitUntilExit()
        try check(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL, "No synthetic kill")
        let session = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first!
        let corrupt = ticks == 83 && spec == .compactMono && mode == .normal
        if corrupt { try Data([1, 2]).write(to: session.appendingPathComponent("tail.caf")) }
        if mode == .mismatch { try mismatchedJournal(session, ticks) }
        if mode == .legacyV2 { try installV2Journal(session, ticks) }
        let reject = mode == .mismatch || mode == .silence
        if reject {
            let window = try CrashTail.window(in: session)
            try check(window?.offset48 == Int64((ticks - 20) * n), "Invalid negative control timeline")
        }
        let archiver = AudioFileArchiver(recoveryRoot: root)
        var problems: [Error] = []
        let found = try archiver.recoverRecordings(onFailure: { problems.append($0) })
        let dir = base.appendingPathComponent("Export")
        var primary = 0.0
        if let clip = found.first, found.count == 1, problems.isEmpty {
            try check(clip.warning?.contains("CAF") == true, "Recovery warning missing")
            primary = try RecordingRecovery.verify(clip.url, fullDecode: true)
            if reject {
                try check(clip.warning?.contains("无法可靠拼接") == true && primary < Double(ticks) / 20,
                          "Unsafe splice accepted \(mode.rawValue) \(primary) \(clip.warning ?? "none")")
                try checkTail(session.appendingPathComponent("tail.caf"), ticks, mode)
            } else {
                try check(clip.warning?.contains("自动") == true && abs(primary - Double(ticks) / 20) <= 0.00005,
                          "Automatic splice failed \(spec.rawValue) \(ticks), got \(primary) \(clip.warning ?? "none")")
                try checkMarkers(clip.url, spec, ticks, mode)
            }
            let identity = try RecordingFileIdentity(clip.url)
            let bytes = try Data(contentsOf: clip.url)
            archiver.release(clip.url)
            let reopened = AudioFileArchiver(recoveryRoot: root)
            let again = try reopened.recoverRecordings(onFailure: { problems.append($0) })
            guard again.count == 1, let retry = again.first, problems.isEmpty else {
                throw Failure(message: "Reopening recovery failed \(problems)")
            }
            let retryBytes = try Data(contentsOf: retry.url)
            try check(retry.url == clip.url && identity.matches(retry.url) && retryBytes == bytes,
                      "Repeated recovery replaced or appended the recording")
            if reject {
                reopened.release(retry.url)
                print("[PASS] SIGKILL \(mode.rawValue) refused unsafe splice, unchanged on retry, CAF retained")
                return
            }
            let simple = try reopened.quickSaveFile(at: retry.url, to: dir, topic: "synthetic", recordingDate: retry.recordingDate)
            _ = try RecordingRecovery.verify(simple, fullDecode: true)
            let raw = root.appendingPathComponent("原始录音保留").appendingPathComponent(session.lastPathComponent + ".caf")
            let journal = raw.deletingPathExtension().appendingPathExtension("pcm")
            try check(try RecordingFileIdentity(journal).size > 0, "Lost raw journal after interrupted publication")
            if corrupt {
                try check(try Data(contentsOf: raw) == Data([1, 2]), "Damaged CAF not preserved")
                try checkTail(raw.deletingPathExtension().appendingPathExtension("journal.caf"), ticks, mode)
                print("[PASS] Damaged CAF preserved beside independent three-channel journal and raw bytes")
            } else { try checkTail(raw, ticks, mode) }
        } else {
            throw Failure(message: "Automatic recovery missing \(problems)")
        }
        print("[PASS] SIGKILL \(spec.rawValue) \(mode.rawValue), \(ticks) ordered 50 ms markers, main \(Int(primary * 1000)) ms, unchanged on retry, CAF \(min(20,ticks) * 50) ms x 3 channels")
    }

    static func appendInteger<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    // Recreate the shipping 2.9.2 bytes independently of the new writer. The
    // prefix is a real interrupted AAC stream, so a decoded anchor must also
    // align acoustically and produce the expected complete marker sequence.
    static func installV2Journal(_ session: URL, _ ticks: Int) throws {
        let anchor: Int64 = 123_456_789
        let micStride = 48 + 4096 * 2
        let pairStride = micStride + 48 + 4096 * 4
        var bytes = Data()
        appendInteger(UInt64(0x45565F50434D3032), to: &bytes)
        appendInteger(anchor, to: &bytes)
        bytes.append(contentsOf: SHA256.hash(data: Data(session.lastPathComponent.utf8)).prefix(16))
        bytes.append(contentsOf: SHA256.hash(data: bytes))
        bytes.count = 64 + 28 * pairStride
        for i in (ticks - 28)..<ticks {
            for track in 0...1 {
                var pcm = Data()
                for c in track...(track * 2) {
                    let samples = signal(i, c, .normal).map { Int16($0 * 32767) }
                    samples.withUnsafeBytes { pcm.append(contentsOf: $0) }
                }
                // 1600 / 3900 / 6200 Hz all repeat within this 50 ms block.
                // Force both mono and stereo LZ4_RAW records among raw records.
                var size = 0
                if i == 69 {
                    let capacity = pcm.count * 9 / 10
                    var packed = Data(count: capacity)
                    size = packed.withUnsafeMutableBytes { dst in
                        pcm.withUnsafeBytes { src in
                            compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZ4_RAW)
                        }
                    }
                    try check(size > 0, "Could not construct V2 LZ4 track \(track)")
                    pcm = Data(packed.prefix(size))
                }
                var record = Data()
                appendInteger(anchor + Int64(i * n), to: &record)
                appendInteger(Int32(n), to: &record)
                appendInteger(Int32(size), to: &record)
                record.append(pcm)
                record.append(contentsOf: SHA256.hash(data: record))
                let offset = 64 + (i % 28) * pairStride + track * micStride
                bytes.replaceSubrange(offset..<(offset + record.count), with: record)
            }
        }
        let path = session.appendingPathComponent(CrashTail.name)
        var broken = bytes
        broken[8] ^= 0x80
        try broken.write(to: path, options: .atomic)
        guard let fallback = try CrashTail.window(in: session), fallback.offset48 == nil else {
            throw Failure(message: "V2 corrupt clock anchor used for automatic splice or valid samples lost")
        }
        try bytes.write(to: path, options: .atomic)
        let valid = try CrashTail.window(in: session)
        try check(valid?.offset48 == Int64((ticks - 20) * n), "Incorrect V2 session-relative origin")
        print("[PASS] hand-built 2.9.2 raw/LZ4 mono + stereo clock anchor and damaged-header fallback")
    }

    static let v3Magic: UInt64 = 0x45565F50434D3033
    static func records(_ data: Data, start: Int64) -> [Int] {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var found = [Int]()
            for offset in stride(from: 64, through: raw.count - 56, by: 16) {
                if raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self) == v3Magic,
                   raw.loadUnaligned(fromByteOffset: offset + 8, as: Int64.self) == start {
                    found.append(offset)
                }
            }
            return found
        }
    }

    static func checkWindow(_ directory: URL, expected: [[Float]], label: String, automatic: Bool = true) throws {
        guard let window = try CrashTail.window(in: directory) else { throw Failure(message: "No window \(label)") }
        let end = expected[0].count
        let length = min(48_000, end)
        let origin: Int64? = automatic ? Int64(end - length) : nil
        try check(window.offset48 == origin && window.tracks.count == 3,
                  "Lost or shifted recovery time \(label) at \(end), got \(String(describing: window.offset48))")
        for channel in 0..<3 {
            let actual = window.tracks[channel]
            try check(actual.count == length, "Short track \(channel) \(label)")
            for i in 0..<length {
                let sample = expected[channel][end - length + i]
                let quantized = Int16(min(1, max(-1, sample)) * 32767)
                if actual[i] != Float(quantized) / 32767 {
                    throw Failure(message: "Wrong PCM \(label) channel \(channel) frame \(end - length + i)")
                }
            }
        }
    }

    static func damagedEdges(_ base: URL) throws {
        let anchor: Int64 = 456_789
        for ticks in [5, 26] {
            let folder = base.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = folder.appendingPathComponent(CrashTail.name)
            var expected = Array(repeating: [Float](), count: 3)
            do {
                guard let journal = CrashTail(directory: folder), journal.begin(at: anchor) else {
                    throw Failure(message: "Cannot create V3 damage fixture")
                }
                for i in 0..<ticks {
                    let start = anchor + Int64(i * n)
                    let pcm = (0..<3).map { signal(i, $0, .normal) }
                    try check(journal.save(start: start, count: n, first: pcm[0], second: nil), "Save edge mic")
                    try check(journal.save(start: start, count: n, first: pcm[1], second: pcm[2]), "Save edge stereo")
                    for c in 0..<3 { expected[c].append(contentsOf: pcm[c]) }
                }
            }
            try checkWindow(folder, expected: expected, label: "intact \(ticks)-tick fixture")
            let intact = try Data(contentsOf: path)
            if ticks == 5 {
                for mask: UInt8 in [0x80, 0x01] {
                    var damaged = intact
                    // V3's low byte 0x33 becomes V2's 0x32 under a single-bit flip.
                    damaged[0] ^= mask
                    try damaged.write(to: path, options: .atomic)
                    try checkWindow(folder, expected: expected, label: "damaged magic \(mask)", automatic: false)
                    let export = folder.appendingPathComponent("salvage-\(mask).caf")
                    try CrashTail.restore(in: folder, to: export)
                    try checkTail(export, ticks, .normal)
                }
            }
            // A normal 50 ms callback fits the clock skew allowance. A known
            // checksum failure over that interval must never use that allowance.
            let first = max(0, ticks - 20)
            for i in [first, ticks - 1] {
                let offsets = records(intact, start: anchor + Int64(i * n))
                try check(offsets.count == 2, "Missing edge records at \(i)")
                for track in 0...1 {
                    var damaged = intact
                    damaged[offsets[track] + 24] ^= 1
                    try damaged.write(to: path, options: .atomic)
                    var retained = expected
                    for c in track...(track * 2) {
                        retained[c].replaceSubrange((i * n)..<((i + 1) * n), with: repeatElement(Float(0), count: n))
                    }
                    try checkWindow(folder, expected: retained, label: "bad edge \(i) lane \(track)", automatic: false)
                }
                if i == ticks - 1 {
                    var damaged = intact
                    for offset in offsets { damaged[offset + 24] ^= 1 }
                    try damaged.write(to: path, options: .atomic)
                    guard let window = try CrashTail.window(in: folder), window.offset48 == nil,
                          window.tracks.count == 3, window.tracks.allSatisfy({ $0.count >= (min(20, ticks) - 1) * n }) else {
                        throw Failure(message: "Two damaged final records accepted for splice, or intact prefix lost")
                    }
                }
            }
            if first > 0 {
                let stale = records(intact, start: anchor + Int64((first - 2) * n))
                try check(stale.count == 2, "Missing historical records")
                var damaged = intact
                for offset in stale { damaged[offset + 24] ^= 1 }
                try damaged.write(to: path, options: .atomic)
                try checkWindow(folder, expected: expected, label: "irrelevant historical damage")
            }
        }
        print("[PASS] V3 bad magic including V2 flip, exact CAF salvage, single/both damaged edges and stale damage")
    }

    static func variableRing(_ base: URL) throws {
        let folder = base.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let anchor: Int64 = 48_123_457
        guard let journal = CrashTail(directory: folder), journal.begin(at: anchor) else {
            throw Failure(message: "Cannot construct variable-size ring")
        }
        let path = folder.appendingPathComponent(CrashTail.name)
        let lengths = [3_947, 1_183, 2_013, 3_869, 4_096, 937, 3_511, 2_749]
        var state: UInt32 = 0x71a9fbe3
        var expected = Array(repeating: [Float](), count: 3)
        var previous = [0, 0], wraps = [0, 0]
        for k in 0..<192 {
            let count = lengths[k % lengths.count]
            let start = anchor + Int64(expected[0].count)
            var channels = [[Float]]()
            for c in 0..<3 {
                let samples: [Float] = (0..<count).map { j in
                    state = state &* 1664525 &+ 1013904223
                    if (k + c) % 17 == 1 { return 0 }
                    if (k + c) % 13 == 2 { return Float((j % 19) - 9) / 32 }
                    let x = Float(Int32(bitPattern: state)) / 2_147_483_648
                    return (k + c) % 5 == 3 ? x * 0.005 : x
                }
                expected[c].append(contentsOf: samples)
                channels.append(samples)
            }
            // Change the callback order and independently split one source.
            // Each track's byte cursor should wrap at its own cadence.
            for track in (k.isMultiple(of: 2) ? [0, 1] : [1, 0]) {
                let cut = track == k % 2 ? count / 3 : count
                for offset in [0, cut] where offset < count {
                    let end = offset == 0 ? cut : count
                    let first = Array(channels[track][offset..<end])
                    let second = Array(channels[2][offset..<end])
                    let saved = second.withUnsafeBufferPointer { other in
                        journal.save(start: start + Int64(offset), count: end - offset, first: first,
                                     second: track == 1 ? other.baseAddress : nil)
                    }
                    try check(saved, "Ring write \(k) track \(track)")
                }
            }
            if k % 8 == 7 {
                let data = try Data(contentsOf: path)
                let offsets = records(data, start: start)
                try check(offsets.count == 2, "Cannot locate both V3 records at \(start)")
                for track in 0...1 {
                    if offsets[track] < previous[track] { wraps[track] += 1 }
                    previous[track] = offsets[track]
                }
                try checkWindow(folder, expected: expected, label: "ring batch \(k)")
            }
        }
        try check(wraps.allSatisfy { $0 >= 2 }, "Expected repeated ring wrap, saw \(wraps)")
        print("[PASS] V3 variable-size records, repeated wraps \(wraps), three-channel sample-exact windows")
    }

    static func outOfOrder(_ base: URL) throws {
        let folder = base.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let origin: Int64 = 12_345
        guard let journal = CrashTail(directory: folder), journal.begin(at: origin) else {
            throw Failure(message: "Cannot construct out-of-order journal")
        }
        let expected = (0..<3).map { c in (0..<6).flatMap { signal($0, c, .normal) } }
        for i in [1, 0, 3, 5, 2, 4] {
            let frame = origin + Int64(i * n)
            try check(journal.save(start: frame, count: n, first: signal(i, 0, .normal), second: nil),
                      "Unordered mic \(i)")
            try check(journal.save(start: frame, count: n, first: signal(i, 1, .normal), second: signal(i, 2, .normal)),
                      "Unordered stereo \(i)")
        }
        try checkWindow(folder, expected: expected, label: "permuted records")
        // Independently valid checksum, but an interior timestamp overlaps the
        // neighbouring microphone records. Never use that for automatic repair.
        try check(journal.save(start: origin + Int64(2 * n + 17), count: n, first: signal(9, 0, .normal), second: nil),
                  "Overlapping mic block")
        try check(try CrashTail.window(in: folder)?.offset48 == nil, "Accepted ambiguous overlapping timestamps")
        print("[PASS] V3 physically unordered records sorted, overlapping timeline rejected")
    }

    static func compatibility(_ base: URL) throws {
        let fm = FileManager.default
        let folder = base.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = folder.appendingPathComponent(CrashTail.name)
        // The old 2.9.1 journal did not have a clock anchor or session header.
        var legacy = Data()
        for channel in 0...1 {
            var record = Data()
            for var value in [Int64(42), Int64(n)] { record.append(Data(bytes: &value, count: 8)) }
            for c in 0...channel {
                let samples = signal(0, channel + c, .normal).map { Int16($0 * 32767) }
                samples.withUnsafeBytes { record.append(contentsOf: $0) }
            }
            record.append(contentsOf: SHA256.hash(data: record))
            if channel == 1 { legacy.count = 8192 * 4 + 48 }
            legacy.append(record)
        }
        try legacy.write(to: original)
        guard let previous = try CrashTail.window(in: folder) else { throw Failure(message: "Legacy journal missing") }
        try check(previous.offset48 == nil, "Guessed legacy origin")
        try CrashTail.restore(in: folder)
        try checkTail(folder.appendingPathComponent("tail.caf"), 1, .normal)
        print("[PASS] legacy 2.9.1 journal decoded without guessing its start")

        let temp = base.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        // Exercise the uncompressed path using deterministic noise, and a
        // partial last callback on one source (ordinary independent clocks).
        var state: UInt32 = 127
        let random: [Float] = (0..<n).map { _ in
            state = state &* 1664525 &+ 1013904223
            return Float(Int32(bitPattern: state)) / 2147483648
        }
        guard let journal = CrashTail(directory: temp), journal.begin(at: 1000) else { throw Failure(message: "No journal") }
        for k in 0..<5 {
            try check(journal.save(start: Int64(1000 + k * n), count: n, first: random, second: nil), "Save mic")
            try check(journal.save(start: Int64(1000 + k * n), count: k == 4 ? n - 43 : n, first: random, second: random), "Save system")
        }
        guard let window = try CrashTail.window(in: temp) else { throw Failure(message: "No PCM") }
        try check(window.offset48 == 0 && window.tracks[0].count == n * 5 && window.tracks[2].suffix(43).allSatisfy { $0 == 0 },
                  "Asymmetric final callbacks")
        for i in random.indices {
            try check(abs(window.tracks[0][i] - random[i]) <= 0.000032, "Incorrect noise sample")
        }
        let other = base.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        let path = temp.appendingPathComponent(CrashTail.name)
        try fm.copyItem(at: path, to: other.appendingPathComponent(CrashTail.name))
        try check(try CrashTail.window(in: other)?.offset48 == nil, "Accepted foreign journal")
        var damaged = try Data(contentsOf: path)
        let offsets = records(damaged, start: Int64(1000 + 2 * n))
        try check(offsets.count == 2, "V3 interior records missing before corruption")
        damaged[offsets[0] + 24] ^= 1
        try damaged.write(to: path)
        try check(try CrashTail.window(in: temp)?.offset48 == nil, "Interior damage accepted")
        print("[PASS] high-entropy samples, asymmetric stop, foreign session and corrupt interior block")
    }

    static func stranded(_ base: URL) throws {
        let root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let ring = RingBuffer(stereo: true)
        ring.beginSpooling(in: directory)
        let a = signal(1, 1, .normal)
        let b = signal(1, 2, .normal)
        for _ in 0..<120 { ring.write(a, right: b, count: n) }
        let timeout = CaptureClock.now + 5
        while ring.statistics.spooled < 2 * 48_000 && CaptureClock.now < timeout { Thread.sleep(forTimeInterval: 0.01) }
        ring.endSpooling()
        let parts = directory.appendingPathComponent("Backlog")
        let before = try fm.contentsOfDirectory(atPath: parts.path)
        try check(before.count >= 2, "No durable backlog")
        try Data([0]).write(to: parts.appendingPathComponent("other.caf"))
        let exports = try RecordingRecovery.exportFiles(directory, to: base.appendingPathComponent("stranded"))
        let copies = try fm.contentsOfDirectory(at: exports[0], includingPropertiesForKeys: nil)
        try check(copies.count == before.count, "Wrong number of exported parts")
        for file in copies {
            try check(try RecordingRecovery.verify(file, fullDecode: true) == 1.0, "Invalid exported part")
            try check(fm.fileExists(atPath: parts.appendingPathComponent(file.lastPathComponent).path), "Export removed originals")
        }
        print("[PASS] exported isolated backlog without AAC, preserving originals and excluding unrelated files")
    }

    static func main() {
        do {
            let args = CommandLine.arguments
            if args.count == 6, args[1] == "--synthesize", let spec = OutputSpec(rawValue: args[3]),
               let ticks = Int(args[4]), let mode = Mode(rawValue: args[5]) {
                try writeAndKill(URL(fileURLWithPath: args[2], isDirectory: true), spec, ticks, mode)
            }
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("EV-CrashTail-\(UUID())")
            defer { try? FileManager.default.removeItem(at: base) }
            try compatibility(base)
            try damagedEdges(base)
            try variableRing(base)
            try outOfOrder(base)
            try stranded(base)
            for spec in OutputSpec.allCases {
                for ticks in [1, 2, 83] { try scenario(base, spec, ticks) }
                try scenario(base, spec, 83, .agc)
            }
            try scenario(base, .naturalStereo, 83, .mismatch)
            try scenario(base, .naturalStereo, 83, .silence)
            try scenario(base, .naturalStereo, 83, .legacyV2)
        } catch {
            fputs("[FAIL] \(error)\n", stderr)
            exit(1)
        }
    }
}
