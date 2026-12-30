// swiftc -parse-as-library -O scripts/observe_app_resources.swift -o /tmp/ev-observe
// /tmp/ev-observe <PID> <even duration in seconds> > samples.jsonl
// Baseline at t=0, then one row every 2 seconds. No enumeration or app launch.
import Darwin
import Foundation

@main
enum ObserveAppResources {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    // Keep the path in memory only. Never print it, even on rejection.
    static func executable(_ pid: pid_t) throws -> [UInt8] {
        // PROC_PIDPATHINFO_MAXSIZE is a C expression, not exposed by every Swift SDK.
        var bytes = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = bytes.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard length > 0, let end = bytes.firstIndex(of: 0), end > 0 else {
            throw Failure("Cannot verify target executable")
        }
        let path = bytes[..<end]
        guard let slash = path.lastIndex(of: 47) else { throw Failure("Missing executable path") }
        let name = path[(slash + 1)...]
        guard name.elementsEqual("EchoVault".utf8) || name.elementsEqual("EchoVaultProfile".utf8) else {
            throw Failure("Rejected non-EchoVault executable")
        }
        return Array(path)
    }

    static func usage(_ pid: pid_t) throws -> rusage_info_v4 {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0, info.ri_proc_start_abstime > 0, info.ri_proc_exit_abstime == 0 else {
            throw Failure("Target exited or resource counters are unavailable")
        }
        return info
    }

    static func threads(_ pid: pid_t) -> Int32? {
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size) == size else { return nil }
        return task.pti_threadnum
    }

    static func sameProcess(_ a: rusage_info_v4, _ b: rusage_info_v4) -> Bool {
        a.ri_proc_start_abstime == b.ri_proc_start_abstime &&
            withUnsafeBytes(of: a.ri_uuid) { first in
                withUnsafeBytes(of: b.ri_uuid) { second in first.elementsEqual(second) }
            }
    }

    static func run() throws {
        let args = CommandLine.arguments
        guard args.count == 3, let pid = pid_t(args[1]), pid > 0,
              let duration = Int(args[2]), duration >= 2, duration.isMultiple(of: 2) else {
            throw Failure("Usage: ev-observe <PID> <even duration in seconds>")
        }
        let originalPath = try executable(pid)
        let name = String(decoding: originalPath.split(separator: 47).last!, as: UTF8.self)
        let identity = try usage(pid)
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 else {
            throw Failure("Mach clock unavailable")
        }
        // CPU counters and process start time are Mach absolute ticks.
        let secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1e9
        let origin = mach_absolute_time()
        func elapsed() -> Double { Double(mach_absolute_time() - origin) * secondsPerTick }
        var previous: (time: Double, user: Double, kernel: Double)?
        for i in 0...(duration / 2) {
            let due = Double(i) * 2
            while true {
                let delay = due - elapsed()
                if delay <= 0 { break }
                Thread.sleep(forTimeInterval: delay)
            }
            guard elapsed() < due + 2 else { throw Failure("Missed sample deadline") }
            // Recheck both sides of the optional task query. Emit nothing from
            // this interval if the process exits, execs or the PID is recycled.
            guard try executable(pid) == originalPath, try sameProcess(identity, usage(pid)) else {
                throw Failure("Target identity changed")
            }
            let threadCount = threads(pid)
            let sample = try usage(pid)
            let now = mach_absolute_time()
            guard sameProcess(identity, sample), try executable(pid) == originalPath,
                  now >= sample.ri_proc_start_abstime else { throw Failure("Target identity changed") }
            let time = Double(now - origin) * secondsPerTick
            let user = Double(sample.ri_user_time) * secondsPerTick
            let kernel = Double(sample.ri_system_time) * secondsPerTick
            var row: [String: Any] = [
                "pid": pid, "executable": name, "sample": i, "elapsed_s": time,
                "process_start_mach_ticks": sample.ri_proc_start_abstime,
                "process_age_s": Double(now - sample.ri_proc_start_abstime) * secondsPerTick,
                "cpu_user_s": user, "cpu_kernel_s": kernel,
                "cpu_user_mach_ticks": sample.ri_user_time, "cpu_kernel_mach_ticks": sample.ri_system_time,
                "phys_footprint_bytes": sample.ri_phys_footprint, "rss_bytes": sample.ri_resident_size,
                "lifetime_peak_phys_footprint_bytes": sample.ri_lifetime_max_phys_footprint,
                "disk_read_bytes": sample.ri_diskio_bytesread, "disk_written_bytes": sample.ri_diskio_byteswritten,
                "instructions": sample.ri_instructions, "interrupt_wakeups": sample.ri_interrupt_wkups,
                "package_idle_wakeups": sample.ri_pkg_idle_wkups,
                "thread_count": threadCount.map { $0 as Any } ?? NSNull()
            ]
            if let previous {
                let dt = time - previous.time
                guard dt > 0 else { throw Failure("Invalid sample interval") }
                row["interval_s"] = dt
                row["interval_cpu_percent_one_core"] = 100 * ((user - previous.user) + (kernel - previous.kernel)) / dt
            }
            previous = (time, user, kernel)
            var line = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            line.append(0x0A)
            try FileHandle.standardOutput.write(contentsOf: line)
        }
    }

    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("[FAIL] \(error)\n".utf8))
            exit(1)
        }
    }
}
