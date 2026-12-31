import SwiftUI

/// Plot memory on a fixed zero-to-installed scale. The timestamps, not the
/// number of readings, determine spacing when the panel's refresh rate changes.
struct MemoryTrend: View {
    let board: MemoryBoard
    @State private var hover: Double?

    static func nearest(_ position: Double, in points: [MemorySample.Point]) -> Int? {
        guard let first = points.first, let last = points.last else { return nil }
        let date = first.date.addingTimeInterval(position * last.date.timeIntervalSince(first.date))
        return points.indices.min {
            abs(points[$0].date.timeIntervalSince(date)) < abs(points[$1].date.timeIntervalSince(date))
        }
    }

    private var amounts: [UInt64] {
        let total = board.sample.system.total
        return board.sample.recent.map {
            let free = min(total, $0.free)
            return board.options.amount == .left ? free : total - free
        }
    }

    var summary: MemoryDetail {
        let values = amounts
        let points = board.sample.recent
        guard let first = points.first, let last = points.last, last.date > first.date,
              board.sample.system.total > 0, let low = values.min(), let high = values.max() else {
            return MemoryDetail("History", "Collecting memory samples…")
        }
        let duration = last.date.timeIntervalSince(first.date)
        let label = board.options.amount == .left ? MemoryMetric.ram.title : "RAM used"
        let range = low == high ? MemoryReading.bytes(low) : "\(MemoryReading.bytes(low)) – \(MemoryReading.bytes(high))"
        return MemoryDetail("\(label) · \(Int(duration.rounded()))s", range)
    }

    var body: some View {
        let points = board.sample.recent
        let values = amounts
        let total = board.sample.system.total
        if let first = points.first, let last = points.last, last.date > first.date, total > 0 {
            let duration = last.date.timeIntervalSince(first.date)
            let summary = summary
            let selected = hover.flatMap { Self.nearest($0, in: points) }
            VStack(spacing: 6) {
                HStack {
                    Text(summary.id)
                    Spacer()
                    if let selected {
                        let seconds = Int(last.date.timeIntervalSince(points[selected].date).rounded())
                        Text("\(seconds == 0 ? "Now" : "\(seconds)s ago") · \(MemoryReading.bytes(values[selected]))")
                            .monospacedDigit()
                    } else {
                        Text(summary.value).monospacedDigit()
                    }
                }
                .font(.system(size: 11.5, weight: .medium))
                Canvas { context, size in
                    let baseline = size.height - 1
                    var curve = Path()
                    var marker: CGPoint?
                    for index in points.indices {
                        let x = size.width * points[index].date.timeIntervalSince(first.date) / duration
                        let y = baseline - (baseline - 1) * Double(values[index]) / Double(total)
                        if index == 0 { curve.move(to: CGPoint(x: x, y: y)) }
                        else { curve.addLine(to: CGPoint(x: x, y: y)) }
                        if index == selected { marker = CGPoint(x: x, y: y) }
                    }
                    var area = curve
                    area.addLine(to: CGPoint(x: size.width, y: size.height))
                    area.addLine(to: CGPoint(x: 0, y: size.height))
                    area.closeSubpath()
                    let gradient = Gradient(colors: [.blue.opacity(0.28), .blue.opacity(0.04)])
                    context.fill(area, with: .linearGradient(gradient, startPoint: .zero, endPoint: CGPoint(x: 0, y: baseline)))
                    context.stroke(curve, with: .color(.blue), style: StrokeStyle(lineWidth: 1.75, lineJoin: .round))
                    if let marker {
                        context.fill(Path(CGRect(x: marker.x - 0.5, y: 0, width: 1, height: size.height)),
                                     with: .color(.blue.opacity(0.5)))
                        context.fill(Path(ellipseIn: CGRect(x: marker.x - 3, y: marker.y - 3, width: 6, height: 6)),
                                     with: .color(.blue))
                    }
                }
                .frame(height: 50)
                .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    GeometryReader { proxy in
                        Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                            if case .active(let point) = phase, proxy.size.width > 0 {
                                hover = point.x / proxy.size.width
                            } else { hover = nil }
                        }
                    }
                }
            }
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            .help("Recent range from oldest to newest. The full height represents \(MemoryReading.bytes(total)) of installed memory.")
        } else {
            Text("Collecting memory samples…")
                .font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
        }
    }
}
