import AVFoundation
import CryptoKit
import Compression
import Accelerate
import Darwin
import Foundation

/// Small, bounded write-ahead window for the alignment and AAC encoder delays.
/// Writer queue only. Never do file IO, hashing or allocations on an input callback.
/// Records are independently authenticated so a torn write cannot invalidate its neighbors.
final class CrashTail {
    static let name = "recent.pcm"
    static let maxBlock = 4_096
    private static let slots = 28
    private static let oldSize = 48 + 8192 * 4
    private static let previousMagic: UInt64 = 0x45565F50434D3032
    private static let magic: UInt64 = 0x45565F50434D3033
    // Two disjoint byte rings. Over two seconds of uncompressed audio per
    // channel before framing, leaving room for the last second across wrap.
    private static let lane = 192 * 1024
    private static func region(_ track: Int) -> Range<Int> {
        track == 0 ? header..<(header + lane) : (header + lane)..<(header + lane * 3)
    }
    private static let prefix = 24
    private static let capacity = prefix + maxBlock * 4 + 32
    private static let header = 64
    private static func slot(_ track: Int) -> Int { 48 + maxBlock * 2 * (track + 1) }
    private static func address(_ track: Int, _ index: Int) -> Int {
        header + (slot(0) + slot(1)) * index + (track == 1 ? slot(0) : 0)
    }
    private var next = [0, 0]
    private let fd: Int32
    private let session: String
    private var lastSync = ProcessInfo.processInfo.systemUptime
    private var started = false
    private let raw = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    private let packed = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    private let scaled = UnsafeMutablePointer<Float>.allocate(capacity: maxBlock)
    private let scratch = UnsafeMutableRawPointer.allocate(byteCount: compression_encode_scratch_buffer_size(COMPRESSION_LZ4_RAW), alignment: 16)

    init?(directory: URL) {
        session = directory.lastPathComponent
        let path = directory.appendingPathComponent(Self.name).path
        fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd < 0 { return nil }
    }

    deinit {
        raw.deallocate()
        packed.deallocate()
        scratch.deallocate()
        scaled.deallocate()
        if fd >= 0 { close(fd) }
    }

    private func write(_ ptr: UnsafeRawPointer, bytes: Int, offset: Int) -> Bool {
        var done = 0
        while done < bytes {
            let n = pwrite(fd, ptr.advanced(by: done), bytes - done, off_t(offset + done))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return false }
            done += n
        }
        return true
    }

    // Bind the media clock to the recording directory. Without a valid anchor
    // the bytes may be manually recovered but are never automatically spliced.
    func begin(at origin: Int64) -> Bool {
        if started { return true }
        raw.storeBytes(of: Self.magic, as: UInt64.self)
        raw.storeBytes(of: origin, toByteOffset: 8, as: Int64.self)
        let tag = SHA256.hash(data: Data(session.utf8))
        tag.withUnsafeBytes { (raw + 16).copyMemory(from: $0.baseAddress!, byteCount: 16) }
        let hash = SHA256.hash(data: UnsafeRawBufferPointer(start: raw, count: 32))
        hash.withUnsafeBytes { (raw + 32).copyMemory(from: $0.baseAddress!, byteCount: 32) }
        started = write(raw, bytes: Self.header, offset: 0)
        return started
    }

    func save(start: Int64, count: Int, first: UnsafePointer<Float>, second: UnsafePointer<Float>?) -> Bool {
        if count > Self.maxBlock {
            guard count <= 8192 else { return false }
            return save(start: start, count: Self.maxBlock, first: first, second: second) &&
                save(start: start + Int64(Self.maxBlock), count: count - Self.maxBlock,
                     first: first + Self.maxBlock, second: second?.advanced(by: Self.maxBlock))
        }
        guard count > 0, started || begin(at: -1) else { return false }
        let track = second == nil ? 0 : 1
        let bytes = count * (track + 1) * 2
        let pcm = (raw + Self.prefix).assumingMemoryBound(to: Int16.self)
        let n = vDSP_Length(count)
        func quantize(_ source: UnsafePointer<Float>, into target: UnsafeMutablePointer<Int16>) {
            var one: Float = 1, negative: Float = -1, scale: Float = 32767
            vDSP_vclip(source, 1, &negative, &one, scaled, 1, n)
            vDSP_vsmul(scaled, 1, &scale, scaled, 1, n)
            vDSP_vfix16(scaled, 1, target, 1, n)
        }
        quantize(first, into: pcm)
        if let second { quantize(second, into: pcm + count) }
        // Positive length = LZ4, negative = lossless delta packing, zero = PCM.
        // Always keep the original 16-bit precision, including quiet samples.
        let target = (packed + Self.prefix).assumingMemoryBound(to: UInt8.self)
        var encoded = compression_encode_buffer(target, bytes * 7 / 10,
            (raw + Self.prefix).assumingMemoryBound(to: UInt8.self), bytes, scratch, COMPRESSION_LZ4_RAW)
        if encoded == 0 {
            encoded = -Self.pack(pcm, samples: bytes / 2, into: target)
        }
        let ptr = encoded == 0 ? raw : packed
        let size = Self.prefix + (encoded == 0 ? bytes : abs(encoded))
        ptr.storeBytes(of: Self.magic, as: UInt64.self)
        ptr.storeBytes(of: start, toByteOffset: 8, as: Int64.self)
        ptr.storeBytes(of: Int32(count), toByteOffset: 16, as: Int32.self)
        ptr.storeBytes(of: Int32(encoded), toByteOffset: 20, as: Int32.self)
        let hash = SHA256.hash(data: UnsafeRawBufferPointer(start: ptr, count: size))
        hash.withUnsafeBytes { (ptr + size).copyMemory(from: $0.baseAddress!, byteCount: 32) }
        let range = Self.region(track)
        let length = size + 32
        var offset = next[track]
        if offset + length > range.count { offset = 0 }
        guard write(ptr, bytes: length, offset: range.lowerBound + offset) else { return false }
        next[track] = (offset + length + 15) & ~15
        return true
    }

    // Encode groups of up to 64 first differences. Wrapping subtraction and
    // addition are exact inverses even at the two ends of the Int16 range.
    private static func pack(_ input: UnsafePointer<Int16>, samples: Int,
                             into output: UnsafeMutablePointer<UInt8>) -> Int {
        var previous: Int16 = 0
        var cursor = 0
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 64) { tmp in
            let codes = tmp.baseAddress!
            for begin in stride(from: 0, to: samples, by: 64) {
                let count = min(64, samples - begin)
                var mask: UInt16 = 0
                for j in 0..<count {
                    let current = input[begin + j]
                    let delta = current &- previous
                    let value = UInt16(bitPattern: (delta &<< 1) ^ (delta &>> 15))
                    previous = current
                    codes[j] = value
                    mask |= value
                }
                let width = 16 - mask.leadingZeroBitCount
                guard cursor + 1 + (count * width + 7) / 8 < samples * 2 else { return 0 }
                output[cursor] = UInt8(width)
                cursor += 1
                var word: UInt32 = 0
                var used = 0
                for j in 0..<count {
                    word |= UInt32(codes[j]) &<< used
                    used += width
                    while used >= 8 {
                        output[cursor] = UInt8(truncatingIfNeeded: word)
                        cursor += 1
                        word &>>= 8
                        used -= 8
                    }
                }
                if used > 0 {
                    output[cursor] = UInt8(truncatingIfNeeded: word)
                    cursor += 1
                }
            }
            return cursor
        }
    }

    private static func unpack(_ payload: Data, bytes: Int) -> Data? {
        var decoded = Data(count: bytes)
        let valid = decoded.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
            var previous: Int16 = 0
            var cursor = 0
            for begin in stride(from: 0, to: bytes / 2, by: 64) {
                guard cursor < payload.count else { return false }
                let width = Int(payload[cursor])
                cursor += 1
                let count = min(64, bytes / 2 - begin)
                guard width <= 16, cursor + (count * width + 7) / 8 <= payload.count else { return false }
                let mask = (UInt32(1) << width) - 1
                var word: UInt32 = 0
                var used = 0
                for j in 0..<count {
                    while used < width {
                        word |= UInt32(payload[cursor]) << used
                        cursor += 1
                        used += 8
                    }
                    let value = UInt16(word & mask)
                    let delta = Int16(bitPattern: (value >> 1) ^ (0 &- (value & 1)))
                    previous &+= delta
                    dest.storeBytes(of: previous, toByteOffset: 2 * (begin + j), as: Int16.self)
                    word >>= width
                    used -= width
                }
            }
            return cursor == payload.count
        }
        return valid ? decoded : nil
    }

    func checkpoint() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSync >= 1 else { return true }
        while fsync(fd) != 0 {
            if errno != EINTR { return false }
        }
        lastSync = now
        return true
    }

    struct Window {
        let tracks: [[Float]]
        let offset48: Int64?
    }

    static func window(in directory: URL) throws -> Window? {
        let input = directory.appendingPathComponent(name)
        let identity = try RecordingFileIdentity(input)
        guard identity.size > 0, identity.size <= Int64(slots * 2 * oldSize) else { return nil }
        let data = try Data(contentsOf: input)
        guard data.count >= 16 else { return nil }
        let version = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        var anchor: Int64?
        if version == magic || version == previousMagic, data.count >= header,
           SHA256.hash(data: data[0..<32]).elementsEqual(data[32..<64]),
           SHA256.hash(data: Data(directory.lastPathComponent.utf8)).prefix(16).elementsEqual(data[16..<32]) {
            let origin = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: Int64.self) }
            if origin >= 0 { anchor = origin }
        }
        if let samples = decodeWindow(data, version: version, anchor: anchor) { return samples }
        // A torn identifier may even look like another version. Independently
        // verified records can still be exported, never automatically spliced.
        guard anchor == nil else { return nil }
        for other in [magic, previousMagic] where other != version {
            if let samples = decodeWindow(data, version: other, anchor: nil) { return samples }
        }
        return nil
    }

    private static func decodeWindow(_ data: Data, version: UInt64, anchor: Int64?) -> Window? {
        let dense = version == magic
        let modern = dense || version == previousMagic
        var blocks: [Block] = []
        var damaged = [Range<Int64>]()
        // Look for every aligned record independently. A partial overwrite,
        // invalid size or unused bytes at the wrap boundary cannot hide a later one.
        let positions: [(Int, Int)] = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [(Int, Int)] in
            if dense {
                return stride(from: header, through: min(raw.count, region(1).upperBound) - prefix, by: 16)
                    .compactMap { offset in
                        guard raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self) == magic else { return nil }
                        return (offset, offset < region(1).lowerBound ? 0 : 1)
                    }
            }
            return (0..<(slots * 2)).map { i in
                (modern ? address(i % 2, i / 2) : i * oldSize, i % 2)
            }
        }
        for (base, track) in positions {
            let fields = base + (dense ? 8 : 0)
            guard fields + 16 <= data.count else { break }
            let start = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: fields, as: Int64.self) }
            let count = data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: fields + 8, as: Int32.self)) }
            let size = data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: fields + 12, as: Int32.self)) }
            guard count > 0, count <= (modern ? maxBlock : 8192), start >= 0, start < Int64.max - 8192 else { continue }
            let bytes = count * (track + 1) * 2
            guard (dense || size >= 0), abs(size) <= bytes, modern || size == 0 else {
                damaged.append(start..<(start + Int64(count)))
                continue
            }
            let end = fields + 16 + (size == 0 ? bytes : abs(size))
            guard end + 32 <= data.count, !dense || end + 32 <= region(track).upperBound,
                  SHA256.hash(data: data[base..<end]).elementsEqual(data[end..<end+32]) else {
                damaged.append(start..<(start + Int64(count)))
                continue
            }
            blocks.append(Block(start: start, count: count, track: track, encodedSize: size, payload: fields+16..<end))
        }
        guard let first = blocks.map(\.start).min(), let last = blocks.map(\.end).max() else { return nil }
        let origin = max(first, last - 48_000)
        let length = Int(last - origin)
        guard length > 0 else { return nil }
        var tracks = Array(repeating: [Float](repeating: 0, count: length), count: 3)
        var next = [origin, origin]
        // A known corrupt final callback (including both tracks at once) must
        // not pass as normal timestamp skew. Ignore stale bytes from older laps.
        var continuous = !damaged.contains { $0.upperBound > origin && $0.lowerBound <= last }
        for block in blocks.sorted(by: { $0.start < $1.start }) where block.end > origin {
            // Tiny silent records can span minutes. Decode only the final second,
            // one block at a time, after verifying the stored record boundaries.
            let size = block.encodedSize
            let bytes = block.count * (block.track + 1) * 2
            var payload = data.subdata(in: block.payload)
            if size < 0 {
                guard let decoded = unpack(payload, bytes: bytes) else { continuous = false; continue }
                payload = decoded
            } else if size > 0 {
                var decoded = Data(count: bytes)
                let n = decoded.withUnsafeMutableBytes { dest in
                    payload.withUnsafeBytes { src in
                        compression_decode_buffer(dest.bindMemory(to: UInt8.self).baseAddress!, bytes,
                            src.bindMemory(to: UInt8.self).baseAddress!, size, nil, COMPRESSION_LZ4_RAW)
                    }
                }
                guard n == bytes else { continuous = false; continue }
                payload = decoded
            }
            let skip = max(0, Int(origin - block.start))
            if next[block.track] != block.start + Int64(skip) {
                // The first callbacks can have different host timestamps.
                if next[block.track] != origin || block.start - origin > 4_800 { continuous = false }
            }
            next[block.track] = block.end
            let offset = Int(block.start - origin)
            payload.withUnsafeBytes { raw in
                for c in 0...block.track {
                    for i in skip..<block.count {
                        let value = raw.loadUnaligned(fromByteOffset: (c * block.count + i) * 2, as: Int16.self)
                        tracks[block.track + c][offset + i] = Float(value) / 32767
                    }
                }
            }
        }
        let aligned = continuous && next.allSatisfy { $0 > origin && last - $0 <= 4_800 }
        let offset = anchor.flatMap { aligned && origin >= $0 ? origin - $0 : nil }
        return Window(tracks: tracks, offset48: offset)
    }

    private struct Block {
        var start: Int64
        var count: Int
        var track: Int
        var encodedSize: Int
        var payload: Range<Int>
        var end: Int64 { start + Int64(count) }
    }

    /// Materialize only interrupted sessions. Never splice an uncertain
    /// boundary into the primary recording or replace an existing failure CAF.
    static func playable(in directory: URL) -> URL? {
        for name in ["tail.caf", "journal.caf"] {
            let file = directory.appendingPathComponent(name)
            guard (try? RecordingFileIdentity(file)) != nil,
                  let audio = try? AVAudioFile(forReading: file),
                  audio.fileFormat.channelCount == 3, audio.fileFormat.sampleRate == 48_000,
                  (try? RecordingRecovery.verify(file, fullDecode: true)) != nil else { continue }
            return file
        }
        return nil
    }

    static func restore(in directory: URL, to destination: URL? = nil) throws {
        let input = directory.appendingPathComponent(name)
        let fm = FileManager.default
        guard fm.fileExists(atPath: input.path) else { return }
        var output = destination ?? directory.appendingPathComponent("tail.caf")
        if destination == nil {
            guard playable(in: directory) == nil else { return }
            // Preserve any partial CAF for inspection, even if it cannot be decoded.
            if fm.fileExists(atPath: output.path) { output = directory.appendingPathComponent("journal.caf") }
        }
        guard !fm.fileExists(atPath: output.path) else { throw RecoveryError.fileChanged }
        guard let samples = try window(in: directory) else { return }
        let length = samples.tracks[0].count
        guard length > 0, let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3)
        else { return }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: true, channelLayout: layout)
        let stage = output.deletingLastPathComponent().appendingPathComponent(".recover-\(UUID()).caf")
        defer { try? fm.removeItem(at: stage) }
        let file = try AVAudioFile(forWriting: stage, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(length)),
              let channels = pcm.floatChannelData else { throw RecoveryError.unreadable }
        pcm.frameLength = AVAudioFrameCount(length)
        for c in 0..<3 { channels[c].update(from: samples.tracks[c], count: length) }
        try file.write(from: pcm)
        file.close()
        try RecordingRecovery.syncFile(stage)
        _ = try RecordingRecovery.verify(stage, fullDecode: true)
        try fm.moveItem(at: stage, to: output)
    }
}
