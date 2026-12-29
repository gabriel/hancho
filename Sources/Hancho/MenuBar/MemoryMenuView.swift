import FritzUpdates
import SwiftUI

struct MemoryMenuView: View {
    let menu: MemoryMenuController
    @ObservedObject private var updater: AppUpdater
    @Environment(\.colorScheme) private var system
    @State private var contentHeight: CGFloat = 310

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
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            // NSWindow.setFrame lays out its content synchronously. Finish
            // SwiftUI's current layout pass before fitting the window to it.
            DispatchQueue.main.async { [menu] in menu.resize(to: height) }
        }
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(MemoryOptions.Tab.allCases, id: \.self) { tab in
                    let selected = menu.tab == tab
                    Button {
                        menu.customizing = false
                        menu.tab = tab
                    } label: {
                        Text(tab.title)
                            .fontWeight(selected ? .semibold : .regular)
                            .foregroundStyle(selected ? .primary : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 25)
                            .background {
                                if selected {
                                    Capsule()
                                        .fill(theme == .dark ? Color(white: 0.35) : .white)
                                        .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(2)
            .background(.primary.opacity(0.07), in: Capsule())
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
                    } else if let version = menu.updateVersion, version != menu.dismissedUpdate {
                        HStack {
                            Text("Update \(version) available").lineLimit(1)
                            Spacer()
                            Button("Install Update", action: menu.checkUpdates).foregroundStyle(.blue)
                            Button { menu.dismissedUpdate = version } label: { Image(systemName: "xmark") }
                                .accessibilityLabel("Dismiss update")
                        }.padding(10).memoryCard()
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
                    if !menu.customizing { MemoryModelActions(menu: menu) }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = ceil($0) }
            }
            .id(menu.tab)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(contentHeight, menu.panelLimit - 96))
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
            Menu {
                Button("Open Hancho", systemImage: "macwindow", action: menu.openHancho)
                Button("Local Models…", systemImage: "cpu", action: menu.openModels)
                Divider()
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
        .padding(.horizontal, 16)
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

extension View {
    func memoryCard() -> some View {
        background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.primary.opacity(0.065), lineWidth: 0.7).allowsHitTesting(false)
            }
    }
}

private struct MemoryModelActions: View {
    let menu: MemoryMenuController

    var body: some View {
        HStack(spacing: 6) {
            Button("Open Hancho", action: menu.openHancho)
            Spacer()
            if let workspace = menu.workspace, workspace.reply != nil {
                Button("Stop", action: workspace.stop).help("Stop generating the current reply")
            } else if let workspace = menu.workspace, let ticket = workspace.api.activeTicket {
                Button("Stop API") { workspace.stopAPIRequest(ticket) }
                    .help("Stop the current Local API request")
            } else if let workspace = menu.workspace, let model = workspace.status, model.phase == .loaded {
                Button("Unload") { workspace.toggle(model.id) }
                    .disabled(!workspace.canToggle(model.id))
                    .help("Release the loaded model and its context")
            } else if let workspace = menu.workspace, let model = workspace.status, model.phase == .starting {
                Button("Cancel") { workspace.toggle(model.id) }
                    .disabled(!workspace.canToggle(model.id))
                    .help("Cancel the model load")
            } else if let workspace = menu.workspace, workspace.status == nil, let selected = workspace.selectedModel,
                      workspace.canToggle(selected.id) {
                Button("Load") { workspace.toggle(selected.id) }
                    .help(menu.board.options.privacy ? "Load the selected model" : "Load \(selected.name)")
            }
            Button("Local Models", action: menu.openModels)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 4)
    }
}
