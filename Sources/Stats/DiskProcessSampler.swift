import Foundation
import Darwin

/// Tracks per-process disk reads and writes over the same sliding window as the
/// network, from the cumulative counters of `proc_pid_rusage`. Without root, the
/// kernel only answers for the user's own processes (EPERM for the others), so
/// system daemons such as mds_stores or kernel_task are never counted.
@MainActor
final class DiskProcessSampler {

    nonisolated static let window = NetworkProcessSampler.window
    nonisolated static let sampleInterval = NetworkProcessSampler.sampleInterval

    private let sampler = SlidingByteSampler(window: window)

    /// Called on the main actor after each sample.
    var onSample: (() -> Void)? {
        get { sampler.onSample }
        set { sampler.onSample = newValue }
    }

    var ranked: [ProcessBytes] { sampler.ranked }

    func refresh() {
        sampler.refresh { known in
            Self.read { pid, identity in
                guard let cached = known[pid], cached.identity == identity else { return nil }
                return cached.name
            }
        }
    }

    /// Counters of every process the kernel lets us read.
    nonisolated static func read(knownNames: [String: String]) -> [pid_t: ByteCounterWindow.Counters] {
        read { _, identity in knownNames[identity] }
    }

    private nonisolated static func read(cachedName: (pid_t, String) -> String?) -> [pid_t: ByteCounterWindow.Counters] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [:] }
        // Room for processes started between the two calls
        let capacity = Int(count) + 64
        return withUnsafeTemporaryAllocation(of: pid_t.self, capacity: capacity) { pids in
            let filled = proc_listallpids(pids.baseAddress, Int32(capacity * MemoryLayout<pid_t>.stride))
            guard filled > 0 else { return [:] }
            var result: [pid_t: ByteCounterWindow.Counters] = [:]
            result.reserveCapacity(Int(filled))
            for i in 0..<Int(filled) {
                let pid = pids[i]
                guard pid > 0, let usage = diskUsage(pid: pid) else { continue }
                // pid and start time together name one process for its whole life
                let identity = "\(pid)@\(usage.startTime)"
                let name = cachedName(pid, identity) ?? executableName(pid: pid) ?? shortName(pid: pid) ?? "\(pid)"
                result[pid] = .init(name: name, identity: identity, bytesIn: usage.read, bytesOut: usage.written)
            }
            return result
        }
    }

    /// Bytes read from and written to disk since the process started; nil for
    /// processes of other users and root.
    nonisolated static func diskUsage(pid: pid_t) -> (read: UInt64, written: UInt64, startTime: UInt64)? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { return nil }
        return (info.ri_diskio_bytesread, info.ri_diskio_byteswritten, info.ri_proc_start_abstime)
    }

    private nonisolated static func shortName(pid: pid_t) -> String? {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 2 * Int(MAXCOMLEN) + 1) { buffer in
            let length = Int(proc_name(pid, buffer.baseAddress, UInt32(buffer.count)))
            guard length > 0 else { return nil }
            return String(decoding: buffer[..<length], as: UTF8.self)
        }
    }
}
