import FritzChatUI
import FritzUpdates
import SwiftUI

struct MemoryMenuView: View {
    let menu: MemoryMenuController
    @ObservedObject private var updater: AppUpdater
    @Environment(\.colorScheme) private var system
    @State private var contentHeight: CGFloat = 310
    @State private var headerHeight: CGFloat = 90
    @State private var actionsHeight: CGFloat = 116
    @State private var hoveringDetails = false
    private let disclosureLabelHeight: CGFloat = 36
    // The macOS disclosure adds four points above and below its label.
    private var disclosureHeight: CGFloat { disclosureLabelHeight + 8 }

    init(menu: MemoryMenuController) {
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
            VStack(spacing: 10) {
                if menu.customizing {
                    HStack {
                        Text("Show in Menu Bar").fontWeight(.semibold)
                        Spacer()
                        FritzButton("Open Settings") { menu.settings = .display }
                        FritzButton("Done", isPrimary: true) { menu.customizing = false }
                    }
                    .controlSize(.small)
                    .modifier(FritzGlassControlGroup())
                } else if let ram = menu.board.rows.first(where: { $0.id == .ram }) {
                    usageBar(ram)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, menu.customizing ? 10 : 0)
            .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { headerHeight = $0 }

            if menu.customizing {
                readings
            } else {
                if !menu.showingDetails, !menu.board.highlights.isEmpty { readings }
                disclosure
                Divider()
                VStack(spacing: 8) {
                    if let workspace = menu.workspace {
                        MemoryModelActions(menu: menu, workspace: workspace)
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
        @Bindable var menu = menu
        return DisclosureGroup(isExpanded: $menu.showingDetails) {
            // Keep the scrolling cards aligned with the summary, independent
            // of the system disclosure indicator's indentation.
            readings
                .frame(width: MemoryPanel.width)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        } label: {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Text("Details").fontWeight(.medium)
                    Spacer()
                    if !menu.showingDetails, let pressure = menu.board.rows.first(where: { $0.id == .pressure }) {
                        Circle().fill(pressure.tint).frame(width: 7, height: 7)
                        Text("\(pressure.value) pressure").foregroundStyle(pressure.textColor)
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .frame(height: disclosureLabelHeight)
                .contentShape(Rectangle())
                .onHover { hoveringDetails = $0 }
                .onTapGesture { menu.showingDetails.toggle() }
                if menu.showingDetails {
                    FritzButton("Customize") { menu.customizing = true }
                        .controlSize(.small)
                }
            }
            .padding(.trailing, 16)
        }
        .padding(.leading, 16)
        .background(alignment: .top) {
            if hoveringDetails {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.primary.opacity(0.055))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(height: disclosureHeight)
            }
        }
    }

    private var readings: some View {
        let controlsHeight = menu.customizing ? 0 : actionsHeight + disclosureHeight + 2
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if menu.showingDetails {
                    ForEach(menu.board.cards) { card in
                        MemoryCardView(card: card, board: menu.board, menu: menu,
                                       showsRAM: menu.customizing)
                    }
                    if menu.board.cards.isEmpty {
                        FritzButton("Show Hidden Readings") { menu.settings = .display }
                            .frame(maxWidth: .infinity, minHeight: 100)
                    }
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
            .padding(.top, !menu.showingDetails ? 12 : 0)
            .padding(.bottom, menu.showingDetails ? 12 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { contentHeight = $0 }
        }
        .id(menu.showingDetails)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(contentHeight, max(0, menu.panelLimit - headerHeight - controlsHeight)))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(menu.versionLabel).foregroundStyle(.secondary)
            if let version = menu.visibleUpdate {
                FritzButton("Update to \(version)", action: menu.checkUpdates)
                    .lineLimit(1).help("Install Update")
                FritzIconButton("Dismiss update", systemImage: "xmark") { menu.dismissedUpdate = version }
            } else if let message = menu.message {
                Text(message).foregroundStyle(.blue).lineLimit(1)
            }
            Spacer(minLength: 0)
            FritzIconButton("Copy as Markdown", systemImage: "doc.on.doc", action: menu.copyMarkdown)
                .frame(width: 28).help("Copy visible readings as Markdown")
        }
        .modifier(FritzGlassControlGroup())
        .controlSize(.small)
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
            FritzButton(action: menu.openRecovery) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.circle")
                    Text("Memory")
                }
                .fixedSize()
                .frame(maxWidth: .infinity)
            }
            .help("Recover Memory").accessibilityLabel("Recover Memory")
            refreshButton.frame(width: 28)
            FritzIconMenu("Hancho actions", systemImage: "gearshape") {
                if let model = menu.workspace?.status {
                    Button("Model Status…", systemImage: "info.circle") {
                        menu.openHancho()
                        menu.selectedStatus = model
                    }
                }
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
        .foregroundStyle(.primary)
        .font(.system(size: 12, weight: .medium))
        .lineLimit(1)
    }
}

private struct MemoryModelActions: View {
    let menu: MemoryMenuController
    let workspace: Workspace

    var body: some View {
        let selection = menu.modelSelection
        let model = workspace.status.flatMap { $0.id == selection ? $0 : nil }
        let name = selection.map { id in
            menu.board.options.privacy ? "Local Model" : model?.name ?? workspace.modelName(id)
        }
        HStack(spacing: 8) {
            FritzButton { menu.pickingModel = true } label: {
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
            if workspace.reply != nil {
                FritzButton("Stop", action: workspace.stop).help("Stop generating the current reply")
            } else if let ticket = workspace.api.activeTicket {
                FritzButton("Stop API") { workspace.stopAPIRequest(ticket) }
                    .help("Stop the current Local API request")
            } else {
                ModelLoadButton(workspace: workspace, id: selection, name: name ?? "model", menu: menu)
                    .fixedSize()
            }
        }
        .modifier(FritzGlassControlGroup())
    }
}
