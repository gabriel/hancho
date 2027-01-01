import FritzChatUI
import SwiftUI

struct ChatWindow: View {
    @Bindable var workspace: Workspace
    @Bindable var memoryMenu: MemoryMenuController
    var preferences = AppearancePreferences()
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let chat = workspace.history.chat
        ChatSplitView {
            ConversationView(workspace: workspace, chat: chat, theme: preferences.theme,
                             openLocalModels: openLocalModels)
                .id(chat.id)
                .tint(preferences.theme.accent)
        }
        .ignoresSafeArea(.container, edges: .top)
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
        .tint(preferences.theme.accent)
        .sheet(item: $memoryMenu.selectedStatus) { ModelStatusView(workspace: workspace, model: $0) }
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
            ChatMemoryButton(menu: memoryMenu)
        }
    }

    private func openLocalModels() {
        openWindow(id: "local-models")
    }
}

// Match the native Fritz workspace split. Hancho has no project list or sidebar command.
private struct ChatSplitView<Detail: View>: NSViewControllerRepresentable {
    @ViewBuilder var detail: Detail

    func makeCoordinator() -> NSHostingController<Detail> {
        let host = NSHostingController(rootView: detail)
        host.sizingOptions = []
        host.sceneBridgingOptions = []
        return host
    }

    func makeNSViewController(context: Context) -> ChatSplitController {
        let controller = ChatSplitController()
        controller.splitView.isVertical = true
        let sidebar = NSSplitViewItem(sidebarWithViewController: NSHostingController(rootView: EmptyView()))
        sidebar.canCollapse = false
        sidebar.isSpringLoaded = false
        sidebar.isCollapsed = true
        controller.splitViewItems = [sidebar, NSSplitViewItem(viewController: context.coordinator)]
        return controller
    }

    func updateNSViewController(_ controller: ChatSplitController, context: Context) {
        context.coordinator.rootView = detail
    }
}

private final class ChatSplitController: NSSplitViewController {
    // Reject toggleSidebar: even when sent directly through the responder chain.
    override func toggleSidebar(_ sender: Any?) {}
}

private struct ChatMemoryButton: View {
    let menu: MemoryMenuController
    @State private var anchor = NSView()

    var body: some View {
        let strip = menu.board.chatStrip
        Button { menu.toggleChatPopover(from: anchor) } label: {
            MemoryStripView(strip: strip)
                .padding(.horizontal, 8)
                .frame(minHeight: 36)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model Status")
        .accessibilityValue(strip.spoken)
        .help(strip.spoken)
        .background { ToolbarAnchor(view: anchor).allowsHitTesting(false) }
        .onAppear { menu.chatVisible = true }
        .onDisappear { menu.chatVisible = false }
    }

    // Give the panel the button's live screen position without relying on
    // the order of toolbar items or the current mouse location.
    private struct ToolbarAnchor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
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
