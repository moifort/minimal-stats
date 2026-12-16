import Foundation

/// Tracks per-process network traffic over a sliding window using `nettop`,
/// which reports cumulative byte counters per process (system ones included).
/// Sampling must run continuously — not only while the popover is open — so the
/// window really covers the last few minutes.
@MainActor
final class NetworkProcessSampler {

    nonisolated static let window: TimeInterval = 300
    nonisolated static let sampleInterval: TimeInterval = 10

    private let sampler = SlidingByteSampler(window: window)

    /// Called on the main actor after each successful sample.
    var onSample: (() -> Void)? {
        get { sampler.onSample }
        set { sampler.onSample = newValue }
    }

    var ranked: [ProcessBytes] { sampler.ranked }

    func refresh() {
        sampler.refresh { known in
            // `-n` disables reverse DNS resolution, dropping wall time from ~5 s to ~0.12 s.
            runCommand("/usr/bin/nettop", ["-n", "-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"], timeout: 10)
                .map { Self.parse($0, knownNames: known) }
        }
    }

    /// Parses lines like `Claude Helper.97795,1899084,6241861,`. The identity is
    /// nettop's own (truncated) name, which never varies for a given process.
    nonisolated static func parse(
        _ output: String,
        knownNames: [pid_t: SlidingByteSampler.CachedName] = [:],
        resolveExecutableName: Bool = Distribution.measuresProcesses
    ) -> [pid_t: ByteCounterWindow.Counters] {
        var result: [pid_t: ByteCounterWindow.Counters] = [:]
        result.reserveCapacity(64)
        for line in output.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 3,
                  let dot = fields[0].lastIndex(of: "."),
                  let pid = pid_t(fields[0][fields[0].index(after: dot)...]),
                  let bytesIn = UInt64(fields[1]),
                  let bytesOut = UInt64(fields[2])
            else { continue }
            let command = String(fields[0][..<dot])
            let name: String
            if let cached = knownNames[pid], cached.identity == command {
                name = cached.name
            } else if resolveExecutableName {
                name = executableName(pid: pid) ?? command
            } else {
                name = command
            }
            result[pid] = .init(name: name, identity: command, bytesIn: bytesIn, bytesOut: bytesOut)
        }
        return result
    }
}
