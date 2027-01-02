import FritzChatUI
import FritzUpdateUI
import FritzUpdates
import SwiftUI

@main
private enum HanchoEntry {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().first == "--codex-key" {
            exit(LocalAPIKeys.provideCodexKey(CommandLine.arguments))
        }
        HanchoApp.main()
    }
}

struct HanchoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    private var preferences = AppearancePreferences()

    var body: some Scene {
        Window("Hancho", id: "main") {
            switch delegate.workspace {
            case .success(let workspace):
                ChatWindow(workspace: workspace, memoryMenu: delegate.memoryMenu)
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
        .onChange(of: preferences.appearance, initial: true) {
            preferences.appearance.apply(to: NSApplication.shared)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesCommand(updater: delegate.updater)
                if delegate.memoryMenu.preferences.options.enabled {
                    Button("Toggle Memory Panel") { delegate.memoryMenu.toggle() }
                }
            }
            if case .success(let workspace) = delegate.workspace {
                CommandGroup(replacing: .newItem) {
                    Button("New Chat") {
                        openWindow(id: "main")
                        workspace.newChat()
                    }
                    .keyboardShortcut("n")
                    .disabled(!workspace.canReplaceChat)
                }
                CommandMenu("Chat") {
                    Button("Show Chat") { openWindow(id: "main") }.keyboardShortcut("1")
                    Button("Stop Response", action: workspace.stop)
                        .keyboardShortcut(".")
                        .disabled(workspace.reply == nil && !workspace.waitingForAPI)
                    Divider()
                    Button("Rename Chat…") {
                        openWindow(id: "main")
                        workspace.renamingChat = workspace.history.chat
                    }
                    Button("Delete Chat…", role: .destructive) {
                        openWindow(id: "main")
                        workspace.deletingChat = workspace.history.chat
                    }
                    .disabled(!workspace.canReplaceChat)
                }
                CommandMenu("Models") {
                    Button("Local Models…") { openWindow(id: "local-models") }
                    Button("Open Model…") {
                        openWindow(id: "local-models")
                        workspace.chooseFile()
                    }
                    .keyboardShortcut("o")
                    .disabled(workspace.busy)
                }
            }
        }
        Settings {
            HanchoSettings(updater: delegate.updater, workspace: try? delegate.workspace.get(), menu: delegate.memoryMenu)
                .tint(preferences.theme.accent)
                .onAppear(perform: connectMenu)
        }
        .defaultSize(width: 720, height: 500)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .fritzWindowStyle()

        Window("Memory Recovery", id: "memory-recovery") {
            MemoryRecoveryView().tint(preferences.theme.accent)
        }
        .defaultSize(width: 640, height: 580)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)

        LocalModelsWindow {
            switch delegate.workspace {
            case .success(let workspace): LocalModelsView(workspace: workspace).tint(preferences.theme.accent)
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
    private var archiveCleanup: Task<Void, Never>?

    override init() {
        workspace = Result {
            let environment = ProcessInfo.processInfo.environment
            let storage = ModelStorage(override: environment["HANCHO_MODELS_DIR"].map { URL(filePath: $0) })
            let dataID = LocalAPIKeys.dataID
            let directory = environment["HANCHO_DATA_DIR"].map { URL(filePath: $0) }
                ?? URL.applicationSupportDirectory.appending(path: "Hancho")
            let database = directory.appending(path: "\(dataID)-chat.sqlite")
            let catalog = directory.appending(path: "\(dataID)-model-catalog-v2.signed")
            let api = environment["HANCHO_DATA_DIR"] == nil
                ? LocalAPI(defaults: .standard, keys: LocalAPIKeys(service: "\(dataID).local-api"), codex: .system)
                : LocalAPI()
            return try Workspace(database: database, modelStorage: storage, runtime: NativeRuntime(catalogURL: catalog, api: api))
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        FritzSheetTermination.install()
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] == nil && environment["HANCHO_SNAPSHOTS"] == nil {
            memoryMenu.start()
        }
        guard case .success(let workspace) = workspace else { return }
        Task { await workspace.api.resume() }
        archiveCleanup = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3600)) }
                catch { return }
                workspace.pruneArchive()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if case .success(let workspace) = workspace { workspace.pruneArchive() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        memoryMenu.stop()
        guard case .success(let workspace) = workspace else { return .terminateNow }
        guard !shuttingDown else { return .terminateCancel }
        shuttingDown = true
        archiveCleanup?.cancel()
        Task {
            await workspace.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
