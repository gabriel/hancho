import FritzChatUI
import FritzUpdates
import SwiftUI

struct MemoryMenuView: View {
    let menu: MemoryMenuController
    let selectModel: ((LocalModelStatus) -> Void)?
    @ObservedObject private var updater: AppUpdater
    @Environment(\.colorScheme) private var system
    @State private var contentHeight: CGFloat = 310
    @State private var headerHeight: CGFloat = 90
    @State private var actionsHeight: CGFloat = 116

    init(menu: MemoryMenuController, selectModel: ((LocalModelStatus) -> Void)? = nil) {
        self.selectModel = selectModel
        self.menu = menu
        updater = menu.updater
    }

    private var theme: ColorScheme {
        switch menu.preferences.options.theme {
        case .system: system
        case .light: .light
        case .dark: .dark
        }
    }

    var body: some View {
        // Keep the dashboard mounted behind Settings so Back preserves the
        // scroll position, expanded rows and in-progress customization.
        let inSettings = menu.settings != nil
        let showsRecoveryBar = !inSettings && !menu.pickingModel && !menu.customizing && menu.board.options.amount == .left
            && !menu.board.layout.hidden.contains(.ram)
            && (selectModel == nil || menu.tab == .details || menu.board.layout.pins.contains(.ram) || menu.board.priority.contains { $0.id == .ram })
        ZStack(alignment: .top) {
            if menu.pickingModel, let workspace = menu.workspace {
                LocalModelPicker(workspace: workspace, selection: menu.modelSelection,
                                 menu: menu, select: menu.pickModel, configure: menu.openModels)
            } else {
                dashboard
                    .opacity(inSettings ? 0 : 1)
                    .allowsHitTesting(!inSettings)
                    .accessibilityHidden(inSettings)
                if let page = menu.settings {
                    MemorySettingsView(menu: menu, page: page, preferences: menu.preferences, updater: updater)
                        .frame(height: menu.panelLimit)
                }
            }
        }
        .frame(width: MemoryPanel.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(theme == .dark ? Color(white: 0.125) : .white)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.primary.opacity(0.13), lineWidth: 1).allowsHitTesting(false)
        }
        .environment(\.colorScheme, theme)
        .font(.system(size: 13))
        .buttonStyle(.plain)
        .task(id: showsRecoveryBar) {
            if showsRecoveryBar { await menu.recoveryPreview.observe() }
        }
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            if selectModel != nil {
                chatDashboard
            } else {
                panelDashboard
            }
        }
    }

    private var panelDashboard: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                if menu.customizing {
                    HStack {
                        Text("Show in Menu Bar").fontWeight(.semibold)
                        Spacer()
                        Button("Open Settings") { menu.settings = .display }.foregroundStyle(.blue)
                        Button("Done") { menu.customizing = false }.buttonStyle(.borderedProminent)
                    }
                } else if let ram = menu.board.rows.first(where: { $0.id == .ram }) {
                    usageBar(ram)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, menu.customizing ? 10 : 0)
            .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { headerHeight = $0 }

            if menu.tab == .details, !menu.customizing { disclosure }
            if menu.tab == .details || !menu.board.highlights.isEmpty {
                let controlsHeight = menu.customizing ? 0 : actionsHeight + 42
                readings.frame(height: min(contentHeight, max(0, menu.panelLimit - headerHeight - controlsHeight)))
            }
            if !menu.customizing {
                if menu.tab == .overview { disclosure }
                Divider()
                VStack(spacing: 8) {
                    if let workspace = menu.workspace {
                        MemoryModelActions(menu: menu, workspace: workspace, selectModel: nil)
                            .buttonStyle(.bordered)
                            .frame(height: 28)
                    }
                    appActions.frame(height: 28)
                    footer.frame(height: 24)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 8)
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { actionsHeight = $0 }
            }
        }
    }

    private func usageBar(_ ram: MemoryReading) -> some View {
        Button(action: menu.flipAmount) {
            if menu.board.options.amount == .left, ram.fraction != nil {
                RecoveryBar(usage: .init(system: menu.board.sample.system, appEstimate: menu.recoveryPreview.bytes),
                            peak: ram.peak, currentTint: ram.level == .regular ? .primary : ram.tint)
                    .contentShape(Rectangle())
            } else {
                VStack(spacing: 8) {
                    HStack {
                        Text(ram.label).fontWeight(.medium)
                        Spacer()
                        Text(ram.value + (ram.percent.map { " · " + $0 } ?? "")).monospacedDigit()
                    }
                    MemoryUsageBar(fraction: ram.fraction ?? 0, tint: ram.tint, peak: ram.peak)
                }
                .contentShape(Rectangle())
            }
        }
        .help(ram.help)
        .contextMenu { ram.actions(menu) }
    }

    private var disclosure: some View {
        let showing = menu.tab == .details
        return HStack(spacing: 6) {
            Button {
                menu.tab = showing ? .overview : .details
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showing ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 10)
                    Text(showing ? "Hide more details" : "Show more details")
                }
                .contentShape(Rectangle())
            }
            .accessibilityValue(showing ? "Expanded" : "Collapsed")
            Spacer()
            if showing {
                Button("Customize") { menu.customizing = true }.foregroundStyle(.blue)
            } else if let pressure = menu.board.rows.first(where: { $0.id == .pressure }) {
                Circle().fill(pressure.tint).frame(width: 7, height: 7)
                Text("\(pressure.value) pressure").foregroundStyle(pressure.textColor)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .frame(height: 22)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private var readings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if menu.customizing, selectModel != nil {
                    HStack {
                        Text("Show in Menu Bar").fontWeight(.semibold)
                        Spacer()
                        Button("Open Settings") { menu.settings = .display }.foregroundStyle(.blue)
                    }
                    .padding(.horizontal, 10)
                }
                if menu.tab == .details {
                    ForEach(menu.board.cards) { card in
                        MemoryCardView(card: card, board: menu.board, menu: menu,
                                       showsRAM: selectModel != nil || menu.customizing)
                    }
                    if menu.board.cards.isEmpty {
                        Button("Show Hidden Readings") { menu.settings = .display }
                            .foregroundStyle(.blue).frame(maxWidth: .infinity, minHeight: 100)
                    }
                } else if selectModel != nil {
                    MemoryOverviewView(board: menu.board, menu: menu)
                } else {
                    ForEach(menu.board.highlights) { row in
                        HStack {
                            Text(row.label)
                            Spacer()
                            if let percent = row.percent { Text(percent) }
                            Text(row.value).monospacedDigit()
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(row.textColor)
                        .padding(.horizontal, 4)
                        .help(row.help)
                        .contextMenu { row.actions(menu) }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, menu.tab == .overview || selectModel != nil ? 12 : 0)
            .padding(.bottom, menu.tab == .details ? 12 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { contentHeight = $0 }
        }
        .id(menu.tab)
        .scrollBounceBehavior(.basedOnSize)
    }

    // The chat popover still uses the same tabs as its idle summary.
    @ViewBuilder private var chatDashboard: some View {
        MemoryUsageTabs(MemoryOptions.Tab.allCases, selected: menu.tab, title: \.title) { tab in
            menu.customizing = false
            menu.tab = tab
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 4)
        readings.frame(height: min(contentHeight, max(0, menu.panelLimit - 150)))
        if !menu.customizing, let workspace = menu.workspace {
            MemoryModelActions(menu: menu, workspace: workspace, selectModel: selectModel)
                .frame(height: 28).buttonStyle(.bordered).padding(.horizontal, 16).padding(.vertical, 10)
        }
        Divider()
        chatFooter.frame(height: 50)
    }

    private var chatFooter: some View {
        HStack(spacing: 8) {
            Button {
                menu.refresh()
                menu.announce("Updated now")
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(menu.message ?? menu.versionLabel).fontWeight(.medium)
                    Text("Refresh").foregroundStyle(.secondary)
                }
                .font(.system(size: 11))
                .foregroundStyle(menu.message == nil ? Color.secondary : Color.blue)
                .contentShape(Rectangle())
            }
            .help("Refresh now (⌘R)")
            Spacer(minLength: 0)
            if !menu.customizing {
                Button(action: menu.openRecovery) {
                    Text("Recover Memory")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.blue)
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(.blue.opacity(0.10), in: Capsule())
                }
                .help("Review apps and processes you could close")
            }
            if menu.tab == .details {
                Button {
                    menu.customizing.toggle()
                } label: {
                    HStack(spacing: 6) {
                        if !menu.customizing { Image(systemName: "switch.2") }
                        Text(menu.customizing ? "Done" : "Customize")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(menu.customizing ? Color.white : .primary)
                    .frame(width: 108, height: 28)
                    .background(menu.customizing ? .blue : Color.primary.opacity(0.07), in: Capsule())
                }
            } else {
                Button { menu.copyImage(theme: theme) } label: { MemoryCircle(symbol: "doc.on.doc") }
                    .help("Copy Overview as an image")
                    .accessibilityLabel("Copy Overview as an image")
            }
        }
        .padding(.horizontal, 16)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(menu.versionLabel).foregroundStyle(.secondary)
            if let version = menu.visibleUpdate {
                Button("Update to \(version)", action: menu.checkUpdates)
                    .foregroundStyle(.blue).lineLimit(1).help("Install Update")
                Button { menu.dismissedUpdate = version } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Dismiss update")
            } else if let message = menu.message {
                Text(message).foregroundStyle(.blue).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action: menu.copyMarkdown) {
                Image(systemName: "doc.on.doc").font(.system(size: 13))
                    .frame(width: 28, height: 24).contentShape(Rectangle())
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("Copy as Markdown").help("Copy visible readings as Markdown")
        }
        .font(.system(size: 11.5, weight: .medium))
    }

    private var refreshButton: some View {
        FritzIconButton("Refresh", systemImage: "arrow.clockwise") {
            menu.refresh()
            menu.announce("Updated now")
        }
        .help("Refresh now (⌘R)")
    }

    private var appActions: some View {
        HStack(spacing: 6) {
            FritzButton(action: menu.openHancho) { Text("Open").frame(maxWidth: .infinity) }
                .help("Open Hancho")
            FritzButton(action: menu.openModels) { Text("Models").frame(maxWidth: .infinity) }
                .help("Local Models")
            FritzButton(action: menu.openRecovery) { Text("Recover").frame(maxWidth: .infinity) }
                .help("Recover Memory").accessibilityLabel("Recover Memory")
            refreshButton.frame(width: 28)
            FritzIconMenu("Hancho actions", systemImage: "gearshape") {
                Button("Memory Settings…", systemImage: "gearshape") { menu.settings = .general }
                Button("Hancho Settings…") {
                    menu.dismiss()
                    NSApp.activate()
                    menu.openAppSettings?()
                }
                Button("Undo Layout Change", systemImage: "arrow.uturn.backward", action: menu.preferences.undo)
                    .disabled(!menu.preferences.canUndo)
                Divider()
                Button("Check for Updates…", action: menu.checkUpdates).disabled(!updater.canCheckForUpdates)
                Button("Report an Issue…") {
                    menu.dismiss()
                    NSWorkspace.shared.open(URL(string: "https://github.com/gabriel/hancho/issues/new")!)
                }
                Button("About Hancho") {
                    menu.dismiss()
                    NSApp.activate()
                    NSApp.orderFrontStandardAboutPanel(nil)
                }
                Divider()
                Button("Quit Hancho", action: menu.quit)
            }
            .frame(width: 28)
            .help("Hancho actions and settings (⌘,)")
        }
        .modifier(FritzGlassControlGroup())
        .font(.system(size: 12, weight: .medium))
        .lineLimit(1)
    }
}

struct MemoryCircle: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .medium))
            .frame(width: 28, height: 28)
            .background(.primary.opacity(0.07), in: Circle())
            .contentShape(Circle())
    }
}

private struct MemoryModelActions: View {
    let menu: MemoryMenuController
    let workspace: Workspace
    let selectModel: ((LocalModelStatus) -> Void)?

    var body: some View {
        let selection = menu.modelSelection
        let model = workspace.status.flatMap { $0.id == selection ? $0 : nil }
        let name = selection.map { id in
            menu.board.options.privacy ? "Local Model" : model?.name ?? workspace.modelName(id)
        }
        HStack(spacing: 8) {
            Button { menu.pickingModel = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "cpu")
                    Text(name ?? "Choose Model…")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let model { ModelLoadingProgress(model: model) }
                    Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .help("Choose an installed model")
            if let model, let selectModel {
                Button("Model Status", systemImage: "info.circle") { selectModel(model) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).help("Open Model Status")
            }
            if workspace.reply != nil {
                Button("Stop", action: workspace.stop).help("Stop generating the current reply")
            } else if let ticket = workspace.api.activeTicket {
                Button("Stop API") { workspace.stopAPIRequest(ticket) }
                    .help("Stop the current Local API request")
            } else if let selection, let name {
                ModelLoadButton(workspace: workspace, id: selection, name: name, menu: menu)
                    .fixedSize()
            }
        }
    }
}
