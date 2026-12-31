import FritzChatUI
import SwiftUI

extension MemoryReading {
    var tint: Color {
        if level == .critical { return .red }
        if level == .warning || alerts.contains(.falling) { return .orange }
        if id == .pressure, value == "Normal" { return .green }
        return .blue
    }

    var textColor: Color {
        level == .regular && !alerts.contains(.falling) ? .secondary : tint
    }

    @MainActor @ViewBuilder
    func actions(_ menu: MemoryMenuController) -> some View {
        let selected = menu.preferences.layout.pins.contains(id)
        Button(selected ? "Remove from Menu Bar" : "Show in Menu Bar",
               systemImage: selected ? "pin.slash" : "pin") { menu.preferences.togglePin(id) }
        Button("Hide \(label)", systemImage: "eye.slash") {
            menu.preferences.edit { $0.hidden.insert(id) }
            menu.announce("Hidden · ⌘Z to undo")
        }
    }
}

struct MemoryCardView: View {
    let card: MemoryCard
    let board: MemoryBoard
    var menu: MemoryMenuController?
    var appEstimate: RecoveryEstimate?
    var showsRAM = true
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false
    @State private var target: String?

    private var editing: Bool { menu?.customizing == true }
    private var hasHistory: Bool { card.id == .system && !board.layout.hidden.contains(.ram) }
    private var hasDetails: Bool { hasHistory || !card.details.isEmpty || card.readings.contains { $0.id.inDetails } }
    private var expanded: Bool { menu?.expanded.contains(card.id) ?? hasDetails }
    private var editableDetails: Bool { menu != nil && !editing && hasDetails }
    private var visibleRows: [MemoryReading] {
        card.visibleReadings(expanded: editing || expanded, pins: board.layout.pins, showsRAM: showsRAM)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
                .memoryDropTarget(editing) { items, _ in
                    guard editing, let source = items.first.flatMap(MemorySource.init(rawValue:)) else { return false }
                    menu?.preferences.edit { $0.move(source, to: card.id, grouping: board.options) }
                    return true
                } isTargeted: { on in target = on && editing ? card.id.rawValue : nil }
                .contextMenu { if let menu { cardActions(menu) } }
            VStack(spacing: 0) {
                ForEach(visibleRows) { row in
                    Group {
                        if let menu, editing { checkbox(row, menu) }
                        else { reading(row) }
                    }
                    .frame(minHeight: editing ? 26 : 24)
                    .contentShape(Rectangle())
                    .contextMenu {
                        if let menu {
                            row.actions(menu)
                            Divider()
                            cardActions(menu)
                        }
                    }
                    .memoryDropTarget(editing) { items, _ in
                        guard editing, let source = items.first.flatMap(MemoryMetric.init(rawValue:)),
                              source.source == row.id.source else { return false }
                        menu?.preferences.edit { $0.move(source, to: row.id) }
                        return true
                    } isTargeted: { on in target = on && editing ? row.id.rawValue : nil }
                }
                if expanded && !editing && (hasHistory || !card.details.isEmpty) {
                    Divider().padding(.vertical, 6)
                    if hasHistory { MemoryTrend(board: board) }
                    ForEach(card.details) { detail in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(detail.id).fixedSize()
                            Spacer(minLength: 0)
                            Text(detail.value).multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .padding(.vertical, 3)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .memoryUsageCard()
        }
        .onHover { hovered = $0 }
    }

    private var heading: some View {
        HStack(spacing: 4) {
            Text(card.title).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(target == card.id.rawValue ? .blue : Color.primary)
            if editableDetails {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    private var header: some View {
        HStack(spacing: 6) {
            if editableDetails, let menu {
                Button { menu.expanded.formSymmetricDifference([card.id]) } label: { heading }
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    .help(expanded ? "Hide details" : "Show details")
            } else {
                heading.help(card.title)
            }
            Spacer(minLength: 2)
            if let info = card.subtitle, !editing {
                Text(info)
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .onTapGesture { if card.id == .attempt { menu?.flipTime() } }
            }
            if !editing, hovered, let menu {
                FritzIconButton("Copy \(card.title) as an image", systemImage: "doc.on.doc") {
                    menu.copyImage(card: card, theme: scheme)
                }
                .controlSize(.small).help("Copy as an image")
            }
            Image(systemName: card.id.symbol)
                .font(.system(size: 14)).foregroundStyle(.secondary)
            if editing { grip(card.id.rawValue) }
        }
        .lineLimit(1)
        .frame(minHeight: 20)
    }

    private func grip(_ value: String) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 13, weight: .medium)).foregroundStyle(.tertiary)
            .frame(width: 18, height: 20).contentShape(Rectangle())
            .draggable(value) { Text(value).padding(6).background(.regularMaterial, in: Capsule()) }
            .help("Drag to reorder")
    }

    private func checkbox(_ row: MemoryReading, _ menu: MemoryMenuController) -> some View {
        HStack(spacing: 6) {
            let selected = board.layout.pins.contains(row.id)
            Button {
                menu.preferences.togglePin(row.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 16))
                        .foregroundStyle(selected ? Color.blue : .secondary.opacity(0.55))
                    Text(row.label).foregroundStyle(target == row.id.rawValue ? Color.blue : .primary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .accessibilityValue(selected ? "Selected" : "Unselected")
            grip(row.id.rawValue)
        }
    }

    @ViewBuilder private func reading(_ row: MemoryReading) -> some View {
        if row.id == .ram, board.options.amount == .left, row.fraction != nil {
            RecoveryBar(usage: .init(system: board.sample.system, appEstimate: menu?.recoveryPreview.bytes ?? appEstimate),
                        peak: row.peak, currentTint: row.level == .regular ? .primary : row.tint)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
                .onTapGesture { menu?.flipAmount() }
                .help(row.help)
        } else {
            standardReading(row)
        }
    }

    private func standardReading(_ row: MemoryReading) -> some View {
        HStack(spacing: 9) {
            Text(row.label)
                .frame(width: row.percent == nil ? nil : 96, alignment: .leading)
            if let percent = row.percent {
                MemoryUsageBar(fraction: row.fraction ?? 0, tint: row.tint, peak: row.peak)
                Text(percent).foregroundStyle(row.textColor).frame(minWidth: 38, alignment: .trailing)
            } else { Spacer(minLength: 0) }
            Text(row.value)
                .foregroundStyle(row.textColor)
                .frame(minWidth: row.percent == nil ? 0 : 82, alignment: .trailing)
                .layoutPriority(1)
        }
        .font(.system(size: 12.5)).monospacedDigit()
        .lineLimit(1)
        .contentShape(Rectangle())
        .onTapGesture {
            if row.isLimit { menu?.flipAmount() }
            else if row.id == .outcome { menu?.flipTime() }
            else if editableDetails { menu?.expanded.formSymmetricDifference([card.id]) }
        }
        .accessibilityElement(children: .combine)
        .help(row.help)
    }

    @ViewBuilder private func cardActions(_ menu: MemoryMenuController) -> some View {
        Button("Refresh", systemImage: "arrow.clockwise") { menu.refresh() }
        Button("Local Models…", systemImage: "cpu", action: menu.openModels)
        if card.id == .model || card.id == .context {
            Toggle("Combine Model and Context", isOn: Binding(
                get: { menu.preferences.options.combineModel },
                set: { menu.preferences.options.combineModel = $0 }))
        }
        if card.id == .system || card.id == .swap {
            Toggle("Combine Memory and Swap", isOn: Binding(
                get: { menu.preferences.options.combineSystem },
                set: { menu.preferences.options.combineSystem = $0 }))
        }
        Button("Copy \(card.title) as Image", systemImage: "doc.on.doc") { menu.copyImage(card: card, theme: scheme) }
    }
}

private extension View {
    /// Drop targets are AppKit views. Keep them out of both normal browsing
    /// and the off-screen image renderer.
    @ViewBuilder func memoryDropTarget(
        _ editing: Bool, action: @escaping ([String], CGPoint) -> Bool,
        isTargeted: @escaping (Bool) -> Void
    ) -> some View {
        if editing {
            dropDestination(for: String.self, action: action, isTargeted: isTargeted)
        } else {
            self
        }
    }
}

extension MemoryMenuController {
    func flipAmount() {
        preferences.options.amount = preferences.options.amount == .left ? .used : .left
    }

    func flipTime() {
        preferences.options.time = preferences.options.time == .relative ? .exact : .relative
    }

    /// Render just this SwiftUI content. Never capture the desktop, the chat
    /// window, notifications or the user's other menu bar items.
    func copyImage(card: MemoryCard, theme: ColorScheme) {
        let image = shareImage(card: card, theme: theme)
        guard let image, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            announce("Couldn’t copy image")
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        announce(pasteboard.setData(data, forType: .png) ? "Image copied" : "Couldn’t copy image")
    }

    private var shareBoard: MemoryBoard {
        var options = board.options
        options.privacy = options.privacy || options.maskScreenSharing
        return MemoryBoard(sample: board.sample, options: options, layout: board.layout)
    }

    var versionLabel: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return "Hancho \(version)"
    }

    var visibleUpdate: String? {
        guard let version = updateVersion, version != dismissedUpdate else { return nil }
        return version
    }

    func copyMarkdown() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        announce(pasteboard.setString(markdown, forType: .string) ? "Markdown copied" : "Couldn’t copy")
    }

    /// Include the whole scrollable list, but only the cards and rows the user has disclosed.
    var markdown: String {
        let snapshot = shareBoard
        var lines = ["# " + versionLabel, ""]
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: #"([\\*_\[\]<>])"#, with: #"\\$1"#, options: .regularExpression)
        }
        func field(_ label: String, _ value: String) {
            lines.append("- **\(escape(label))** \(escape(value))")
        }
        func reading(_ row: MemoryReading) {
            field(row.label, [row.percent, row.value].compactMap { $0 }.joined(separator: " · "))
        }
        if let ram = snapshot.rows.first(where: { $0.id == .ram }) {
            if snapshot.options.amount == .left, ram.fraction != nil {
                let bar = RecoveryBar(usage: .init(system: snapshot.sample.system, appEstimate: recoveryPreview.bytes))
                for part in bar.summary { field(part.id, part.value) }
            } else {
                reading(ram)
            }
        }
        if showingDetails {
            for card in snapshot.cards {
                let heading = [card.title, card.subtitle].compactMap { $0 }.joined(separator: " · ")
                lines += ["", "## " + escape(heading), ""]
                let open = expanded.contains(card.id)
                for row in card.visibleReadings(expanded: open, pins: snapshot.layout.pins, showsRAM: false) {
                    reading(row)
                }
                if open {
                    if card.id == .system, !snapshot.layout.hidden.contains(.ram) {
                        let history = MemoryTrend(board: snapshot).summary
                        field(history.id, history.value)
                    }
                    for detail in card.details { field(detail.id, detail.value) }
                }
            }
        } else {
            for row in snapshot.highlights { reading(row) }
            if let pressure = snapshot.rows.first(where: { $0.id == .pressure }) { reading(pressure) }
        }
        if let workspace {
            lines.append("")
            if let selection = modelSelection {
                let active = snapshot.sample.model.flatMap { $0.id == selection ? $0 : nil }
                let name = snapshot.options.privacy ? "Local Model" : active?.name ?? workspace.modelName(selection)
                field("Selected model", name)
                field("Status", active?.title ?? "Not loaded")
            } else {
                field("Selected model", "None")
            }
        }
        if let version = visibleUpdate { field("Update available", version) }
        return lines.joined(separator: "\n")
    }

    func shareImage(card: MemoryCard, theme: ColorScheme) -> CGImage? {
        let snapshot = shareBoard
        guard let safe = snapshot.cards.first(where: { $0.id == card.id }) else { return nil }
        let picture = VStack(alignment: .leading, spacing: 12) {
            MemoryCardView(card: safe, board: snapshot, appEstimate: recoveryPreview.bytes)
            Text("Hancho · Memory").font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: MemoryPanel.width)
        .background(theme == .dark ? Color(white: 0.125) : .white)
        .environment(\.colorScheme, theme)
        let renderer = ImageRenderer(content: picture)
        renderer.scale = 2
        return renderer.cgImage
    }
}
