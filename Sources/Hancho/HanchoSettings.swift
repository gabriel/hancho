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
        SettingsForm {
            if let workspace {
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
            if let menu {
                @Bindable var preferences = menu.preferences
                Section("Menu Bar") {
                    SettingsRow("Show memory in the menu bar") {
                        Button("Customize…") { menu.openPreferences() }
                            .disabled(!preferences.options.enabled)
                        Toggle("Show memory in the menu bar", isOn: $preferences.options.enabled)
                            .labelsHidden().toggleStyle(.switch)
                    }
                }
            }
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
        .font(.system(size: 14))
        .frame(minWidth: 440, idealWidth: 440, minHeight: 360)
        .fritzWindowBackground(resizable: true)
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
