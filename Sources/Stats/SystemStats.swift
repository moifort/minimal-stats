import Foundation
import Darwin

/// Shared sizing between the SystemStats history buffers and the chart views.
enum ChartMetrics {
    /// 5 minutes of history at `refreshInterval` seconds per sample
    static let sampleCount = 150
    static let refreshInterval: TimeInterval = 2.0
}

// Network interface stats from sysctl
private let CTL_NET: Int32 = 4
private let PF_ROUTE: Int32 = 17
private let NET_RT_IFLIST2: Int32 = 6
private let RTM_IFINFO2: UInt8 = 0x12

/// Interfaces whose traffic is either local or already counted on a physical
/// interface: loopback, VPN tunnels, and bridges/VM taps that NAT out through en*.
private let ignoredInterfacePrefixes = ["lo", "utun", "ipsec", "bridge", "vmenet"]

/// Each mach_host_self() call adds a send right reference that is never released,
/// so the port is fetched once.
private let hostPort: mach_port_t = mach_host_self()

final class SystemStats {

    // MARK: – State for delta-based metrics

    private var prevCPU: (user: natural_t, system: natural_t, idle: natural_t, nice: natural_t)?

    /// Rolling CPU usage history (last 5 minutes at 2-second intervals = 150 samples)
    private(set) var cpuHistory: [Double] = []

    /// Disk space in bytes. "Free" includes purgeable space, matching Finder.
    private(set) var diskFree: Int64 = 0
    private(set) var diskTotal: Int64 = 0
    /// Reading the volume capacity costs ~8 ms, and free space hardly moves within half a minute.
    static let diskRefreshInterval: TimeInterval = 30
    private var lastDiskRead: Date?

    /// Memory in bytes. "Used" matches Activity Monitor: app memory + wired + compressed.
    private(set) var memoryUsed: UInt64 = 0
    let memoryTotal: UInt64 = ProcessInfo.processInfo.physicalMemory

    /// Network speed in bytes/sec
    struct InterfaceBytes: Equatable {
        let inBytes: UInt64
        let outBytes: UInt64
    }
    private var prevNetBytes: [String: InterfaceBytes]?
    private var prevNetTime: Date?
    private(set) var netInHistory: [Double] = []   // bytes/sec
    private(set) var netOutHistory: [Double] = []  // bytes/sec
    /// Reusable sysctl buffer so `readNetwork()` makes a single syscall per tick.
    private var networkBuffer = [UInt8](repeating: 0, count: 32_768)

    // MARK: – Public

    /// Refreshes the fast in-memory metrics (memory, network, CPU). Disk volume
    /// capacity is read asynchronously via `isDiskDue(at:)` + `readDiskSpace()`
    /// so it never stalls the main thread.
    func refresh(includeDisk: Bool = true) {
        if includeDisk {
            let now = Date()
            if isDiskDue(at: now), let space = Self.readDiskSpace() {
                applyDiskSpace(free: space.free, total: space.total, at: now)
            }
        }
        readMemory()
        readNetwork()
        // The first reading only seeds the deltas and yields no sample
        if let cpu = readCPU() {
            Self.appendSample(cpu, to: &cpuHistory)
        }
    }

    func isDiskDue(at now: Date = Date()) -> Bool {
        Self.isDue(lastRead: lastDiskRead, now: now, interval: Self.diskRefreshInterval)
    }

    func applyDiskSpace(free: Int64, total: Int64, at date: Date = Date()) {
        diskFree = free
        diskTotal = total
        lastDiskRead = date
    }

    static func isDue(lastRead: Date?, now: Date, interval: TimeInterval) -> Bool {
        guard let lastRead else { return true }
        // A clock set backwards must not postpone the next reading indefinitely
        let elapsed = now.timeIntervalSince(lastRead)
        return elapsed >= interval || elapsed < 0
    }

    private static func appendSample(_ value: Double, to history: inout [Double]) {
        history.append(value)
        if history.count > ChartMetrics.sampleCount {
            history.removeFirst(history.count - ChartMetrics.sampleCount)
        }
    }

    // MARK: – Network

    private func readNetwork() {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = networkBuffer.count
        var rc = networkBuffer.withUnsafeMutableBytes { raw in
            sysctl(&mib, UInt32(mib.count), raw.baseAddress, &len, nil, 0)
        }
        if rc != 0 && errno == ENOMEM {
            var needed = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &needed, nil, 0) == 0, needed > 0 else { return }
            networkBuffer = [UInt8](repeating: 0, count: needed + 4096)
            len = networkBuffer.count
            rc = networkBuffer.withUnsafeMutableBytes { raw in
                sysctl(&mib, UInt32(mib.count), raw.baseAddress, &len, nil, 0)
            }
        }
        guard rc == 0, len > 0 else { return }

        var current: [String: InterfaceBytes] = [:]
        current.reserveCapacity(16)
        let hdrSize = MemoryLayout<if_msghdr>.size
        let hdr2Size = MemoryLayout<if_msghdr2>.size
        let sdlSize = MemoryLayout<sockaddr_dl>.size
        let sdlDataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)!

        networkBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset + hdrSize <= len {
                let msg = base.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let msgLen = Int(msg.ifm_msglen)
                // A zero length would loop forever on the same message
                guard msgLen > 0, offset + msgLen <= len else { break }
                if msg.ifm_type == RTM_IFINFO2, msgLen >= hdr2Size {
                    // Read the interface name straight from the trailing sockaddr_dl
                    // instead of calling if_indextoname (which invokes getifaddrs per interface).
                    var name: String?
                    let sdlOffset = offset + hdr2Size
                    if sdlOffset + sdlSize <= offset + msgLen {
                        let sdl = base.loadUnaligned(fromByteOffset: sdlOffset, as: sockaddr_dl.self)
                        let nameLen = Int(sdl.sdl_nlen)
                        if sdl.sdl_family == UInt8(AF_LINK), nameLen > 0,
                           sdlOffset + sdlDataOffset + nameLen <= offset + msgLen {
                            let bytes = UnsafeRawBufferPointer(start: base.advanced(by: sdlOffset + sdlDataOffset), count: nameLen)
                            name = String(decoding: bytes, as: UTF8.self)
                        }
                    }
                    // An interface whose name cannot be read is kept, keyed by its index
                    let finalName = name ?? "#\(msg.ifm_index)"
                    if !ignoredInterfacePrefixes.contains(where: { finalName.hasPrefix($0) }) {
                        let ifm2 = base.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                        current[finalName] = InterfaceBytes(
                            inBytes: UInt64(ifm2.ifm_data.ifi_ibytes),
                            outBytes: UInt64(ifm2.ifm_data.ifi_obytes)
                        )
                    }
                }
                offset += msgLen
            }
        }

        let now = Date()
        if let prev = prevNetBytes, let prevTime = prevNetTime {
            let dt = now.timeIntervalSince(prevTime)
            if dt > 0 {
                let delta = Self.networkDelta(current: current, previous: prev)
                Self.appendSample(Double(delta.inBytes) / dt, to: &netInHistory)
                Self.appendSample(Double(delta.outBytes) / dt, to: &netOutHistory)
            }
        }
        prevNetBytes = current
        prevNetTime = now
    }

    /// Bytes transferred between two readings, summed per interface. Only interfaces
    /// present in both count: one that appears brings its lifetime totals, one that
    /// disappears takes them away. A counter that went down (interface reset) adds nothing.
    static func networkDelta(current: [String: InterfaceBytes], previous: [String: InterfaceBytes]) -> InterfaceBytes {
        var inBytes: UInt64 = 0
        var outBytes: UInt64 = 0
        for (name, now) in current {
            guard let before = previous[name] else { continue }
            if now.inBytes >= before.inBytes { inBytes += now.inBytes - before.inBytes }
            if now.outBytes >= before.outBytes { outBytes += now.outBytes - before.outBytes }
        }
        return InterfaceBytes(inBytes: inBytes, outBytes: outBytes)
    }

    // MARK: – Disk

    nonisolated static func readDiskSpace() -> (free: Int64, total: Int64)? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity,
              let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return (free: free, total: Int64(total))
    }

    // MARK: – Memory

    private func readMemory() {
        var vmStats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let pageSize = UInt64(vm_kernel_page_size)
        let internalPages = UInt64(vmStats.internal_page_count)
        let appPages = internalPages - min(UInt64(vmStats.purgeable_count), internalPages)
        let pages = appPages + UInt64(vmStats.wire_count) + UInt64(vmStats.compressor_page_count)
        memoryUsed = min(pages * pageSize, memoryTotal)
    }

    // MARK: – CPU

    private func readCPU() -> Double? {
        var loadInfo = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let kr = withUnsafeMutablePointer(to: &loadInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        let user   = loadInfo.cpu_ticks.0
        let system = loadInfo.cpu_ticks.1
        let idle   = loadInfo.cpu_ticks.2
        let nice   = loadInfo.cpu_ticks.3

        defer { prevCPU = (user, system, idle, nice) }
        guard let prev = prevCPU else { return nil }

        let dUser   = Double(user   &- prev.user)
        let dSystem = Double(system &- prev.system)
        let dIdle   = Double(idle   &- prev.idle)
        let dNice   = Double(nice   &- prev.nice)
        let total   = dUser + dSystem + dIdle + dNice
        guard total > 0 else { return nil }
        return ((dUser + dSystem + dNice) / total) * 100.0
    }
}
