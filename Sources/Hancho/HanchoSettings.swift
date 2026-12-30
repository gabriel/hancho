import FritzChatUI
import FritzUpdateUI
import FritzUpdates
import SettingsUI
import SwiftUI
import UniformTypeIdentifiers

enum UpdatePreferences {
    static let key = "updateChannel"
    static let channels: [AppUpdateChannel] = [.release, .beta]

    /// The download determines the initial choice only. Installing a later stable
    /// build must not unsubscribe a beta user, or vice versa.
    static func initialChannel(
        defaults: UserDefaults = .standard,
        distribution: String? = Bundle.main.object(forInfoDictionaryKey: "HanchoUpdateChannel") as? String
    ) -> AppUpdateChannel {
        if let saved = channels.first(where: { $0.rawValue == defaults.string(forKey: key) }) {
            return saved
        }
        // A local optimized build shares the distribution bundle ID. It must
        // not preselect Release for a user's first downloaded beta.
        guard let distribution else { return .release }
        let initial: AppUpdateChannel = distribution == "beta" ? .beta : .release
        defaults.set(initial.rawValue, forKey: key)
        return initial
    }
}

struct HanchoSettings: View {
    private enum Pane { case general, models, localAPI, archivedChats, menuBar, updates }
    @State private var selection: Pane? = .general
    @ObservedObject var updater: AppUpdater
    let workspace: Workspace?
    var menu: MemoryMenuController?
    @AppStorage(UpdatePreferences.key) private var channel = AppUpdateChannel.release.rawValue

    private var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return "\(version) (\(build))"
    }

    var body: some View {
        SettingsSplitView(selection: $selection, sidebarWidth: (174, 192, 240)) {
            SettingsSidebarRow("General", systemImage: "gearshape.fill", color: .gray, value: Pane.general)
            if workspace != nil {
                SettingsSidebarRow("Models", systemImage: "cpu", color: .blue, value: Pane.models)
                SettingsSidebarRow("Local API", systemImage: "network", color: .indigo, value: Pane.localAPI)
                SettingsSidebarRow("Archived Chats", systemImage: "archivebox.fill", color: .orange, value: Pane.archivedChats)
            }
            if menu != nil {
                SettingsSidebarRow("Menu Bar", systemImage: "menubar.rectangle", color: .teal, value: Pane.menuBar)
            }
            SettingsSidebarRow("Updates", systemImage: "arrow.down.circle.fill", color: .green, value: Pane.updates)
        } detail: {
            Group {
                if selection == .general {
                    GeneralSettings()
                } else if let menu, selection == .menuBar {
                    menuBar(menu)
                } else if let workspace, selection != .updates {
                    if selection == .localAPI {
                        LocalAPISettings(workspace: workspace)
                    } else if selection == .archivedChats {
                        ArchivedChatsSettings(workspace: workspace)
                    } else {
                        models(workspace)
                    }
                } else {
                    updates
                }
            }
            .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(.system(size: 14))
        .frame(minWidth: 640, idealWidth: 720, minHeight: 400, idealHeight: 500)
        .fritzWindowBackground(resizable: true)
    }

    private func models(_ workspace: Workspace) -> some View {
        SettingsForm {
            Section {
                ModelFolderRow(workspace: workspace)
            } header: {
                Text("Models")
            } footer: {
                if workspace.modelStorage.isOverridden {
                    Text("HANCHO_MODELS_DIR sets the folder for this session.")
                } else if workspace.busy {
                    Text("Wait for the current model operation to finish before changing folders.")
                } else {
                    Text("Hancho uses this folder for catalog models and Hugging Face imports. Existing files stay in place.")
                }
            }
        }
    }

    private func menuBar(_ menu: MemoryMenuController) -> some View {
        @Bindable var preferences = menu.preferences
        return SettingsForm {
            Section {
                SettingsRow("Show memory in the menu bar") {
                    Toggle("Show memory in the menu bar", isOn: $preferences.options.enabled)
                        .labelsHidden().toggleStyle(.switch)
                }
                SettingsRow("Memory panel") {
                    Button("Customize…") { menu.openPreferences() }
                        .disabled(!preferences.options.enabled)
                }
            } header: {
                Text("Menu Bar")
            } footer: {
                Text("Choose the readings you see, set a keyboard shortcut and manage memory alerts.")
            }
        }
    }

    private var updates: some View {
        SettingsForm {
            Section {
                SettingsRow("Hancho", subtitle: "Version \(version)") {
                    Button("Check for Updates") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                }
                AppUpdateChannelPicker(selection: $channel, updater: updater, channels: UpdatePreferences.channels)
                    .disabled(!updater.isConfigured)
                AppUpdateChecksToggle(updater: updater)
            } header: {
                Text("Updates")
            } footer: {
                if !updater.isConfigured {
                    Text("Update checks are unavailable in this development build.")
                } else if updater.startupState == .failed {
                    Text("Couldn’t start the updater. Reopen Hancho or download the latest version from [hancho.app](https://hancho.app).")
                } else if channel == AppUpdateChannel.beta.rawValue {
                    Text("Beta includes early builds and stable releases.")
                } else {
                    Text("Release includes stable versions only.")
                }
            }
        }
    }
}

private struct ArchivedChatsSettings: View {
    private struct RetentionChange {
        let days: Int
        let now: Date
        let count: Int
    }

    let workspace: Workspace
    @Environment(\.openWindow) private var openWindow
    @State private var days = ""
    @State private var pendingDeletion: ArchivedChat?
    @State private var pendingRetention: RetentionChange?
    @State private var search = ""

    private var proposedDays: Int? {
        guard let value = Int(days), (1...3650).contains(value) else { return nil }
        return value
    }

    private var matches: [ArchivedChat] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return workspace.history.archived.filter {
            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let results = matches
        VStack(alignment: .leading, spacing: 12) {
            Text("Archived Chats").bold().accessibilityAddTraits(.isHeader)
            HStack {
                Text("Keep archived chats for")
                TextField("30", text: $days)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 60)
                    .accessibilityLabel("Days to keep archived chats")
                    .onSubmit(apply)
                Text(proposedDays == 1 ? "day" : "days")
                Spacer()
                Button("Apply", action: apply)
                    .disabled(proposedDays == nil || proposedDays == workspace.history.retentionDays)
            }
            if proposedDays == nil {
                Text("Enter a number of days from 1 to 3,650.").foregroundStyle(.red).font(.footnote)
            } else {
                Text("Hancho permanently deletes chats after this period. Restoring a chat archives the current one.")
                    .foregroundStyle(.secondary).font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if workspace.history.archived.isEmpty {
                ContentUnavailableView("No Archived Chats", systemImage: "archivebox",
                                       description: Text("Start a new chat to archive your current conversation."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextField("Search archived chats", text: $search)
                    .textFieldStyle(.roundedBorder)
                if results.isEmpty {
                    ContentUnavailableView.search(text: search)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(results) { chat in
                                archiveRow(chat)
                                Divider()
                            }
                        }
                    }
                }
            }
        }
        .padding(20)
        .onAppear {
            workspace.pruneArchive()
            days = String(workspace.history.retentionDays)
        }
        .alert("Delete Archived Chat?", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { chat in
            Button("Delete", role: .destructive) { workspace.deleteArchivedChat(chat.id) }
            Button("Cancel", role: .cancel) {}
        } message: { chat in
            Text("“\(chat.title)” and its draft will be permanently deleted.")
        }
        .alert("Shorten Archive Retention?", isPresented: Binding(
            get: { pendingRetention != nil }, set: { if !$0 { pendingRetention = nil } }
        ), presenting: pendingRetention) { change in
            Button("Delete and Apply", role: .destructive) {
                workspace.pruneArchive(now: change.now, retentionDays: change.days)
            }
            Button("Cancel", role: .cancel) { days = String(workspace.history.retentionDays) }
        } message: { change in
            if change.count == 1 {
                Text("This will permanently delete one archived chat and its draft now.")
            } else {
                Text("This will permanently delete \(change.count) archived chats and their drafts now.")
            }
        }
    }

    private func apply() {
        guard let value = proposedDays, value != workspace.history.retentionDays else { return }
        let now = Date.now
        let count = workspace.history.expiredCount(after: value, now: now)
        if count > 0 {
            pendingRetention = RetentionChange(days: value, now: now, count: count)
        } else {
            workspace.pruneArchive(now: now, retentionDays: value)
        }
    }

    private func archiveRow(_ chat: ArchivedChat) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(chat.title).lineLimit(2).help(chat.title)
                HStack(spacing: 6) {
                    Text(chat.archivedAt, format: .dateTime.month(.abbreviated).day().year())
                        .fixedSize()
                    if let model = chat.model {
                        Text("·")
                        Text(workspace.modelName(model)).lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Restore") {
                if workspace.restoreChat(chat.id) { openWindow(id: "main") }
            }
            .disabled(!workspace.canReplaceChat)
            .help(workspace.canReplaceChat ? "Restore this chat" : "Stop the current response to restore a chat")
            .accessibilityLabel("Restore \(chat.title)")
            Button("Delete", systemImage: "trash", role: .destructive) { pendingDeletion = chat }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Delete archived chat")
                .accessibilityLabel("Delete \(chat.title)")
        }
        .padding(.vertical, 10)
    }
}

private struct ModelFolderRow: View {
    let workspace: Workspace
    @State private var choosingFolder = false
    @State private var folderError: String?

    var body: some View {
        let storage = workspace.modelStorage
        LabeledContent {
            HStack {
                if !storage.isOverridden, storage.directory.path != storage.defaultDirectory.path {
                    Button("Reset") { select(.success(storage.defaultDirectory)) }
                        .help("Use ~/Models")
                }
                Button("Choose…") { choosingFolder = true }
                    .accessibilityLabel("Choose Model Folder")
            }
            .disabled(workspace.busy || storage.isOverridden)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("Download folder")
                ModelDirectoryLabel(storage.directory)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder], onCompletion: select)
        .fileDialogDefaultDirectory(storage.directory)
        .fileDialogConfirmationLabel("Choose")
        .alert("Couldn’t Change Model Folder", isPresented: Binding(
            get: { folderError != nil }, set: { if !$0 { folderError = nil } }
        )) { Button("OK") {} } message: { Text(folderError ?? "") }
    }

    private func select(_ result: Result<URL, Error>) {
        do { try workspace.setModelsDirectory(result.get()) }
        catch { folderError = error.localizedDescription }
    }
}
