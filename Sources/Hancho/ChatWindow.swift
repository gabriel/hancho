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
            .modifier(ChatHeaderBackground())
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

private struct ChatHeaderBackground: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background { ChatHeaderHover(hovering: $hovering).ignoresSafeArea() }
            .toolbarBackgroundVisibility(hovering ? .visible : .hidden, for: .windowToolbar)
            .overlay(alignment: .top) {
                // Keep scrolled text from showing through the transparent title bar.
                if !hovering {
                    Color.clear.frame(height: 1)
                        .background(FritzWindowStyle.workspaceBackground, ignoresSafeAreaEdges: .top)
                        .allowsHitTesting(false)
                }
            }
    }
}

// The unified toolbar sits above SwiftUI's content. Track its actual height
// without intercepting clicks on the toolbar or drags on the title bar.
struct ChatHeaderHover: NSViewRepresentable {
    @Binding var hovering: Bool

    func makeNSView(context: Context) -> TrackingView { TrackingView() }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.onHover = { hovering = $0 }
    }

    final class TrackingView: NSView {
        var onHover: (Bool) -> Void = { _ in }
        private var area: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        // AppKit can defer tracking updates in an inactive window.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            trackHeader()
        }

        override func layout() {
            super.layout()
            trackHeader()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackHeader()
        }

        private func trackHeader() {
            guard let window else { return }
            let frame = convert(bounds, to: nil)
            let top = window.contentLayoutRect.maxY
            let header = NSRect(x: frame.minX, y: top, width: frame.width, height: max(0, frame.maxY - top))
            let rect = convert(header, from: nil)
            guard area?.rect != rect else { return }
            if let area { removeTrackingArea(area) }
            area = nil
            guard !rect.isEmpty else { return }
            let tracking = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeAlways],
                                          owner: self, userInfo: nil)
            addTrackingArea(tracking)
            area = tracking
        }

        override func mouseEntered(with event: NSEvent) { onHover(true) }
        override func mouseExited(with event: NSEvent) { onHover(false) }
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
