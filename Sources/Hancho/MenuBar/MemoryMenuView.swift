import FritzChatUI
import FritzUpdates
import SwiftUI

struct MemoryMenuView: View {
    let menu: MemoryMenuController
    let selectModel: ((LocalModelStatus) -> Void)?
    @ObservedObject private var updater: AppUpdater
    @Environment(\.colorScheme) private var system
    @State private var contentHeight: CGFloat = 310
    @State private var actionsHeight: CGFloat = 0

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
        let showsRecoveryBar = !inSettings && !menu.customizing && menu.board.options.amount == .left
            && !menu.board.layout.hidden.contains(.ram)
            && (menu.tab == .details || menu.board.layout.pins.contains(.ram) || menu.board.priority.contains { $0.id == .ram })
        ZStack(alignment: .top) {
            dashboard
                .opacity(inSettings ? 0 : 1)
                .allowsHitTesting(!inSettings)
                .accessibilityHidden(inSettings)
            if let page = menu.settings {
                MemorySettingsView(menu: menu, page: page, preferences: menu.preferences, updater: updater)
                    .frame(height: menu.panelLimit)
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
            MemoryUsageTabs(MemoryOptions.Tab.allCases, selected: menu.tab, title: \.title) { tab in
                menu.customizing = false
                menu.tab = tab
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 4)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if menu.customizing {
                        HStack {
                            Text("Show in Menu Bar").fontWeight(.semibold)
                            Spacer()
                            Button("Open Settings") { menu.settings = .display }.foregroundStyle(.blue)
                        }
                        .padding(.horizontal, 10)
                    } else if selectModel == nil, let version = menu.updateVersion, version != menu.dismissedUpdate {
                        HStack {
                            Text("Update \(version) available").lineLimit(1)
                            Spacer()
                            Button("Install Update", action: menu.checkUpdates).foregroundStyle(.blue)
                            Button { menu.dismissedUpdate = version } label: { Image(systemName: "xmark") }
                                .accessibilityLabel("Dismiss update")
                        }.padding(10).memoryUsageCard()
                    }
                    if menu.tab == .overview {
                        MemoryOverviewView(board: menu.board, menu: menu)
                    } else {
                        ForEach(menu.board.cards) { card in
                            MemoryCardView(card: card, board: menu.board, menu: menu)
                        }
                        if menu.board.cards.isEmpty {
                            Button("Show Hidden Readings") { menu.settings = .display }
                                .foregroundStyle(.blue).frame(maxWidth: .infinity, minHeight: 100)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, menu.customizing ? 12 : 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = ceil($0) }
            }
            .id(menu.tab)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(contentHeight, max(0, menu.panelLimit - 96 - actionsHeight)))
            VStack(spacing: 8) {
                if !menu.customizing {
                    if let workspace = menu.workspace {
                        MemoryModelActions(menu: menu, workspace: workspace, selectModel: selectModel)
                            .frame(height: 28)
                    }
                    if selectModel == nil { appActions.frame(height: 28) }
                }
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 16)
            .padding(.top, menu.customizing ? 0 : 8)
            .padding(.bottom, menu.customizing ? 0 : 12)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { actionsHeight = ceil($0) }
            Divider()
            footer.frame(height: 50)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                menu.refresh()
                menu.announce("Updated now")
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
                    Text(menu.message ?? "Hancho \(version)").fontWeight(.medium)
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
                    ViewThatFits(in: .horizontal) {
                        Text("Recover Memory…").fixedSize()
                        Text("Recover…").fixedSize()
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(.blue.opacity(0.10), in: Capsule())
                }
                .layoutPriority(menu.tab == .overview ? 1 : 0)
                .accessibilityLabel("Recover Memory")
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

    private var appActions: some View {
        HStack(spacing: 8) {
            Button(action: menu.openHancho) { Text("Open Hancho").frame(maxWidth: .infinity) }
            Button(action: menu.openModels) { Text("Local Models").frame(maxWidth: .infinity) }
            Menu {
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
            } label: { MemoryCircle(symbol: "gearshape") }
                .menuIndicator(.hidden)
                .menuStyle(.button)
                .buttonStyle(.plain)
                .accessibilityLabel("Hancho actions")
                .help("Hancho actions and settings (⌘,)")
        }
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
        HStack(spacing: 8) {
            if let model = workspace.status {
                let name = menu.board.options.privacy ? "Local Model" : model.name
                let label = Label(name, systemImage: "cpu")
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("\(name) · \(model.title)")
                if let selectModel {
                    Button { selectModel(model) } label: {
                        HStack(spacing: 4) {
                            label
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens Model Status")
                } else {
                    label
                }
                activeAction(model).fixedSize()
            } else if workspace.reply != nil {
                Text("Starting…").frame(maxWidth: .infinity, alignment: .leading)
                Button("Stop", action: workspace.stop)
            } else {
                loadControls
            }
        }
    }

    @ViewBuilder private var loadControls: some View {
        let models = workspace.models.filter { workspace.installed.contains($0.id) }
        let selected = models.first { $0.id == menu.loadModelID }
            ?? models.first { $0.id == workspace.history.chat.model }
            ?? models.first
        let selection = Binding(get: { selected?.id }, set: { menu.loadModelID = $0 })
        Picker("Model to load", selection: selection) {
            if models.isEmpty {
                Text("No installed models").tag(String?.none)
            }
            ForEach(Array(models.enumerated()), id: \.element.id) { index, model in
                Text(menu.board.options.privacy ? "Model \(index + 1)" : model.name).tag(Optional(model.id))
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(menu.board.options.privacy ? "Model to load" : selected?.name ?? "Install a model in Local Models")
        .disabled(models.isEmpty || workspace.busy)
        Button("Load") {
            if let selected, workspace.status == nil { workspace.toggle(selected.id) }
        }
        .fixedSize()
        .disabled(selected.map { !workspace.canToggle($0.id) } ?? true)
        .help("Load the selected model")
    }

    @ViewBuilder private func activeAction(_ model: LocalModelStatus) -> some View {
        if workspace.reply != nil {
            Button("Stop", action: workspace.stop).help("Stop generating the current reply")
        } else if let ticket = workspace.api.activeTicket {
            Button("Stop API") { workspace.stopAPIRequest(ticket) }
                .help("Stop the current Local API request")
        } else {
            let starting = model.phase == .starting
            Button(starting ? "Cancel" : "Unload") {
                if workspace.status?.id == model.id { workspace.toggle(model.id) }
            }
            .disabled(!workspace.canToggle(model.id))
            .help(starting ? "Cancel the model load" : "Release the loaded model and its context")
        }
    }
}
