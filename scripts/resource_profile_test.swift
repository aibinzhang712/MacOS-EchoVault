// Compile with -D AUDIO_INTEGRITY and the lifecycle fixtures. No input device,
// UI, user recordings or preferences are required. Compare separate processes.
import AVFoundation
import Darwin
import Foundation

@main
enum ResourceProfile {
    static let realTime = CommandLine.arguments.contains("--realtime")
    static let seconds = realTime ? 30 : 120
    static let frames = 2_400
    static let ticksPerSecond = 20
    static let rate = 48_000
    static let pauseUS: useconds_t = realTime ? 50_000 : CommandLine.arguments.contains("--continuous") ? 0 : 2_000

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    // CPU times are from getrusage, independent of the architecture's Mach
    // timebase. IO is charged to this process by macOS, excluding afconvert.
    struct Snapshot {
        let time: Double
        let instructions, cycles: UInt64
        let user, kernel, childUser, childKernel: Int64
        let rss, footprint, peakFootprint, diskRead, diskWritten: UInt64

        init() throws {
            var own = rusage(), children = rusage(), info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
                }
            }
            guard status == 0, getrusage(RUSAGE_SELF, &own) == 0,
                  getrusage(RUSAGE_CHILDREN, &children) == 0 else {
                throw Failure("Unable to read process resource counters, errno \(errno)")
            }
            func us(_ t: timeval) -> Int64 { Int64(t.tv_sec) * 1_000_000 + Int64(t.tv_usec) }
            time = CaptureClock.now
            user = us(own.ru_utime)
            kernel = us(own.ru_stime)
            childUser = us(children.ru_utime)
            childKernel = us(children.ru_stime)
            rss = info.ri_resident_size
            footprint = info.ri_phys_footprint
            peakFootprint = info.ri_lifetime_max_phys_footprint
            instructions = info.ri_instructions
            cycles = info.ri_cycles
            diskRead = info.ri_diskio_bytesread
            diskWritten = info.ri_diskio_byteswritten
        }

        var memory: [String: UInt64] {
            ["rss_bytes": rss, "phys_footprint_bytes": footprint,
             "lifetime_peak_phys_footprint_bytes": peakFootprint]
        }

        func since(_ start: Snapshot) -> [String: Any] {
            ["wall_ms": (time - start.time) * 1_000,
             "self_cpu_user_us": user - start.user, "self_cpu_kernel_us": kernel - start.kernel,
             "self_cpu_total_us": (user - start.user) + (kernel - start.kernel),
             "children_cpu_user_us": childUser - start.childUser,
             "children_cpu_kernel_us": childKernel - start.childKernel,
             "self_instructions": instructions &- start.instructions, "self_cycles": cycles &- start.cycles,
             "self_disk_read_bytes": Int64(diskRead) - Int64(start.diskRead),
             "self_disk_written_bytes": Int64(diskWritten) - Int64(start.diskWritten),
             "end_memory": memory]
        }
    }

    // Whole cycles in 50 ms, so replaying the same three blocks is continuous.
    static func tone(_ hz: Double) -> [Float] {
        let step = 2 * Double.pi * hz / Double(rate)
        return (0..<frames).map { Float(0.18 * sin(step * Double($0))) }
    }

    static func record(in root: URL) throws -> (URL, [String: Any]) {
        let mic = tone(440), left = tone(660), right = tone(880)
        let baseline = try Snapshot()
        let pipe = WriterPipelineState()
        let archiver = AudioFileArchiver(recoveryRoot: root)
        let idle = try Snapshot()
        usleep(500_000)
        let start = try Snapshot()
        pipe.resetForNewSession(smartAGC: true, builtInSpeaker: true)
        let stream = try archiver.beginSession(spec: .naturalStereo)
        pipe.attachTail(to: stream)
        let ready = try Snapshot()
        var peakRSS = ready.rss, peakFootprint = ready.footprint
        // Center the two-minute synthetic host timeline on uptime so every
        // timestamp is inside the input clock's 90 s plausibility window.
        let total = Int64(rate * seconds)
        let anchor = max(0, CaptureClock.frame(CaptureClock.now) - (realTime ? 0 : total / 2))
        for tick in 0..<(seconds * ticksPerSecond) {
            let timestamp = Double(anchor + Int64(tick * frames)) / Double(rate)
            if realTime {
                let wait = timestamp + 0.05 - CaptureClock.now
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            try autoreleasepool {
                guard pipe.micRingBuffer.write(mic, count: frames, at: timestamp) == frames,
                      pipe.systemRingBuffer.write(left, right: right, count: frames, at: timestamp) == frames
                else { throw Failure("Short input at tick \(tick)") }
                // final bypasses the wall-clock holdback, not AGC, the journal
                // or the encoder. Finish/report/packaging run once after 2,400 ticks.
                let update = archiver.writerQueue.sync { pipe.drain(into: archiver, final: !realTime || tick + 1 == seconds * ticksPerSecond) }
                if let error = update.error { throw error }
            }
            if (tick + 1) % ticksPerSecond == 0 {
                let sample = try Snapshot()
                peakRSS = max(peakRSS, sample.rss)
                peakFootprint = max(peakFootprint, sample.footprint)
            }
            // Keep the serial benchmark light. Periodic fsync still uses real
            // time, so measured disk IO is not an estimate for 120 s wall time.
            if !realTime && pauseUS > 0 { usleep(pauseUS) }
        }
        let recorded = try Snapshot()
        archiver.writerQueue.sync { pipe.finishReport(archiver) }
        let journal = stream.deletingLastPathComponent().appendingPathComponent(CrashTail.name)
        let tailBytes = try RecordingFileIdentity(journal).size
        guard tailBytes > 0 else { throw Failure("No recovery journal") }
        guard let output = archiver.finalizeTempFile() else { throw Failure("Unable to seal M4A") }
        if let warning = archiver.warning(for: output) { throw Failure(warning) }
        let stopped = try withExtendedLifetime((pipe, archiver)) { try Snapshot() }
        for (name, ring) in [("mic", pipe.micRingBuffer), ("system", pipe.systemRingBuffer)] {
            let stats = ring.statistics
            guard stats.firstFrame == anchor, stats.endFrame == anchor + total,
                  stats.received == total, stats.failures == 0, stats.overflow == 0,
                  stats.late == 0, stats.driftTrim == 0, stats.padded == 0,
                  ring.availableToRead == 0 else { throw Failure("Unexpected \(name) stats \(stats)") }
        }
        let report: [String: Any] = [
            "baseline_memory": baseline.memory, "idle": start.since(idle),
            "start": ready.since(start), "record": recorded.since(ready),
            "stop": stopped.since(recorded), "start_to_stop": stopped.since(start),
            "record_sampled_peak_rss_bytes": peakRSS,
            "record_sampled_peak_phys_footprint_bytes": peakFootprint,
            "record_self_cpu_ms_per_media_s": Double(recorded.user + recorded.kernel - ready.user - ready.kernel)
                / (1_000 * Double(seconds)),
            "journal_file_bytes": tailBytes, "m4a_file_bytes": try RecordingFileIdentity(output).size,
            "frames_per_input": total, "overflow_frames": 0, "warning": false
        ]
        return (output, report)
    }

    static func run() throws {
        guard CommandLine.arguments.dropFirst().first == "--offline" else {
            throw Failure("Use --offline [version-label]")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("EV-Profile-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let (output, metrics) = try autoreleasepool { try record(in: root) }
        usleep(250_000)
        let released = try Snapshot()
        // This independent, bounded-buffer decode is excluded from timing.
        let duration = try RecordingRecovery.verify(output, fullDecode: true)
        let format = try AVAudioFile(forReading: output).fileFormat
        guard abs(duration - Double(seconds)) * Double(rate) < 4_096,
              format.sampleRate == Double(rate), format.channelCount == 2 else {
            throw Failure("Wrong decoded duration or format \(duration), \(format)")
        }
        var result = metrics
        result["after_release_memory"] = released.memory
        result["label"] = CommandLine.arguments.dropFirst(2).first ?? "unlabelled"
        result["media_s"] = seconds
        result["decoded_s"] = duration
        result["callback_ms"] = 50
        result["pause_per_callback_us"] = pauseUS
        result["spec"] = OutputSpec.naturalStereo.rawValue
        result["smart_agc"] = true
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }

    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("[FAIL] \(error)\n".utf8))
            exit(1)
        }
    }
}
