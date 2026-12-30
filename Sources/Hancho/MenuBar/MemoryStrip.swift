import AppKit
import FritzChatUI
import SwiftUI

private extension MemoryReading {
    var shortLabel: String {
        switch id {
        case .ram: "RAM"
        case .buffers: "Model"
        case .window: "Context"
        case .cache: "Cache"
        case .precision: "KV"
        case .usage: "Turn"
        case .metal: "Metal"
        case .systemShortfall: "RAM gap"
        case .metalShortfall: "GPU gap"
        default: String(label.prefix(12))
        }
    }
}

/// The saved layout is never trimmed to fit a display. Only the trailing
/// columns in this drawing are omitted, keeping pairs within their source.
struct MemoryStrip: Equatable {
    struct Group: Equatable {
        var symbol: String
        var name: String?
        var columns: [[String]] = []
    }
    var groups: [Group] = []
    var labeled = false
    var update = false
    var spoken = "Hancho"
    var warning = false

    @MainActor
    init(_ board: MemoryBoard, width: CGFloat, update: Bool = false) {
        self.update = update
        labeled = board.options.stripStyle == .labels
        var remaining = width - (update ? 25 : 0)
        var descriptions: [String] = []
        let cards = board.strip
        warning = !cards.isEmpty && board.rows.contains { $0.id == .pressure && $0.level != .regular }
        if warning { remaining -= 16 }
        groupsLoop: for card in cards {
            var group = Group(symbol: card.id.symbol)
            remaining -= groups.isEmpty ? 22 : 32
            if card.id == .model, board.options.showName {
                let name = String(card.title.prefix(18))
                let size = Self.width(name, small: false) + 4
                if size + 52 < remaining {
                    group.name = name
                    remaining -= size
                }
            }
            let count = labeled ? 1 : 2
            for start in stride(from: 0, to: card.readings.count, by: count) {
                let pair = card.readings[start..<min(start + count, card.readings.count)]
                let first = card.readings[start]
                let column = labeled ? [first.shortLabel, first.compact] : pair.map(\.compact)
                let size = column.map { Self.width($0, small: column.count == 2) }.max() ?? 0
                if start > 0 { remaining -= 5 }
                if remaining < size {
                    if !labeled, column.count == 2, Self.width(first.compact, small: false) <= remaining {
                        group.columns.append([first.compact])
                        descriptions.append(card.title + " · " + first.spoken)
                    }
                    if !group.columns.isEmpty { groups.append(group) }
                    break groupsLoop
                }
                remaining -= size
                group.columns.append(column)
                descriptions.append(card.title + " · " + pair.map(\.spoken).joined(separator: ", "))
            }
            groups.append(group)
        }
        if !board.options.privacy {
            if let model = board.sample.model {
                descriptions.insert("\(model.toolbarName) · \(model.title)", at: 0)
            }
            if !board.layout.hidden.contains(.pressure) {
                descriptions.append("macOS pressure · \(MemoryReading.pressure(board.sample.system.pressure))")
            }
        }
        if update { descriptions.append("Update available") }
        if !descriptions.isEmpty { spoken += "\n" + descriptions.joined(separator: "\n") }
    }

    private static func width(_ value: String, small: Bool) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: small ? 9 : 12, weight: .semibold)
        return ceil((value as NSString).size(withAttributes: [.font: font]).width)
    }

    @MainActor func image() -> NSImage? {
        let renderer = ImageRenderer(content: MemoryStripView(strip: self).foregroundStyle(.black))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return nil }
        image.isTemplate = true
        return image
    }
}

extension MemoryBoard {
    @MainActor var chatStrip: MemoryStrip {
        // Leave room for Models and New Chat at the minimum window width.
        if sample.model != nil { return MemoryStrip(self, width: 260) }
        var idle = MemoryOptions()
        idle.privacy = options.privacy
        let board = MemoryBoard(sample: sample, options: idle, layout: MemoryLayoutChoice(pins: [.ram]))
        return MemoryStrip(board, width: 100)
    }
}

struct MemoryStripView: View {
    let strip: MemoryStrip

    var body: some View {
        HStack(spacing: 9) {
            if strip.groups.isEmpty || strip.update {
                Image(systemName: "memorychip")
                    .font(.system(size: 14, weight: .medium))
                    .overlay(alignment: .topTrailing) {
                        if strip.update { Circle().frame(width: 4, height: 4).offset(x: 3, y: -2) }
                    }
            }
            ForEach(strip.groups.indices, id: \.self) { index in
                let group = strip.groups[index]
                MemoryUsageGroup(symbol: group.symbol) {
                    if let name = group.name { Text(name) }
                    ForEach(group.columns.indices, id: \.self) { i in
                        let column = group.columns[i]
                        if column.count == 2 {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(column[0]).frame(height: 10).opacity(strip.labeled ? 0.84 : 1)
                                Text(column[1]).frame(height: 10)
                            }
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        } else {
                            Text(column[0])
                        }
                    }
                }
            }
            if strip.warning { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)) }
        }
        .font(.system(size: 12, weight: .semibold).monospacedDigit())
        .lineLimit(1)
        .frame(height: 20)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(strip.spoken)
    }
}
