import FritzChatUI
import SwiftUI

@main
struct HondoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Hondo", id: "main") {
            switch delegate.workspace {
            case .success(let workspace): ChatWindow(workspace: workspace)
            case .failure(let error):
                ContentUnavailableView("Couldn’t Open Chats", systemImage: "exclamationmark.triangle",
                                       description: Text(error.localizedDescription))
                    .frame(minWidth: 440, minHeight: 320)
                    .fritzWindowBackground()
            }
        }
        .defaultSize(width: 960, height: 760)
        .fritzWindowStyle()
        .commands {
            if case .success(let workspace) = delegate.workspace {
                ChatWorkspaceCommands(
                    canStartChat: workspace.history.project != nil && workspace.editor == nil,
                    canCreateProject: workspace.editor == nil, canStop: workspace.reply != nil,
                    newChat: workspace.newChat, newProject: workspace.newProject, stop: workspace.stop,
                    chatActions: {
                        Divider()
                        let canEdit = workspace.editor == nil && workspace.history.chat != nil
                        Button("Previous Chats") {
                            openWindow(id: "main")
                            workspace.showsHistory = true
                        }
                        .disabled(!canEdit)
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
        LocalModelsWindow {
            switch delegate.workspace {
            case .success(let workspace): LocalModelsView(workspace: workspace)
            case .failure(let error):
                ContentUnavailableView("Couldn’t Open Models", systemImage: "exclamationmark.triangle",
                                       description: Text(error.localizedDescription))
            }
        }
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate {
    let workspace: Result<Workspace, Error>
    private var shuttingDown = false

    override init() {
        workspace = Result {
            let environment = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser
            let models = environment["HONDO_MODELS_DIR"].map { URL(filePath: $0) } ?? home.appending(path: "Models")
            let data = environment["HONDO_DATA_DIR"].map { URL(filePath: $0) }
                ?? URL.applicationSupportDirectory.appending(path: "Hondo")
            let filename = Bundle.main.bundleIdentifier ?? "dev.fritz.Hondo"
            return try Workspace(database: data.appending(path: "\(filename).sqlite"), modelsDirectory: models,
                                 runtime: NativeRuntime())
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        FritzSheetTermination.install()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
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
