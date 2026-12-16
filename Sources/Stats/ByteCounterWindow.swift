import Foundation
import Darwin

/// Bytes a process moved in two directions over a period: received and sent for
/// the network, read and written for the disk.
struct ProcessBytes: Identifiable, Equatable {
    let pid: pid_t
    let name: String
    let bytesIn: UInt64
    let bytesOut: UInt64

    var id: pid_t { pid }
    var totalBytes: UInt64 { bytesIn + bytesOut }
}

/// Turns readings of cumulative per-process byte counters into what each process
/// moved over a sliding window. Readings must be taken all the time, not only
/// while the popover is open, for the window to really cover its duration.
struct ByteCounterWindow {

    struct Counters: Equatable, Sendable {
        /// Display name
        let name: String
        /// Never varies for a given process and changes when its pid is reused
        let identity: String
        let bytesIn: UInt64
        let bytesOut: UInt64
    }

    let duration: TimeInterval
    private var lastCounters: [pid_t: Counters]?
    private var samples: [(date: Date, deltas: [pid_t: Counters])] = []

    init(duration: TimeInterval) {
        self.duration = duration
    }

    mutating func record(_ counters: [pid_t: Counters], at date: Date) {
        defer { lastCounters = counters }
        // The first reading only seeds the counters: lifetime totals of processes
        // that were already running say nothing about the recent window.
        guard let previous = lastCounters else { return }

        samples.append((date, Self.deltas(current: counters, previous: previous)))
        samples.removeAll { date.timeIntervalSince($0.date) > duration }
    }

    /// Processes that moved bytes in the window, largest total first
    var ranked: [ProcessBytes] {
        Self.ranked(samples.lazy.map(\.deltas))
    }

    /// Bytes per pid since the previous reading. A counter can go down (nettop's
    /// are the sum of the open flows, which drops when a connection closes): each
    /// direction only counts what it gained, never a negative. A pid that is new,
    /// or now belongs to another process (pid reuse), moved all its bytes since.
    static func deltas(current: [pid_t: Counters], previous: [pid_t: Counters]) -> [pid_t: Counters] {
        var deltas: [pid_t: Counters] = [:]
        for (pid, now) in current {
            let base = previous[pid].flatMap { $0.identity == now.identity ? $0 : nil }
            let deltaIn = now.bytesIn - min(base?.bytesIn ?? 0, now.bytesIn)
            let deltaOut = now.bytesOut - min(base?.bytesOut ?? 0, now.bytesOut)
            if deltaIn > 0 || deltaOut > 0 {
                deltas[pid] = Counters(
                    name: now.name,
                    identity: now.identity,
                    bytesIn: deltaIn,
                    bytesOut: deltaOut
                )
            }
        }
        return deltas
    }

    /// Sums per-pid bytes over the samples; largest total first, then by name and pid.
    static func ranked<S: Sequence>(_ samples: S) -> [ProcessBytes] where S.Element == [pid_t: Counters] {
        var totals: [pid_t: ProcessBytes] = [:]
        for deltas in samples {
            for (pid, delta) in deltas {
                let previous = totals[pid]
                totals[pid] = ProcessBytes(
                    pid: pid,
                    name: delta.name,
                    bytesIn: (previous?.bytesIn ?? 0) + delta.bytesIn,
                    bytesOut: (previous?.bytesOut ?? 0) + delta.bytesOut
                )
            }
        }
        return totals.values
            .filter { $0.totalBytes > 0 }
            .sorted {
                $0.totalBytes != $1.totalBytes
                    ? $0.totalBytes > $1.totalBytes
                    : ProcessGroup.isOrdered($0.name, $0.pid, before: $1.name, $1.pid)
            }
    }
}

/// Shared async sampling lifecycle and per-pid name cache used by both
/// `NetworkProcessSampler` and `DiskProcessSampler`.
@MainActor
final class SlidingByteSampler {

    struct CachedName: Sendable {
        let identity: String
        let name: String
    }

    private var counters: ByteCounterWindow
    private var cachedNames: [pid_t: CachedName] = [:]
    private var isSampling = false

    /// Called on the main actor after each successful sample. Callers that only
    /// need ranked data while UI is visible can read `ranked` on demand.
    var onSample: (() -> Void)?

    var ranked: [ProcessBytes] { counters.ranked }

    init(window: TimeInterval) {
        self.counters = ByteCounterWindow(duration: window)
    }

    func refresh(using read: @escaping @Sendable ([pid_t: CachedName]) -> [pid_t: ByteCounterWindow.Counters]?) {
        guard !isSampling else { return }
        isSampling = true
        let known = cachedNames

        Task { [weak self] in
            let reading = await Task.detached(priority: .utility) {
                read(known)
            }.value
            guard let self else { return }
            self.isSampling = false
            guard let reading else { return }
            var updatedNames: [pid_t: CachedName] = [:]
            updatedNames.reserveCapacity(reading.count)
            for (pid, entry) in reading {
                updatedNames[pid] = CachedName(identity: entry.identity, name: entry.name)
            }
            self.cachedNames = updatedNames
            self.counters.record(reading, at: Date())
            self.onSample?()
        }
    }
}

/// The full name of a process's executable, or nil when its path cannot be read
/// (nettop and proc_name truncate names to 15 characters).
func executableName(pid: pid_t) -> String? {
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Int(MAXPATHLEN)) { buffer in
        let length = Int(proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count)))
        guard length > 0 else { return nil }
        let path = buffer[..<length]
        let start = path.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 } ?? 0
        return String(decoding: path[start..<length], as: UTF8.self)
    }
}
