import AppKit
import FritzChatUI
import SwiftUI

private extension LocalModelStatus {
    var activitySymbol: String? {
        switch phase {
        case .starting: (loadProgress ?? 0) >= 1 ? "hourglass" : "arrow.down.circle"
        case .running: "waveform"
        case .stopping: "stop.circle"
        case .loaded: nil
        }
    }
}

private extension MemoryReading {
    func shortLabel(loading: Bool) -> String {
        switch id {
        case .ram: label
        case .buffers: loading ? "Loading" : "Model"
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

/// Fit only the drawing to the available space. A style never rewrites the
/// pinned readings, their order or the details available on hover.
struct MemoryStrip: Equatable {
    struct Group: Equatable {
        var symbol: String
        var name: String?
        var columns: [[String]] = []
    }

    static let iconWidth: CGFloat = 20
    static let groupSpacing: CGFloat = 6
    static let spacing: CGFloat = 3

    var groups: [Group] = []
    var icon = "memorychip"
    var labeled = false
    var update = false
    var spoken = "Hancho"

    @MainActor
    init(_ board: MemoryBoard, width: CGFloat, update: Bool = false, style: MemoryOptions.StripStyle? = nil) {
        let pressure = board.layout.hidden.contains(.pressure) ? nil : board.sample.system.pressure
        self.init(cards: board.strip, model: board.sample.model, pressure: pressure,
                  style: style ?? board.options.stripStyle, width: width, showName: board.options.showName,
                  update: update, privacy: board.options.privacy)
    }

    @MainActor
    init(cards pinned: [MemoryCard], model: LocalModelStatus?, pressure: DispatchSource.MemoryPressureEvent?,
         style: MemoryOptions.StripStyle, width: CGFloat, showName: Bool = false, update: Bool = false,
         privacy: Bool = false) {
        guard !privacy else { return }
        var cards = pinned
        // A load has progress but no context yet. Avoid an entire group of
        // dashes beside progress, including when Model and Context are combined.
        if model?.phase == .starting, model?.memory == nil,
           cards.contains(where: { $0.readings.contains { $0.id == .buffers } }) {
            for index in cards.indices {
                cards[index].readings.removeAll { $0.id.source == .context }
            }
            cards.removeAll { $0.readings.isEmpty }
        }
        self.update = update
        if let model { spoken += "\n\(model.toolbarName) · \(model.title)" }
        for card in cards {
            spoken += "\n" + card.title + " · " + card.readings.map(\.spoken).joined(separator: ", ")
        }
        let pins = cards.flatMap(\.readings)
        if let pressure, !pins.contains(where: { $0.id == .pressure }) {
            spoken += "\nmacOS pressure · \(MemoryReading.pressure(pressure))"
        }
        if update { spoken += "\nUpdate available" }
        guard let first = pins.first else { return }

        // An alert replaces the leading glyph. Neither it nor an update dot
        // takes a column away from the readings, even on a crowded display.
        let alert = pressure == .warning || pressure == .critical
        let loading = model?.phase == .starting ? pins.first { $0.id == .buffers } : nil
        func symbol(_ source: MemorySource) -> String {
            if source == .model, let activity = model?.activitySymbol { return activity }
            return source.symbol
        }
        if alert {
            icon = pressure == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill"
        } else if !style.showsSources, loading != nil || first.id == .ram || style == .icon {
            if let model, model.phase != .starting || loading != nil {
                icon = model.activitySymbol ?? "memorychip.fill"
            }
        } else {
            icon = symbol(cards[0].id)
        }
        guard style != .icon else { return }

        var remaining = width
        if !style.showsSources {
            // While loading, only show the progress percentage next to its
            // download symbol. Pressure takes precedence over model activity.
            let primary = alert ? first : loading ?? first
            var columns = [[primary.compact]]
            if style == .stacked, loading == nil {
                let extra = pins.dropFirst().prefix(2).map(\.compact)
                if !extra.isEmpty { columns.append(extra) }
            }
            fit(Group(symbol: icon, columns: columns), remaining: &remaining)
            return
        }

        labeled = style == .labels
        for card in cards {
            var group = Group(symbol: symbol(card.id))
            let count = labeled ? 1 : 2
            for start in stride(from: 0, to: card.readings.count, by: count) {
                let first = card.readings[start]
                let pair = card.readings[start...].prefix(count)
                group.columns.append(labeled ? [first.shortLabel(loading: loading != nil), first.compact] : pair.map(\.compact))
            }
            if !fit(group, remaining: &remaining) { break }
        }

        // Give readings priority over the optional model name.
        if showName, let index = cards.firstIndex(where: { $0.id == .model }), index < groups.count {
            let name = String(cards[index].title.prefix(18))
            if Self.width(name, small: false) + Self.spacing <= remaining { groups[index].name = name }
        }
    }

    @MainActor @discardableResult
    private mutating func fit(_ group: Group, remaining: inout CGFloat) -> Bool {
        var fitting = Group(symbol: group.symbol)
        var space = remaining - Self.iconWidth - (groups.isEmpty ? 0 : Self.groupSpacing)
        for column in group.columns {
            let size = column.map { Self.width($0, small: column.count == 2) }.max() ?? 0
            if size + Self.spacing <= space {
                fitting.columns.append(column)
                space -= size + Self.spacing
            } else {
                // A long second value shouldn't displace a first pin that fits.
                if !labeled, column.count == 2 {
                    let single = Self.width(column[0], small: false) + Self.spacing
                    if single <= space {
                        fitting.columns.append([column[0]])
                        space -= single
                    }
                }
                if !fitting.columns.isEmpty {
                    groups.append(fitting)
                    remaining = space
                }
                return false
            }
        }
        groups.append(fitting)
        remaining = space
        return true
    }

    @MainActor fileprivate static func font(small: Bool) -> NSFont {
        .monospacedDigitSystemFont(ofSize: small ? 9 : 12, weight: .semibold)
    }

    @MainActor private static func width(_ value: String, small: Bool) -> CGFloat {
        ceil((value as NSString).size(withAttributes: [.font: font(small: small)]).width)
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
        // Keep model readings in the wider toolbar, even with a compact
        // menu bar. Leave room for Models and New Chat at the minimum width.
        if sample.model != nil {
            return MemoryStrip(self, width: 260, style: options.stripStyle == .labels ? .labels : .pairs)
        }
        var idle = MemoryOptions()
        idle.privacy = options.privacy
        let board = MemoryBoard(sample: sample, options: idle, layout: MemoryLayoutChoice(pins: [.ram]))
        return MemoryStrip(board, width: 100)
    }
}

struct MemoryStripView: View {
    let strip: MemoryStrip

    var body: some View {
        HStack(spacing: MemoryStrip.groupSpacing) {
            if strip.groups.isEmpty { symbol(strip.icon, update: strip.update) }
            ForEach(strip.groups.indices, id: \.self) { index in
                let group = strip.groups[index]
                HStack(spacing: MemoryStrip.spacing) {
                    symbol(index == 0 ? strip.icon : group.symbol, update: index == 0 && strip.update)
                    if let name = group.name { Text(name) }
                    ForEach(group.columns.indices, id: \.self) { i in
                        let column = group.columns[i]
                        if column.count == 2 {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(column[0]).frame(height: 10).opacity(strip.labeled ? 0.78 : 1)
                                Text(column[1]).frame(height: 10)
                            }
                            .font(Font(MemoryStrip.font(small: true)))
                        } else {
                            Text(column[0])
                        }
                    }
                }
            }
        }
        .font(Font(MemoryStrip.font(small: false)))
        .lineLimit(1)
        .frame(height: 20)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(strip.spoken)
    }

    private func symbol(_ name: String, update: Bool) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .medium))
            .frame(width: MemoryStrip.iconWidth, height: 20)
            .overlay(alignment: .topTrailing) {
                if update {
                    Circle().frame(width: 4, height: 4)
                        .background { Circle().inset(by: -1.5).blendMode(.destinationOut) }
                        .padding(.top, 1)
                }
            }
            .compositingGroup()
    }
}
