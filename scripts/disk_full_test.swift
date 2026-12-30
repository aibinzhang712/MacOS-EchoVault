// Build with -D AUDIO_INTEGRITY and the in-memory lifecycle fixtures.
// This executable refuses to run unless the caller provides the marked,
// dedicated HFS+ fault volume. Never substitute a local directory.
import AVFoundation
import Darwin
import Foundation

@main
enum DiskFullTest {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }
    static let fm = FileManager.default
    static let mib = 1_048_576
    static let step = 4_800
    static let rate = 48_000.0
    static let warmup = 40
    static let volumeName = "EV_Fault_Test_291"

    static func require(_ valid: Bool, _ message: String) throws {
        if !valid { throw Failure(message) }
    }

    static func info(_ fd: Int32) throws -> stat {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw Failure("Cannot verify descriptor") }
        return value
    }

    static func device(_ directory: URL) throws -> dev_t {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure("Cannot identify comparison filesystem") }
        defer { close(fd) }
        return try info(fd).st_dev
    }

    static func verifyVolume(_ root: URL, fd: Int32) throws -> dev_t {
        let identified = try info(fd)
        let dev = identified.st_dev
        try require(try device(URL(fileURLWithPath: "/")) != dev, "Refusing system volume")
        try require(try device(fm.temporaryDirectory) != dev, "Refusing temporary volume")
        try require(try device(root.deletingLastPathComponent()) != dev, "Not a mount root")
        try require(try device(root) == dev, "Mount changed")
        let values = try root.resourceValues(forKeys: [.volumeNameKey])
        try require(values.volumeName == volumeName, "Expected exact volume name " + volumeName)
        var fs = statfs()
        try require(fstatfs(fd, &fs) == 0, "Cannot read filesystem limits")
        let type = withUnsafeBytes(of: &fs.f_fstypename) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        try require(type == "hfs", "Expected HFS+ test image")
        let size = UInt64(fs.f_blocks).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        try require(!size.overflow && size.partialValue > 0 && size.partialValue < UInt64(100 * mib),
                    "Unsafe filesystem size")
        let sentinel = openat(fd, ".echovault-test-volume", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard sentinel >= 0 else { throw Failure("Missing explicit test volume marker") }
        defer { close(sentinel) }
        let marker = try info(sentinel)
        try require(marker.st_dev == dev && (marker.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                    "Marker must be a regular file on the test volume")
        return dev
    }

    static func available(_ fd: Int32) throws -> UInt64 {
        var fs = statfs()
        try require(fstatfs(fd, &fs) == 0, "Cannot inspect remaining space")
        return UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
    }

    // The only bulk writes in this program use a brand-new descriptor opened
    // relative to the verified workspace. The upper bound is intentionally
    // lower than 80 MiB to leave room in the test budget for audio and metadata.
    static func exhaust(_ fd: Int32, device dev: dev_t) throws {
        let file = try info(fd)
        try require(file.st_dev == dev && file.st_size == 0 && file.st_nlink == 1 &&
                    (file.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), "Unexpected filler descriptor")
        let cap = 72 * mib
        let bytes = [UInt8](repeating: 0xAD, count: 256 * 1024)
        var total = 0
        var chunk = bytes.count
        var diskFull = false
        while total < cap {
            let count = min(chunk, cap - total)
            let n = bytes.withUnsafeBytes { raw in Darwin.write(fd, raw.baseAddress!, count) }
            if n > 0 { total += n; continue }
            if n < 0 && errno == EINTR { continue }
            guard n < 0 && errno == ENOSPC else { throw Failure("Unexpected fill error \(errno)") }
            if chunk > 512 { chunk = max(512, chunk / 8); continue }
            diskFull = true
            break
        }
        try require(diskFull && total > 0 && total <= cap, "ENOSPC not reached within the bounded allocation")
        print("[PASS] Genuine ENOSPC on the marked HFS+ test volume, filler \(total) bytes")
    }

    static func tone(_ marker: Int, channel: Int) -> [Float] {
        let frequency = 270 + (marker * 17 % 401) * 4 + channel * 2_000
        let phase = 2 * Double.pi * Double(frequency) / rate
        return (0..<step).map { Float(0.21 * sin(Double($0) * phase)) }
    }

    static func push(_ marker: Int, pipe: WriterPipelineState, writer: AudioFileArchiver) -> Error? {
        let mic = tone(marker, channel: 0)
        let left = tone(marker, channel: 1)
        let right = tone(marker, channel: 2)
        let start: TimeInterval? = marker == 0 ? CaptureClock.now - 0.1 : nil
        pipe.micRingBuffer.write(mic, count: step, at: start)
        pipe.systemRingBuffer.write(left, right: right, count: step, at: start)
        return writer.writerQueue.sync { pipe.drain(into: writer, final: true).error }
    }

    static func verifyTail(_ url: URL, markers: Range<Int>) throws {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        try require(file.fileFormat.channelCount == 3 && file.fileFormat.sampleRate == rate &&
                    file.length == Int64(markers.count * step), "Invalid tail length or channel format")
        guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(step)),
              let samples = pcm.floatChannelData else { throw Failure("No tail PCM") }
        for marker in markers {
            try file.read(into: pcm, frameCount: AVAudioFrameCount(step))
            try require(Int(pcm.frameLength) == step, "Truncated tail marker \(marker)")
            for channel in 0..<3 {
                let reference = tone(marker, channel: channel)
                for i in 0..<step where abs(samples[channel][i] - reference[i]) > 0.000_01 ||
                    !samples[channel][i].isFinite {
                    throw Failure("Tail mismatch at marker \(marker), channel \(channel), frame \(i)")
                }
            }
        }
    }

    static func verifyMain(_ url: URL) throws {
        let duration = try RecordingRecovery.verify(url, fullDecode: true)
        try require(duration >= Double(warmup * step) / rate - 0.25, "Initial recording not recovered")
        let file = try AVAudioFile(forReading: url)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384),
              let samples = pcm.floatChannelData else { throw Failure("No primary PCM") }
        try file.read(into: pcm)
        for channel in 0..<2 {
            let values = UnsafeBufferPointer(start: samples[channel], count: Int(pcm.frameLength))
            try require(values.contains { abs($0) > 0.08 }, "Unexpected silence on primary channel \(channel)")
        }
    }

    static func exercise(_ work: URL, fd: Int32, device dev: dev_t) throws {
        let recovery = work.appendingPathComponent("Recovery", isDirectory: true)
        let archive = work.appendingPathComponent("Local", isDirectory: true)
        let writer = AudioFileArchiver(recoveryRoot: recovery)
        let pipe = WriterPipelineState()
        pipe.resetForNewSession(smartAGC: false, builtInSpeaker: false)
        let stream = try writer.beginSession(spec: .naturalStereo)
        pipe.attachTail(to: stream)
        let session = stream.deletingLastPathComponent()
        try require(try device(session) == dev, "Temporary audio escaped test volume")
        for marker in 0..<warmup {
            if let error = push(marker, pipe: pipe, writer: writer) { throw error }
        }
        // Give the asynchronous best-effort reserve time to complete.
        Thread.sleep(forTimeInterval: 0.3)
        let stranded = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stranded, withIntermediateDirectories: true)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("EV-Rescue-\(UUID())")
        defer { try? FileManager.default.removeItem(at: target) }
        let broken = stranded.appendingPathComponent("tail.caf")
        try Data([1, 2, 3]).write(to: broken)
        do {
            guard let journal = CrashTail(directory: stranded),
                  journal.save(start: 0, count: step, first: tone(0, channel: 0), second: nil),
                  journal.save(start: 0, count: step, first: tone(0, channel: 1), second: tone(0, channel: 2))
                else { throw Failure("Failed to seed stranded journal") }
        }
        let fillerName = "bounded-filler.bin"
        let filler = openat(fd, fillerName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_SYNC, 0o600)
        guard filler >= 0 else { throw Failure("Cannot create dedicated filler") }
        var held = true
        defer {
            if held { close(filler); _ = unlinkat(fd, fillerName, 0) }
        }
        try exhaust(filler, device: dev)
        let fullBytes = try available(fd)
        try require(fullBytes == 0, "Source disk must remain full")
        let exported = try RecordingRecovery.exportUnclassified(stranded, to: target)
        try require(try device(exported.deletingLastPathComponent()) != dev && available(fd) == 0, "Export used the full source disk")
        try require(try Data(contentsOf: broken) == Data([1, 2, 3]), "Damaged CAF was overwritten")
        let audio = try AVAudioFile(forReading: exported)
        guard audio.fileFormat.channelCount == 3, audio.length == Int64(step),
              let sample = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(step)),
              let data = sample.floatChannelData else { throw Failure("Invalid rescued journal") }
        try audio.read(into: sample)
        try require(Int(sample.frameLength) == step, "Rescued journal incomplete")
        for c in 0..<3 {
            let expected = tone(0, channel: c)
            for i in 0..<step {
                try require(abs(data[c][i] - expected[i]) < 0.000032, "Bad journal sample")
            }
        }
        print("[PASS] 0-byte-free source, corrupt CAF, only PCM available, complete three-channel rescue to another volume")
        var failureMarker: Int?
        for marker in warmup..<(warmup + 300) {
            if let error = push(marker, pipe: pipe, writer: writer) {
                failureMarker = marker
                let ns = error as NSError
                print("[PASS] Writer returned \(ns.domain) \(ns.code) at marker \(marker), free bytes before \(fullBytes), after \(try available(fd))")
                break
            }
        }
        guard let first = failureMarker else { throw Failure("Actual writer never returned a write failure") }
        let end = first + 13
        for marker in (first + 1)..<end {
            if let error = push(marker, pipe: pipe, writer: writer) { throw error }
        }
        writer.writerQueue.sync { pipe.finishReport(writer) }
        // The filler remains open while the fallback writes and closes. No
        // artificial free capacity is introduced before the rescue is checked.
        let finalized = writer.finalizeTempFile()
        let tail = session.appendingPathComponent("tail.caf")
        try verifyTail(tail, markers: first..<end)
        print("[PASS] Exact 48 kHz three-channel PCM, failed block and 12 follow-up markers")
        if let finalized {
            try require(writer.warning(for: finalized)?.contains("CAF") == true, "Missing partial warning")
            writer.release(finalized)
        }
        close(filler)
        held = false
        try require(unlinkat(fd, fillerName, 0) == 0, "Could not release filler")
        let next = AudioFileArchiver(recoveryRoot: recovery)
        guard let item = try next.recoverSingle(in: session) else { throw Failure("Recovery lease unavailable") }
        try require(item.warning?.contains("CAF") == true, "Warning not durable across archiver restart")
        try verifyMain(item.url)
        let main = try next.quickSaveFile(at: item.url, to: archive, topic: "disk-full", recordingDate: item.recordingDate)
        try verifyMain(main)
        let keep = recovery.appendingPathComponent("原始录音保留").appendingPathComponent(session.lastPathComponent)
        try verifyTail(keep.appendingPathExtension("caf"), markers: first..<end)
        try require(try RecordingFileIdentity(keep.appendingPathExtension("aac")).size > 0, "Original AAC not retained")
        try require(try RecordingFileIdentity(keep.appendingPathExtension("json")).size > 0, "Missing warning receipt")
        var issues = 0
        let pending = try next.recoverRecordings(onFailure: { _ in issues += 1 })
        try require(pending.isEmpty && issues == 0, "Completed recovery was replayed")
        print("[PASS] Restart recovery, playable primary, persisted warning, original AAC + CAF, no duplicate")

        pipe.resetForNewSession(smartAGC: false, builtInSpeaker: false)
        _ = try next.beginSession(spec: .naturalStereo)
        for marker in 0..<warmup {
            if let error = push(marker, pipe: pipe, writer: next) { throw error }
        }
        next.writerQueue.sync { pipe.finishReport(next) }
        guard let healthy = next.finalizeTempFile() else { throw Failure("New session could not finalize") }
        try require(next.warning(for: healthy) == nil, "Stale disk failure leaked to next recording")
        try verifyMain(healthy)
        try next.discardFile(at: healthy).get()
        print("[PASS] Clean new recording after free capacity was restored")
    }

    static func run() throws {
        guard let path = ProcessInfo.processInfo.environment["EV_TEST_SECOND_VOLUME"], path.hasPrefix("/") else {
            throw Failure("An explicit absolute EV_TEST_SECOND_VOLUME mount is required")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let volume = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard volume >= 0 else { throw Failure("Cannot open test mount") }
        defer { close(volume) }
        let dev = try verifyVolume(root, fd: volume)
        let name = "echovault-fault-" + UUID().uuidString
        try require(mkdirat(volume, name, 0o700) == 0, "Cannot create exclusive workspace")
        let work = root.appendingPathComponent(name, isDirectory: true)
        let fd = openat(volume, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure("Cannot bind workspace") }
        defer { close(fd) }
        let pinned = try info(fd)
        try require(pinned.st_dev == dev, "Workspace changed devices")
        defer {
            var current = stat()
            if lstat(work.path, &current) == 0 && current.st_dev == pinned.st_dev && current.st_ino == pinned.st_ino {
                try? fm.removeItem(at: work)
            }
        }
        try require(try verifyVolume(root, fd: volume) == dev, "Test volume changed")
        try exercise(work, fd: fd, device: dev)
    }

    static func main() {
        do { try run() }
        catch {
            fputs("[FAIL] disk full: \(error)\n", stderr)
            exit(1)
        }
    }
}
