import SwiftUI

/// Plot memory on a fixed zero-to-installed scale. The timestamps, not the
/// number of readings, determine spacing when the panel's refresh rate changes.
struct MemoryTrend: View {
    let board: MemoryBoard

    private var amounts: [UInt64] {
        let total = board.sample.system.total
        return board.sample.recent.map {
            let free = min(total, $0.free)
            return board.options.amount == .left ? free : total - free
        }
    }

    var body: some View {
        let points = board.sample.recent
        let values = amounts
        let total = board.sample.system.total
        if let first = points.first, let last = points.last, last.date > first.date, total > 0,
           let low = values.min(), let high = values.max() {
            let duration = last.date.timeIntervalSince(first.date)
            let label = board.options.amount == .left ? "Free + cached" : "RAM used"
            let range = low == high ? MemoryReading.bytes(low) : "\(MemoryReading.bytes(low)) – \(MemoryReading.bytes(high))"
            VStack(spacing: 6) {
                HStack {
                    Text("\(label) · \(Int(duration.rounded()))s")
                    Spacer()
                    Text(range).monospacedDigit()
                }
                .font(.system(size: 11.5, weight: .medium))
                Canvas { context, size in
                    let baseline = size.height - 1
                    var curve = Path()
                    for index in points.indices {
                        let x = size.width * points[index].date.timeIntervalSince(first.date) / duration
                        let y = baseline - (baseline - 1) * Double(values[index]) / Double(total)
                        if index == 0 { curve.move(to: CGPoint(x: x, y: y)) }
                        else { curve.addLine(to: CGPoint(x: x, y: y)) }
                    }
                    var area = curve
                    area.addLine(to: CGPoint(x: size.width, y: size.height))
                    area.addLine(to: CGPoint(x: 0, y: size.height))
                    area.closeSubpath()
                    let gradient = Gradient(colors: [.blue.opacity(0.28), .blue.opacity(0.04)])
                    context.fill(area, with: .linearGradient(gradient, startPoint: .zero, endPoint: CGPoint(x: 0, y: baseline)))
                    context.stroke(curve, with: .color(.blue), style: StrokeStyle(lineWidth: 1.75, lineJoin: .round))
                }
                .frame(height: 50)
                .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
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
