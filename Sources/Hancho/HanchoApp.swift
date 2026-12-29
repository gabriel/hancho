import FritzChatUI
import FritzUpdateUI
import FritzUpdates
import SwiftUI

@main
struct HanchoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Scene {
        Window("Hancho", id: "main") {
            switch delegate.workspace {
            case .success(let workspace):
                ChatWindow(workspace: workspace)
                    .onAppear(perform: connectMenu)
                    .task {
                        while !Task.isCancelled {
                            await workspace.refreshCatalog()
                            do { try await Task.sleep(for: .seconds(6 * 60 * 60)) }
                            catch { return }
                        }
                    }
            case .failure(let error):
                ContentUnavailableView("Couldn’t Open Chats", systemImage: "exclamationmark.triangle",
                                       description: Text(error.localizedDescription))
                    .frame(minWidth: 440, minHeight: 320)
                    .fritzWindowBackground()
                    .onAppear(perform: connectMenu)
            }
        }
        .defaultSize(width: 960, height: 760)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesCommand(updater: delegate.updater)
                if delegate.memoryMenu.preferences.options.enabled {
                    Button("Show Memory in Menu Bar") { delegate.memoryMenu.toggle() }
                }
            }
            if case .success(let workspace) = delegate.workspace {
                ChatWorkspaceCommands(
                    canStartChat: workspace.history.project != nil && workspace.editor == nil,
                    canCreateProject: workspace.editor == nil, canStop: workspace.reply != nil,
                    newChat: workspace.newChat, newProject: workspace.newProject, stop: workspace.stop,
                    chatActions: {
                        Divider()
                        let canEdit = workspace.editor == nil && workspace.history.chat != nil
                        Button("Rename Chat…") {
                            openWindow(id: "main")
                            workspace.renamingChat = workspace.history.chat
                        }
                        .disabled(!canEdit)
                        Button("Delete Chat…", role: .destructive) {
                            openWindow(id: "main")
                            workspace.deletingChat = workspace.history.chat
                        }
                        .disabled(!canEdit || workspace.reply?.chat == workspace.history.chat?.id)
                    }, modelActions: {
                        Button("Open GGUF…") {
                            openWindow(id: "local-models")
                            workspace.chooseFile()
                        }
                        .keyboardShortcut("o")
                        .disabled(workspace.busy)
                    }
                )
            }
        }
        Settings {
            HanchoSettings(updater: delegate.updater, workspace: try? delegate.workspace.get(), menu: delegate.memoryMenu)
                .onAppear(perform: connectMenu)
        }
        .defaultSize(width: 500, height: 470)
        .windowResizability(.contentMinSize)
        .fritzWindowStyle()

        LocalModelsWindow {
            switch delegate.workspace {
            case .success(let workspace): LocalModelsView(workspace: workspace)
            case .failure(let error):
                ContentUnavailableView("Couldn’t Open Models", systemImage: "exclamationmark.triangle",
                                       description: Text(error.localizedDescription))
            }
        }
    }

    private func connectMenu() {
        delegate.memoryMenu.openWindow = { [openWindow] id in openWindow(id: id) }
        delegate.memoryMenu.openAppSettings = { [openSettings] in openSettings() }
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate {
    let updater = AppUpdater(updateChannel: UpdatePreferences.initialChannel())
    let workspace: Result<Workspace, Error>
    lazy var memoryMenu = MemoryMenuController(workspace: try? workspace.get(), updater: updater)
    private var shuttingDown = false

    override init() {
        workspace = Result {
            let environment = ProcessInfo.processInfo.environment
            let storage = ModelStorage(override: environment["HANCHO_MODELS_DIR"].map { URL(filePath: $0) })
            let dataID = Bundle.main.object(forInfoDictionaryKey: "HanchoDataIdentifier") as? String
                ?? Bundle.main.bundleIdentifier ?? "dev.fritz.Hancho"
            let database: URL
            if let directory = environment["HANCHO_DATA_DIR"] {
                database = URL(filePath: directory).appending(path: "\(dataID).sqlite")
            } else {
                database = try PreviousChats.database(in: .applicationSupportDirectory, bundleID: dataID)
            }
            let catalog = database.deletingLastPathComponent().appending(path: "\(dataID)-model-catalog-v1.signed")
            return try Workspace(database: database, modelStorage: storage, runtime: NativeRuntime(catalogURL: catalog))
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        FritzSheetTermination.install()
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] == nil && environment["HANCHO_SNAPSHOTS"] == nil {
            memoryMenu.start()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        memoryMenu.stop()
        guard case .success(let workspace) = workspace else { return .terminateNow }
        guard !shuttingDown else { return .terminateCancel }
        shuttingDown = true
        Task {
            await workspace.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
