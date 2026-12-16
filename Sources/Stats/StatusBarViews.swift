import AppKit
import SwiftUI
import Observation

// MARK: – Status Bar Model

/// Live metrics shared by the menu bar widgets and the popover.
@Observable
final class StatusBarModel {
    var cpuHistory: [Double] = []
    var netInHistory: [Double] = []   // bytes/sec
    var netOutHistory: [Double] = []  // bytes/sec
    var diskFree: Int64 = 0
    var diskTotal: Int64 = 0
    var memoryUsed: UInt64 = 0
    var memoryTotal: UInt64 = 0
    /// Only refreshed while the popover is open
    var processGroups: [ProcessGroup] = []
    /// Sampled all the time, published when the popover is open
    var networkProcesses: [ProcessBytes] = []
    var diskProcesses: [ProcessBytes] = []
    /// Kept here rather than in view state so the chosen tab survives reopening the popover
    var processSort: ProcessSort = ProcessSort.available[0]

    var diskUsedFraction: Double {
        diskTotal > 0 ? Double(diskTotal - diskFree) / Double(diskTotal) : 0
    }

    var memoryUsedFraction: Double {
        memoryTotal > 0 ? Double(memoryUsed) / Double(memoryTotal) : 0
    }

    /// The four widgets in words, for VoiceOver
    var accessibilitySummary: String {
        [
            String(localized: "CPU \(Format.percent(cpuHistory.last))"),
            String(localized: "memory \(Format.memory(memoryUsed)) of \(Format.memory(memoryTotal, decimals: 0))"),
            String(localized: "download \(Format.bytes(netInHistory.last ?? 0))/s, upload \(Format.bytes(netOutHistory.last ?? 0))/s"),
            String(localized: "disk \(Format.bytes(Double(diskTotal - diskFree))) of \(Format.bytes(Double(diskTotal), decimals: 0)) used"),
        ].joined(separator: ", ")
    }
}

enum ProcessSort: String, CaseIterable {
    case cpu = "CPU", memory = "Memory", network = "Network", disk = "Disk"

    /// The tab's name, in the interface's language
    var title: String {
        switch self {
        case .cpu: return String(localized: "CPU")
        case .memory: return String(localized: "Memory")
        case .network: return String(localized: "Network")
        case .disk: return String(localized: "Disk")
        }
    }

    /// CPU and Memory are instantaneous; a cumulated tab says over which period.
    var help: String? {
        switch self {
        case .cpu, .memory: return nil
        case .network: return String(localized: "Data received and sent over the last \(Self.windowText(NetworkProcessSampler.window))")
        case .disk:
            return String(localized: "Data read (↓) and written (↑) over the last \(Self.windowText(DiskProcessSampler.window)), by your own apps only: macOS does not report it for system processes")
        }
    }

    private static func windowText(_ window: TimeInterval) -> String {
        let minutes = Int(window / 60)
        return minutes == 1 ? String(localized: "minute") : String(localized: "\(minutes) minutes")
    }
}

// MARK: – Combined Status Bar View

struct StatusBarView: View {
    var model: StatusBarModel

    var body: some View {
        HStack(spacing: 10) {
            SparklineChart(history: model.cpuHistory)
            NetworkChartView(inHistory: model.netInHistory, outHistory: model.netOutHistory)
            MemoryGaugeView(usedFraction: model.memoryUsedFraction)
            DiskPieChartView(usedFraction: model.diskUsedFraction)
        }
        .padding(.horizontal, 5)
    }
}

// MARK: – Sparkline Chart

struct SparklineChart: View {
    var history: [Double]
    var maxValue: Double = 100
    var height: CGFloat = 18
    var flipped: Bool = false

    var body: some View {
        Canvas { context, size in
            let count = history.count
            guard count > 0, maxValue > 0 else { return }

            // Right-align the newest sample at the end of the x domain.
            // At 150 samples across 35 pt (~0.23 pt/step), straight segments match
            // smoothed curves at sub-pixel precision while avoiding cubic curve flattening.
            let offset = ChartMetrics.sampleCount - count
            let stepX = size.width / CGFloat(ChartMetrics.sampleCount - 1)
            let invMax = 1.0 / maxValue
            let h = size.height
            let baseY: CGFloat = flipped ? 0 : h

            @inline(__always)
            func point(at index: Int) -> CGPoint {
                let x = CGFloat(offset + index) * stepX
                let norm = min(max(history[index] * invMax, 0), 1)
                let y = flipped ? CGFloat(norm) * h : h - CGFloat(norm) * h
                return CGPoint(x: x, y: y)
            }

            if count == 1 {
                let pt = point(at: 0)
                var line = Path()
                line.move(to: CGPoint(x: pt.x, y: baseY))
                line.addLine(to: pt)
                context.stroke(line, with: .style(.primary), lineWidth: 0.5)
                return
            }

            var line = Path()
            let first = point(at: 0)
            line.move(to: first)
            for i in 1..<count {
                line.addLine(to: point(at: i))
            }

            var area = line
            area.addLine(to: CGPoint(x: CGFloat(offset + count - 1) * stepX, y: baseY))
            area.addLine(to: CGPoint(x: first.x, y: baseY))
            area.closeSubpath()

            context.fill(area, with: .style(.primary))
            context.stroke(line, with: .style(.primary), lineWidth: 0.5)
        }
        .frame(width: 35, height: height)
    }
}

// MARK: – Network Chart View

struct NetworkChartView: View {
    var inHistory: [Double]
    var outHistory: [Double]

    var body: some View {
        let scaled = Self.scaled(inHistory: inHistory, outHistory: outHistory)
        VStack(spacing: 0) {
            // Upload — grows downward from the top edge
            SparklineChart(history: scaled.outHistory, maxValue: scaled.maxValue, height: 9, flipped: true)

            // Download — grows upward from the bottom edge
            SparklineChart(history: scaled.inHistory, maxValue: scaled.maxValue, height: 9)
        }
    }

    /// Square-root scale, shared by both halves: after a 40 MB/s burst, 20 KB/s
    /// still fills 2% of the height instead of 0.05%, and the order of the
    /// samples is kept.
    static func scaled(inHistory: [Double], outHistory: [Double]) -> (inHistory: [Double], outHistory: [Double], maxValue: Double) {
        let root = { (speed: Double) in max(speed, 0).squareRoot() }
        let peak = max(inHistory.max() ?? 1, outHistory.max() ?? 1, 1)
        return (inHistory.map(root), outHistory.map(root), root(peak))
    }
}

// MARK: – Disk Pie Chart View

struct DiskPieChartView: View {
    var usedFraction: Double

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(ellipseIn: rect), with: .style(.primary.opacity(0.2)))

            let clamped = min(max(usedFraction, 0), 1)
            guard clamped > 0 else { return }
            if clamped >= 1 {
                context.fill(Path(ellipseIn: rect), with: .style(.primary))
                return
            }

            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2
            var wedge = Path()
            wedge.move(to: center)
            // In SwiftUI's top-down coordinates, clockwise: false sweeps visually clockwise from 12 o'clock.
            wedge.addArc(
                center: center,
                radius: radius,
                startAngle: .degrees(-90),
                endAngle: .degrees(-90 + 360 * clamped),
                clockwise: false
            )
            wedge.closeSubpath()
            context.fill(wedge, with: .style(.primary))
        }
        .frame(width: 18, height: 18)
    }
}

// MARK: – Memory Gauge View

/// Vertical bar filled to the used share of RAM, styled like the disk pie.
struct MemoryGaugeView: View {
    var usedFraction: Double

    private static let size = CGSize(width: 6, height: 18)

    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.primary.opacity(0.2))
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.primary)
                .frame(height: Self.size.height * min(max(usedFraction, 0), 1))
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }
}

// MARK: – NSImage Rounded Rect Mask

extension NSImage {
    static func roundedRect(size: NSSize, radius: CGFloat) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.capInsets = NSEdgeInsets(
            top: radius, left: radius, bottom: radius, right: radius
        )
        image.resizingMode = .stretch
        return image
    }
}
