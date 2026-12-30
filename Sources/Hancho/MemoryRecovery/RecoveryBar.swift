import FritzChatUI
import SwiftUI

/// The two popovers retain only aggregate byte counts. Keep the more expensive process
/// scan off the menu bar's timer and stop it as soon as the popover closes.
@MainActor @Observable
final class RecoveryPreview {
    private(set) var bytes: RecoveryEstimate?
    private let estimate: () async throws -> RecoveryEstimate

    init(estimate: @escaping () async throws -> RecoveryEstimate = {
        try await RecoveryProcesses.scan().reduce(RecoveryEstimate()) { $0 + $1.estimate }
    }) {
        self.estimate = estimate
    }

    func observe() async {
        while !Task.isCancelled {
            let result = try? await estimate()
            guard !Task.isCancelled else { return }
            bytes = result
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }
}

struct RecoveryBar: View {
    let usage: RecoveryBreakdown
    var compact = true
    var peak: Double?
    var currentTint: Color = .primary

    private struct Segment: Identifiable {
        let id: String
        let bytes: UInt64?
        let color: Color
        let detail: String
    }

    private var segments: [Segment] {
        var items: [Segment] = []
        if usage.free == nil, usage.current != nil {
            items.append(Segment(id: "Unused + cached", bytes: usage.current, color: .green,
                                 detail: "Unused RAM and caches macOS can reclaim."))
        } else {
            items.append(Segment(id: MemoryMetric.unused.title, bytes: usage.free, color: .green,
                                 detail: "Unused physical memory."))
            items.append(Segment(id: "Cached", bytes: usage.cached, color: .teal,
                                 detail: "Caches macOS can reclaim when memory is needed."))
        }
        items.append(Segment(id: compact ? "Apps" : "Apps you can close", bytes: usage.apps, color: .blue,
                             detail: "Estimated RAM you could recover by closing apps and processes, including their share of compressed RAM."))
        items.append(Segment(id: compact ? "Other" : "Other recoverable", bytes: usage.other, color: .purple,
                             detail: "Other pages macOS could compress or move to disk."))
        return items
    }

    var body: some View {
        let parts = segments
        VStack(spacing: compact ? 7 : 12) {
            HStack(spacing: 4) {
                amount(MemoryMetric.ram.title, usage.current)
                Spacer(minLength: 2)
                amount("After recovery", usage.potential, estimated: true)
            }
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(parts) { part in
                        part.color.frame(width: geometry.size.width * Double(part.bytes ?? 0) / Double(max(1, usage.total)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.09))
                .clipShape(Capsule())
                .overlay(alignment: .leading) {
                    if let peak {
                        Rectangle().frame(width: 1.5).offset(x: min(1, max(0, peak)) * (geometry.size.width - 1.5))
                    }
                }
            }
            .frame(height: compact ? 9 : 14)
            .accessibilityHidden(true)
            .help("Gray is the rest of installed RAM. Recovery includes memory macOS may need to compress or swap.")
            HStack(alignment: .top, spacing: 4) {
                ForEach(parts) { part in
                    if part.id != parts.first?.id { Spacer(minLength: 0) }
                    let size = part.bytes.map { MemoryReading.bytes($0) } ?? "—"
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Circle().fill(part.color).frame(width: 7, height: 7)
                            Text(part.id)
                        }
                        .foregroundStyle(.secondary)
                        Text(size).fontWeight(.medium)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityHint(part.detail)
                    .help(part.detail)
                }
            }
            .font(.system(size: compact ? 11 : 12))
        }
        .monospacedDigit()
        .lineLimit(1)
    }

    private func amount(_ title: String, _ bytes: UInt64?, estimated: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(title).font(.system(size: compact ? 12 : 14, weight: .medium))
            Text((estimated && bytes != nil ? "≈" : "") + usage.percent(bytes))
                .font(.system(size: compact ? 14 : 20, weight: .semibold))
                .foregroundStyle(estimated ? Color.primary : currentTint)
        }
        .accessibilityElement(children: .combine)
        .help(estimated ? "Unused and cached RAM plus apps and other recoverable memory. Actual recovery varies."
              : "Free includes unused RAM and caches macOS can reclaim.")
    }
}

struct ChatMemorySummary: View {
    let reading: ModelStatusButton.UnifiedMemory
    let openRecovery: () -> Void
    @State private var preview = RecoveryPreview()
    @Environment(\.dismiss) private var dismiss

    private var pressureColor: Color {
        switch reading.pressure {
        case .normal: .green
        case .warning: .orange
        case .critical: .red
        default: .secondary
        }
    }

    private var explanation: String {
        switch reading.pressure {
        case .normal: "Other memory may require compression or swap."
        case .warning: "Memory is running low. Consider closing unused apps."
        case .critical: "Close unused apps before loading a model."
        default: "Memory pressure is unavailable."
        }
    }

    var body: some View {
        let system = SystemMemorySample(total: reading.totalBytes, freeAndCached: reading.freeAndCachedBytes,
                                        pressure: reading.pressure, pageable: reading.pageableBytes, unused: reading.unusedBytes)
        VStack(spacing: 6) {
            HStack {
                Text("Unified Memory").font(.system(size: 15, weight: .semibold))
                Spacer()
                FritzButton {
                    dismiss()
                    openRecovery()
                } label: {
                    Text("Recover Memory…").foregroundStyle(.primary)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 20)
            VStack(spacing: 8) {
                RecoveryBar(usage: RecoveryBreakdown(system: system, appEstimate: preview.bytes),
                            currentTint: reading.pressure == .warning || reading.pressure == .critical ? pressureColor : .primary)
                HStack {
                    Text("\(MemoryReading.bytes(system.total)) installed").foregroundStyle(.secondary)
                    Spacer()
                    Text("Pressure")
                    Text(MemoryReading.pressure(system.pressure)).foregroundStyle(pressureColor)
                }
                .font(.system(size: 12))
                .accessibilityElement(children: .combine)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .memoryUsageCard()
            if reading.expanded {
                Text(explanation)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
            }
        }
        .task { await preview.observe() }
    }
}
