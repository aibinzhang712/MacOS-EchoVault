import Accelerate
import AVFoundation
import Darwin
import Foundation
import os

/// Sample timestamps and interval measurements use the same host clock as Core Audio.
enum CaptureClock {
    static let sampleRate = 48_000.0
    static var now: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) * 1e-9 }
    static func frame(_ time: TimeInterval) -> Int64 { Int64((time * sampleRate).rounded()) }
}

/// One producer, one reader. Stereo samples share the same lock, timeline and read cursor.
/// Spans describe contiguous time intervals without allocating storage for silence.
final class RingBuffer: @unchecked Sendable {
    struct Statistics: Sendable {
        var lastCallback: TimeInterval = 0
        var lastFrame: TimeInterval = 0
        var lastError: TimeInterval = 0
        var received: Int64 = 0
        var failures: Int64 = 0
        var overflow: Int64 = 0
        var spooled: Int64 = 0
        var spoolUnavailable = false
        var buffered: Int = 0
        var late: Int64 = 0
        var driftTrim: Int64 = 0
        var padded: Int64 = 0
        var firstFrame: Int64?
        var endFrame: Int64?
    }

    private struct Span {
        var start: Int64
        var count: Int
    }

    let capacity: Int
    private var left: UnsafeMutablePointer<Float>
    private var right: UnsafeMutablePointer<Float>?
    private let measureLevels: Bool
    // Producers never wait on disk IO. Only the consumer and the offload
    // worker serialize the transition from memory to a verified CAF.
    private let reader = NSLock()
    private let worker = DispatchQueue(label: "com.aibinzhang.EchoVault.backlog", qos: .utility)
    private var running = false
    private var retryAt: TimeInterval = 0
    private var directory: URL?
    private var queued = 0
    private var highWater = 0
    private static let threshold = 4 * 48_000
    private static let chunk = 48_000
    private struct Part {
        let file: URL
        let start: Int64
        let length: Int
        var used = 0
        var pcm: AVAudioPCMBuffer?
    }
    private var pending: [Part] = []
    private var head = 0
    private var retiring: [(URL, Int64)] = []
    private var preserveParts = false

    private let lock = OSAllocatedUnfairLock()
    private let spans: UnsafeMutablePointer<Span>
    private let spanCapacity = 8192
    private var spanIndex = 0
    private var spanCount = 0
    private var readIndex = 0
    private var availableFrames = 0
    private var latestRMS: Float = 0
    private var stats = Statistics()
    private var driftSamples = 0

    // The emergency reserve must not be traversed or cleared by the heap
    // allocator. Anonymous mappings fault in only the pages actually touched.
    private static func reserve(_ size: Int) -> UnsafeMutablePointer<Float> {
        let bytes = size * MemoryLayout<Float>.stride
        guard let memory = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              memory != MAP_FAILED else { preconditionFailure("Cannot reserve audio buffer") }
        return memory.bindMemory(to: Float.self, capacity: size)
    }

    private func releaseStorage(_ storage: UnsafeMutablePointer<Float>?) {
        if let storage { munmap(storage, capacity * MemoryLayout<Float>.stride) }
    }

    init(capacity: Int = 48_000 * 120, stereo: Bool = false, measureLevels: Bool = true) {
        let n = max(4096, capacity)
        self.capacity = n
        self.measureLevels = measureLevels
        left = Self.reserve(n)
        right = stereo ? Self.reserve(n) : nil
        spans = .allocate(capacity: spanCapacity)
        spans.initialize(repeating: Span(start: 0, count: 0), count: spanCapacity)
    }

    deinit {
        releaseStorage(left)
        releaseStorage(right)
        spans.deinitialize(count: spanCapacity)
        spans.deallocate()
    }

    var availableToRead: Int { lock.withLock { availableFrames + queued } }
    var statistics: Statistics {
        lock.withLock {
            var result = stats
            result.buffered = availableFrames + queued
            return result
        }
    }

    func noteCallback(failed: Bool = false) {
        let now = CaptureClock.now
        lock.withLock {
            stats.lastCallback = now
            if failed {
                stats.failures += 1
                stats.lastError = now
            }
        }
    }

    /// The timestamp is the host time of the first sample. With no hardware timestamp
    /// available, consecutive writes are treated as one continuous burst.
    @discardableResult
    func write(_ source: UnsafePointer<Float>, right sourceRight: UnsafePointer<Float>? = nil,
               count: Int, at timestamp: TimeInterval? = nil) -> Int {
        guard count > 0 else { return 0 }
        let now = CaptureClock.now
        let firstTime = timestamp.flatMap { $0.isFinite && abs($0 - now) < 3600 ? $0 : nil }
        var rms: Float = 0
        if measureLevels { vDSP_rmsqv(source, 1, &rms, vDSP_Length(count)) }
        if measureLevels, let sourceRight {
            var other: Float = 0
            vDSP_rmsqv(sourceRight, 1, &other, vDSP_Length(count))
            rms = max(rms, other)
        }
        // This nonescaping critical section copies both borrowed PCM pointers
        // immediately. No pointer or mutable caller state crosses a queue boundary.
        let measured = rms
        var schedule = false
        let written = lock.withLockUnchecked {
            stats.lastCallback = now
            stats.lastFrame = now
            stats.received += Int64(count)
            let observed = firstTime.map(CaptureClock.frame) ?? stats.endFrame ?? (CaptureClock.frame(now) - Int64(count))
            var start = stats.endFrame ?? observed
            var skip = 0
            let delta = observed - start
            // Preserve actual gaps. Filter callback jitter and only correct a sustained
            // clock mismatch by one sample per callback, never by trimming writer backlog.
            if delta > 2_400 {
                start = observed
                driftSamples = 0
            } else if abs(delta) > 480 {
                let sign = delta > 0 ? 1 : -1
                driftSamples = driftSamples * sign < 0 ? sign : driftSamples + sign
                if abs(driftSamples) >= 32 {
                    driftSamples = 32 * sign
                    if sign > 0 {
                        start += 1
                    } else if count > 1 {
                        skip = 1
                        stats.driftTrim += 1
                    }
                }
            } else {
                driftSamples = 0
            }
            if stats.firstFrame == nil { stats.firstFrame = start }
            let stored = min(capacity, count - skip)
            let omitted = count - skip - stored
            start += Int64(omitted)
            stats.endFrame = start + Int64(stored)
            let overflow = max(0, availableFrames + stored - capacity)
            if overflow > 0 { consume(overflow) }
            stats.overflow += Int64(overflow + omitted)
            let tail = (spanIndex + spanCount + spanCapacity - 1) % spanCapacity
            if spanCount > 0 && spans[tail].start + Int64(spans[tail].count) == start {
                spans[tail].count += stored
            } else {
                if spanCount == spanCapacity {
                    let drop = spans[spanIndex].count
                    consume(drop)
                    stats.overflow += Int64(drop)
                }
                spans[(spanIndex + spanCount) % spanCapacity] = Span(start: start, count: stored)
                spanCount += 1
            }
            let index = (readIndex + availableFrames) % capacity
            let offset = count - stored
            copyIn(source + offset, to: left, index: index, count: stored)
            if let right { copyIn((sourceRight ?? source) + offset, to: right, index: index, count: stored) }
            availableFrames += stored
            if measureLevels { latestRMS = max(measured, latestRMS * 0.65 + measured * 0.35) }
            highWater = max(highWater, index + stored)
            if availableFrames >= Self.threshold && directory != nil && !running && now >= retryAt {
                running = true
                schedule = true
            }
            return stored
        }
        if schedule { worker.async { [weak self] in self?.offload() } }
        return written
    }

    private func copyIn(_ input: UnsafePointer<Float>, to storage: UnsafeMutablePointer<Float>,
                        index: Int, count: Int) {
        let first = min(count, capacity - index)
        (storage + index).update(from: input, count: first)
        if first < count { storage.update(from: input + first, count: count - first) }
    }

    private func copyOut(_ storage: UnsafePointer<Float>, to output: UnsafeMutablePointer<Float>, count: Int) {
        let first = min(count, capacity - readIndex)
        output.update(from: storage + readIndex, count: first)
        if first < count { (output + first).update(from: storage, count: count - first) }
    }

    /// A non-consuming look at the most recent input. No IO or allocation
    /// under this lock. The writer uses the copy for its crash recovery window.
    func snapshot(from cursor: Int64?, through end: Int64, into first: UnsafeMutablePointer<Float>,
                  right second: UnsafeMutablePointer<Float>?, maxCount: Int) -> (Int64, Int)? {
        lock.withLockUnchecked {
            var offset = 0
            let earliest = max(cursor ?? 0, end - 48_000)
            for i in 0..<spanCount {
                let span = spans[(spanIndex + i) % spanCapacity]
                let start = max(earliest, span.start)
                let stop = min(end, span.start + Int64(span.count))
                if start < stop {
                    let count = min(maxCount, Int(stop - start))
                    let index = (readIndex + offset + Int(start - span.start)) % capacity
                    func readBlock(_ source: UnsafePointer<Float>, _ dest: UnsafeMutablePointer<Float>) {
                        let head = min(count, capacity - index)
                        dest.update(from: source + index, count: head)
                        if head < count { (dest + head).update(from: source, count: count - head) }
                    }
                    readBlock(left, first)
                    if let right, let second { readBlock(right, second) }
                    return (start, count)
                }
                offset += span.count
            }
            return nil
        }
    }

    private func consume(_ count: Int) {
        var remaining = count
        while remaining > 0 {
            let n = min(remaining, spans[spanIndex].count)
            spans[spanIndex].start += Int64(n)
            spans[spanIndex].count -= n
            if spans[spanIndex].count == 0 {
                spanIndex = (spanIndex + 1) % spanCapacity
                spanCount -= 1
            }
            remaining -= n
        }
        readIndex = (readIndex + count) % capacity
        availableFrames -= count
        // In steady state reuse the same hot pages instead of eventually
        // dirtying the entire emergency reserve with a moving write cursor.
        if availableFrames == 0 { readIndex = 0 }
        else if ((readIndex >= 48_000 && availableFrames <= 12_000) ||
                 (readIndex >= Self.threshold && availableFrames <= Self.threshold)) &&
                 readIndex + availableFrames <= capacity {
            left.update(from: left + readIndex, count: availableFrames)
            if let right { right.update(from: right + readIndex, count: availableFrames) }
            readIndex = 0
        }
    }

    /// A cursor in host-clock frames lets mic and system consume the same interval,
    /// including leading silence when the other input started first.
    @discardableResult
    func read(into destination: UnsafeMutablePointer<Float>, right destinationRight: UnsafeMutablePointer<Float>? = nil,
              count: Int, zeroFillMissing: Bool = true, at cursor: Int64? = nil) -> Int {
        guard count > 0 else { return 0 }
        if zeroFillMissing {
            vDSP_vclr(destination, 1, vDSP_Length(count))
            if let destinationRight { vDSP_vclr(destinationRight, 1, vDSP_Length(count)) }
        }
        reader.lock()
        defer { reader.unlock() }
        let prior = readBacklog(destination, destinationRight, count: count, at: cursor)
        return lock.withLockUnchecked {
            var real = prior
            while spanCount > 0 && real < count {
                let span = spans[spanIndex]
                let offset: Int
                if let cursor {
                    if span.start < cursor {
                        let late = min(span.count, Int(cursor - span.start))
                        consume(late)
                        stats.late += Int64(late)
                        continue
                    }
                    offset = Int(span.start - cursor)
                    if offset >= count { break }
                } else {
                    offset = real
                }
                let n = min(span.count, count - offset)
                copyOut(left, to: destination + offset, count: n)
                if let destinationRight { copyOut(right ?? left, to: destinationRight + offset, count: n) }
                consume(n)
                real += n
            }
            if zeroFillMissing { stats.padded += Int64(count - real) }
            return real
        }
    }

    func preserveBacklog() { reader.withLock { preserveParts = true } }

    func beginSpooling(in folder: URL) {
        lock.withLock { directory = folder.appendingPathComponent("Backlog", isDirectory: true) }
    }

    // Called only with both inputs stopped, after a final read or an explicit
    // discard. A crashed process leaves standalone, playable CAFs on disk.
    func endSpooling(discard: Bool = false) {
        lock.withLock { directory = nil }
        worker.sync {}
        reader.withLock {
            if discard {
                for item in pending.dropFirst(head) { try? FileManager.default.removeItem(at: item.file) }
            }
            if !preserveParts || discard {
                for item in retiring { try? FileManager.default.removeItem(at: item.0) }
            }
            preserveParts = false
            pending.removeAll()
            retiring.removeAll()
            head = 0
            lock.withLockUnchecked {
                queued = 0
                if highWater > 96_000 {
                    releaseStorage(left)
                    left = Self.reserve(capacity)
                    if right != nil {
                        releaseStorage(right)
                        right = Self.reserve(capacity)
                    }
                    availableFrames = 0
                    readIndex = 0
                    spanIndex = 0
                    spanCount = 0
                }
                highWater = 0
            }
        }
    }

    /// Offload only old, contiguous spans. File work, including playback
    /// verification, runs outside both critical sections. If the writer catches
    /// up before commit, its original samples win and we drop the duplicate.
    private func offload() {
        let stereo = right != nil
        let fm = FileManager.default
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: stereo ? 2 : 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Self.chunk)),
              let channels = buffer.floatChannelData else { failOffload(); return }
        while true {
            let snapshot: (URL, Int64, Int)? = lock.withLockUnchecked {
                guard let directory, availableFrames >= Self.threshold, spanCount > 0 else {
                    running = false
                    return nil
                }
                let oldest = spans[spanIndex]
                let size = min(Self.chunk, oldest.count)
                copyOut(left, to: channels[0], count: size)
                if let right { copyOut(right, to: channels[1], count: size) }
                return (directory, oldest.start, size)
            }
            guard let (folder, start, length) = snapshot else { return }
            let track = stereo ? "system" : "mic"
            let file = folder.appendingPathComponent("\(track)-\(start)-\(UUID()).caf")
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                var info = stat(), space = statfs()
                guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                      statfs(folder.path, &space) == 0,
                      UInt64(space.f_bavail) * UInt64(space.f_bsize) > 128 * 1_048_576 else {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                buffer.frameLength = AVAudioFrameCount(length)
                var settings = format.settings
                settings[AVLinearPCMIsNonInterleaved] = false
                let output = try AVAudioFile(forWriting: file, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                try output.write(from: buffer)
                output.close()
                let check = try AVAudioFile(forReading: file)
                guard check.length == length, check.processingFormat == format,
                      let decoded = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)),
                      let data = decoded.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
                try Self.fill(decoded, from: check, length: length)
                for channel in 0..<Int(format.channelCount) {
                    guard memcmp(data[channel], channels[channel], length * MemoryLayout<Float>.stride) == 0
                    else { throw CocoaError(.fileReadCorruptFile) }
                }
            } catch {
                try? fm.removeItem(at: file)
                failOffload()
                return
            }
            let committed = reader.withLock {
                let moved = lock.withLockUnchecked {
                    guard directory == folder, spanCount > 0, spans[spanIndex].start == start,
                          spans[spanIndex].count >= length else { return false }
                    consume(length)
                    queued += length
                    stats.spoolUnavailable = false
                    stats.spooled += Int64(length)
                    return true
                }
                if moved { pending.append(Part(file: file, start: start, length: length)) }
                return moved
            }
            if !committed { try? fm.removeItem(at: file) }
        }
    }

    private func failOffload() {
        lock.withLock {
            running = false
            stats.spoolUnavailable = true
            retryAt = CaptureClock.now + 5
        }
    }

    private static func fill(_ pcm: AVAudioPCMBuffer, from file: AVAudioFile, length: Int) throws {
        try file.read(into: pcm, frameCount: AVAudioFrameCount(length))
        // Core Audio can return fewer frames than requested even for float PCM.
        while pcm.frameLength < length {
            let remaining = AVAudioFrameCount(length) - pcm.frameLength
            guard let extra = AVAudioPCMBuffer(pcmFormat: pcm.format, frameCapacity: remaining),
                  let dst = pcm.floatChannelData, let src = extra.floatChannelData
            else { throw CocoaError(.fileReadCorruptFile) }
            try file.read(into: extra, frameCount: remaining)
            guard extra.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
            for c in 0..<Int(pcm.format.channelCount) {
                dst[c].advanced(by: Int(pcm.frameLength)).update(from: src[c], count: Int(extra.frameLength))
            }
            pcm.frameLength += extra.frameLength
        }
    }

    private func readBacklog(_ first: UnsafeMutablePointer<Float>, _ second: UnsafeMutablePointer<Float>?,
                             count: Int, at cursor: Int64?) -> Int {
        guard head < pending.count || !retiring.isEmpty else { return 0 }
        if let cursor, !preserveParts {
            while let item = retiring.first, item.1 + 96_000 <= cursor {
                try? FileManager.default.removeItem(at: item.0)
                retiring.removeFirst()
            }
        }
        var total = 0
        while head < pending.count && total < count {
            let start = pending[head].start
            let length = pending[head].length
            let file = pending[head].file
            let used = pending[head].used
            let skip = cursor.map { min(length - used, max(0, Int($0 - start) - used)) } ?? 0
            let offset = cursor.map { max(0, Int(start - $0) + used + skip) } ?? total
            guard offset < count else { break }
            let amount = min(length - used - skip, count - offset)
            var copied = 0
            if amount > 0 {
                do {
                    if pending[head].pcm == nil {
                        let input = try AVAudioFile(forReading: file)
                        guard input.length == length, input.processingFormat.channelCount == (right == nil ? 1 : 2),
                              let pcm = AVAudioPCMBuffer(pcmFormat: input.processingFormat,
                                                        frameCapacity: AVAudioFrameCount(length))
                        else { throw CocoaError(.fileReadCorruptFile) }
                        try Self.fill(pcm, from: input, length: length)
                        pending[head].pcm = pcm
                    }
                    guard let src = pending[head].pcm?.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
                    first.advanced(by: offset).update(from: src[0] + used + skip, count: amount)
                    second?.advanced(by: offset).update(from: src[right == nil ? 0 : 1] + used + skip, count: amount)
                    copied = amount
                } catch {
                    preserveParts = true
                    lock.withLock { stats.failures += 1 }
                }
            }
            pending[head].used += skip + amount
            total += copied
            let missing = amount - copied
            lock.withLock {
                queued -= skip + amount
                stats.late += Int64(skip)
                stats.overflow += Int64(missing)
            }
            if pending[head].used == length {
                pending[head].pcm = nil
                if amount == copied { retiring.append((file, start + Int64(length))) }
                head += 1
                if head >= 64 { pending.removeFirst(head); head = 0 }
            }
        }
        return total
    }

    func reset() {
        endSpooling()
        lock.withLock {
            spanIndex = 0
            spanCount = 0
            readIndex = 0
            availableFrames = 0
            latestRMS = 0
            stats = Statistics()
            driftSamples = 0
            retryAt = 0
        }
    }

    func consumeLatestRMS() -> Float {
        lock.withLock {
            defer { latestRMS *= 0.55 }
            return latestRMS
        }
    }
}
