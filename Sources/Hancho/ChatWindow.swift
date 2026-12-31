import FritzChatUI
import SwiftUI

struct ChatWindow: View {
    @Bindable var workspace: Workspace
    let memoryMenu: MemoryMenuController
    var preferences = AppearancePreferences()
    @Environment(\.openWindow) private var openWindow
    @State private var selectedStatus: LocalModelStatus?

    var body: some View {
        let chat = workspace.history.chat
        ConversationView(workspace: workspace, chat: chat, theme: preferences.theme)
            .modifier(ChatScrollEdge())
            .id(chat.id)
            .frame(minWidth: ChatLayout.minimumWindowWidth, maxWidth: .infinity, minHeight: 440, maxHeight: .infinity)
            .overlay {
                if chat.model == nil && workspace.history.turns.isEmpty && workspace.history.draft.isEmpty {
                    ContentUnavailableView {
                        Label("Try a Local Model", systemImage: "cpu")
                    } description: {
                        Text("Choose a model to start chatting on this Mac.")
                    } actions: {
                        Button("Browse Local Models…", action: openLocalModels)
                    }
                    .padding(.bottom, 96)
                }
            }
            .navigationTitle("Hancho")
            .toolbar { toolbar }
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .tint(preferences.theme.accent)
            .containerBackground(FritzWindowStyle.workspaceBackground, for: .window)
            .sheet(item: $selectedStatus) { ModelStatusView(workspace: workspace, model: $0) }
            .sheet(item: $workspace.renamingChat) { RenameChat(workspace: workspace, chat: $0) }
            .alert("Switch the Shared Model?", isPresented: Binding(
                get: { workspace.modelChange != nil }, set: { if !$0 { workspace.modelChange = nil } }
            ), presenting: workspace.modelChange) { change in
                Button("Switch Model") { workspace.resolveChange(change) }
                Button("Cancel", role: .cancel) { workspace.resolveChange(nil) }
            } message: { change in
                Text("Queued API requests will stop. Local clients will need the model ID for \(workspace.modelName(change.target)).")
            }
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
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button("New Chat", systemImage: "square.and.pencil", action: workspace.newChat)
                .help("Archive this chat and start a new one (⌘N)")
                .disabled(!workspace.canReplaceChat)
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Models", systemImage: "cpu", action: openLocalModels)
                .labelStyle(.iconOnly)
                .help("Open Local Models")
        }
        if #available(macOS 26, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        ToolbarItem(placement: .primaryAction) {
            ChatMemoryButton(menu: memoryMenu) { selectedStatus = $0 }
        }
    }

    private func openLocalModels() {
        openWindow(id: "local-models")
    }
}

private struct ChatScrollEdge: ViewModifier {
    @State private var scrolled = false

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let top = geometry.safeAreaInsets.top
            content
                .onScrollGeometryChange(for: Bool.self) {
                    $0.contentOffset.y + $0.contentInsets.top > 0
                } action: { _, value in scrolled = value }
                .safeAreaPadding(.top, top)
                .background(FritzWindowStyle.workspaceBackground)
                .overlay(alignment: .top) {
                    if top > 0 {
                        if scrolled {
                            Rectangle()
                                .fill(.ultraThinMaterial)
                                .mask(LinearGradient(colors: [.black, .black, .clear],
                                                     startPoint: .top, endPoint: .bottom))
                                .frame(height: top + 12)
                                .allowsHitTesting(false)
                        } else {
                            // Match the empty toolbar to the workspace before any text scrolls under it.
                            FritzWindowStyle.workspaceBackground
                                .frame(height: top + 1)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .ignoresSafeArea(.container, edges: .top)
        }
    }
}

private struct ChatMemoryButton: View {
    @Bindable var menu: MemoryMenuController
    let selectModel: (LocalModelStatus) -> Void

    var body: some View {
        let strip = menu.board.chatStrip
        Button(action: menu.toggleChatPopover) {
            MemoryStripView(strip: strip)
                .padding(.horizontal, 8)
                .frame(minHeight: 36)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model Status")
        .accessibilityValue(strip.spoken)
        .help(strip.spoken)
        .onAppear { menu.chatVisible = true }
        .onDisappear { menu.chatVisible = false }
        .popover(isPresented: $menu.chatPresented, arrowEdge: .bottom) {
            Group {
                if menu.board.sample.model != nil || menu.pickingModel {
                    MemoryMenuView(menu: menu) { model in
                        menu.dismiss()
                        selectModel(model)
                    }
                } else {
                    ChatMemorySummary(menu: menu)
                }
            }
            .presentationSizing(.fitted)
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
