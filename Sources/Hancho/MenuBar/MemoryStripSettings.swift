import FritzChatUI
import SettingsUI
import SwiftUI

/// Compare every style with the same pins, even before a first model load.
/// These examples never read the user's model, history or memory statistics.
enum MemoryStripExample: String, CaseIterable {
    case idle = "Idle"
    case starting = "Starting"
    case loading = "Loading"
    case preparing = "Preparing Context"
    case loaded = "Model Loaded"
    case running = "Generating"
    case stopping = "Stopping"
    case warning = "Pressure Warning"
    case critical = "Critical Pressure"
    case update = "Update Available"
    case warningUpdate = "Warning + Update"
    case unavailable = "No Reading"
    case privacy = "Privacy Mode"

    @MainActor func strip(_ style: MemoryOptions.StripStyle) -> MemoryStrip {
        let pressure: DispatchSource.MemoryPressureEvent = switch self {
        case .critical: .critical
        case .warning, .warningUpdate: .warning
        default: .normal
        }
        let phase: LocalModelStatus.Phase? = switch self {
        case .idle, .unavailable, .privacy: nil
        case .starting, .loading, .preparing: .starting
        case .running: .running
        case .stopping: .stopping
        default: .loaded
        }
        let free = switch self {
        case .idle: "58%"
        case .unavailable: "—"
        case .critical: "6%"
        case .warning, .warningUpdate: "17%"
        default: "42%"
        }
        var cards = [MemoryCard(id: .system, title: MemorySource.system.rawValue,
                                readings: [MemoryReading(.ram, free)], details: [])]
        let model = phase.map {
            LocalModelStatus(id: "example", name: "Example Model", phase: $0,
                             loadProgress: self == .loading ? 0.52 : self == .preparing ? 1 : nil)
        }
        if let model {
            let loading = model.phase == .starting
            var buffers = MemoryReading(.buffers, "8.4 GiB", "8.4G")
            if loading {
                buffers = MemoryReading(.buffers, model.title, model.loadingPercentage ?? "…")
                buffers.label = "Loading model"
                buffers.fraction = model.loadProgress
            }
            let window = loading ? MemoryReading(.window, "—") : MemoryReading(.window, "32,768 tokens", "32K")
            cards.append(MemoryCard(id: .model, title: model.toolbarName, readings: [buffers], details: []))
            cards.append(MemoryCard(id: .context, title: MemorySource.context.rawValue, readings: [window], details: []))
        }
        return MemoryStrip(cards: cards, model: model, pressure: pressure, style: style, width: 240,
                           update: self == .update || self == .warningUpdate, privacy: self == .privacy)
    }
}

extension MemoryOptions.StripStyle {
    var explanation: String {
        switch self {
        case .icon: "Show only the status icon. Hover for readings."
        case .compact: "Show the first pin (free RAM by default) or model loading progress."
        case .stacked: "Show the first pin with two more stacked beside it."
        case .pairs: "Group pins by source, pairing values from top to bottom."
        case .labels: "Show a short label above each pinned value."
        }
    }
}

struct MemoryStripSettings: View {
    let menu: MemoryMenuController
    @State private var example: MemoryStripExample? = .loaded

    var body: some View {
        @Bindable var preferences = menu.preferences
        return SettingsForm {
            Section {
                SettingsRow("Show memory in the menu bar") {
                    Toggle("Show memory in the menu bar", isOn: $preferences.options.enabled)
                        .labelsHidden().toggleStyle(.switch)
                }
            } header: {
                HStack {
                    Text("Menu Bar")
                    Spacer()
                    Button("Customize…") { menu.show(page: .display) }
                        .font(.body)
                        .controlSize(.small)
                        .help("Choose readings, alerts and a keyboard shortcut")
                        .disabled(!preferences.options.enabled)
                }
            }
            Section {
                ForEach(MemoryOptions.StripStyle.allCases, id: \.self) { style in
                    let selected = preferences.options.stripStyle == style
                    let strip = example?.strip(style) ?? MemoryStrip(menu.board, width: 240,
                        update: menu.visibleUpdate != nil, style: style)
                    Button { preferences.options.stripStyle = style } label: {
                        HStack(spacing: 8) {
                            Image(systemName: selected ? "circle.inset.filled" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                            Text(style.title)
                            Spacer(minLength: 8)
                            MemoryStripView(strip: strip)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(style.explanation)
                    .accessibilityLabel(style.title)
                    .accessibilityValue(strip.spoken)
                    .accessibilityHint(style.explanation)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            } header: {
                HStack {
                    Text("Style")
                    Spacer()
                    Text("Preview").font(.body)
                    Picker("Preview", selection: $example) {
                        Text("Current Readings").tag(MemoryStripExample?.none)
                            .disabled(!preferences.options.enabled)
                        Divider()
                        ForEach(MemoryStripExample.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                    }
                    .labelsHidden()
                    .font(.body)
                    .controlSize(.small)
                    .frame(width: 154)
                }
            } footer: {
                Text(preferences.options.stripStyle.explanation + (example == nil ? "" : " Previews use sample readings."))
            }
        }
        .onChange(of: preferences.options.enabled) { _, enabled in
            if !enabled, example == nil { example = .loaded }
        }
    }
}
