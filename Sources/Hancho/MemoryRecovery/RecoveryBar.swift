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
    var attributionAvailable = RecoveryProcesses.responsiblePID != nil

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

    var summary: [MemoryDetail] {
        let estimate = (usage.potential == nil ? "" : "≈") + usage.percent(usage.potential)
        return [MemoryDetail(MemoryMetric.ram.title, usage.percent(usage.current)),
                MemoryDetail("After recovery", estimate)] + segments.map { part in
            MemoryDetail(part.id, part.bytes.map { MemoryReading.bytes($0) } ?? "—")
        }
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
            if !attributionAvailable {
                Label {
                    Text("App memory estimates may be inaccurate because the macOS process attribution API is unavailable.")
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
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
