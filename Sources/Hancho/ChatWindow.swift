import FritzChatCore
import FritzChatUI
import SwiftUI

struct ChatWindow: View {
    @Bindable var workspace: Workspace
    @Environment(\.openWindow) private var openWindow
    @State private var selectedStatus: LocalModelStatus?

    var body: some View {
        Group {
            if let editor = workspace.editor, editor.project == nil {
                ProjectEditor(workspace: workspace, draft: editor)
                    .fritzWindowBackground()
            } else {
                ChatProjectsSplitView(
                    projects: workspace.history.projects.map { ChatProjectItem(id: $0.id, name: $0.name) },
                    selection: Binding(get: { workspace.history.project?.id },
                                       set: { if let id = $0 { workspace.selectProject(id) } }),
                    create: workspace.newProject, edit: workspace.editProject
                ) {
                    detail
                }
                // Leave the toolbar background automatic so macOS blurs the transcript beneath it.
                .containerBackground(FritzWindowStyle.workspaceBackground, for: .window)
                .sheet(item: $workspace.editor) { ProjectEditor(workspace: workspace, draft: $0) }
            }
        }
        .sheet(item: $selectedStatus) { ModelStatusView(workspace: workspace, model: $0) }
        .sheet(item: $workspace.renamingChat) { RenameChat(workspace: workspace, chat: $0) }
        .alert("Delete Chat?", isPresented: Binding(
            get: { workspace.deletingChat != nil }, set: { if !$0 { workspace.deletingChat = nil } }
        ), presenting: workspace.deletingChat) { chat in
            Button("Delete", role: .destructive) { workspace.deleteChat(chat.id) }
            Button("Cancel", role: .cancel) {}
        } message: { chat in
            Text("“\(chat.title)” and its chat history and draft will be permanently deleted.")
        }
        .alert("Hancho", isPresented: Binding(
            get: { workspace.storageError != nil }, set: { if !$0 { workspace.storageError = nil } }
        )) { Button("OK") {} } message: { Text(workspace.storageError ?? "") }
        .localModelMemoryWarning(
            $workspace.memoryRetry, message: \.warning.message, canUse8BitKVCache: \.warning.canUse8BitKVCache,
            retry: workspace.retry
        )
    }

    private var detail: some View {
        Group {
            if let chat = workspace.history.chat {
                ConversationView(workspace: workspace, chat: chat).id(chat.id)
            } else {
                ChatNewProjectButton(create: workspace.newProject)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            ChatWorkspaceToolbar(
                projectName: workspace.history.project?.name,
                canStart: workspace.history.project != nil, canSwitch: workspace.history.chat != nil,
                newChat: workspace.newChat, showsHistory: $workspace.showsHistory
            ) {
                ChatHistoryPopover(
                    canSwitch: workspace.history.chat != nil, canEdit: { workspace.reply?.chat != $0 },
                    load: { workspace.history.previous }, select: { workspace.selectChat($0) },
                    update: { try workspace.updatePreviousChat($0, action: $1) }
                )
            } actions: {
                ModelStatusButton(
                    models: workspace.status.map { [$0] } ?? [], chatModel: workspace.status,
                    modelWeights: workspace.status.flatMap { status in
                        guard status.memory == nil else { return nil }
                        return workspace.models.first { $0.id == status.id }?.residentWeightBytes
                    },
                    openLocalModels: { openWindow(id: "local-models") }, selectModel: { selectedStatus = $0 }
                )
            }
        }
    }
}

private struct RenameChat: View {
    let workspace: Workspace
    let chat: Chat
    @State private var title = ""
    private var trimmed: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        FritzDialog("Rename Chat") {
            TextField("Title", text: $title).textFieldStyle(.roundedBorder).padding(.horizontal, 24)
        } actions: {
            FritzButton("Cancel") { workspace.renamingChat = nil }.keyboardShortcut(.cancelAction)
            FritzButton("Save", isPrimary: true) { workspace.renameChat(chat.id, title: trimmed) }
                .disabled(trimmed.isEmpty)
                .keyboardShortcut(.defaultAction)
        }
        .frame(width: 400)
        .padding(.top, 12)
        .onAppear { title = chat.title }
    }
}
