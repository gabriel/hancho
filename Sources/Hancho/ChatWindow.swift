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
                NavigationSplitView {
                    ProjectSidebar(workspace: workspace)
                        .navigationSplitViewColumnWidth(min: 180, ideal: 250, max: 360)
                } detail: {
                    detail.navigationSplitViewColumnWidth(min: 320, ideal: ChatLayout.contentMaxWidth)
                }
                .navigationSplitViewStyle(.balanced)
                .frame(minWidth: ChatLayout.minimumWindowWidth, minHeight: 440)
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
            Button("Delete", role: .destructive) { workspace.updateChat(chat.id, action: .delete) }
            Button("Cancel", role: .cancel) {}
        } message: { chat in
            Text("“\(chat.title)” and its chat history and draft will be permanently deleted.")
        }
        .alert("Hancho", isPresented: Binding(
            get: { workspace.storageError != nil }, set: { if !$0 { workspace.storageError = nil } }
        )) { Button("OK") {} } message: { Text(workspace.storageError ?? "") }
    }

    private var detail: some View {
        Group {
            if let chat = workspace.history.chat {
                ConversationView(workspace: workspace, chat: chat).id(chat.id)
            } else if workspace.history.project != nil {
                FritzButton(action: workspace.newChat) {
                    Label("New Chat", systemImage: "square.and.pencil")
                }
            } else {
                ChatNewProjectButton(create: workspace.newProject)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("New Chat", systemImage: "square.and.pencil", action: workspace.newChat)
                    .help("New Chat (⌘N)")
                    .disabled(workspace.history.project == nil)
            }
            if let project = workspace.history.project {
                ToolbarItem(placement: .principal) {
                    Text(project.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 240)
                        .accessibilityAddTraits(.isHeader)
                        .help(project.name)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Models", action: openLocalModels)
                    .help("Open Local Models")
            }
            ToolbarItem(placement: .primaryAction) {
                ModelStatusButton(
                    models: workspace.status.map { [$0] } ?? [], chatModel: workspace.status,
                    modelWeights: workspace.status.flatMap { status in
                        guard status.memory == nil else { return nil }
                        return workspace.models.first { $0.id == status.id }?.residentWeightBytes
                    },
                    openLocalModels: openLocalModels, selectModel: { selectedStatus = $0 }
                )
            }
        }
    }

    private func openLocalModels() {
        openWindow(id: "local-models")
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
