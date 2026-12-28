import FritzChatMarkdown
import FritzChatUI
import SwiftUI

struct ConversationView: View {
    let workspace: Workspace
    let chat: Chat
    @Environment(\.openWindow) private var openWindow
    @FocusState private var focused: Bool
    @State private var transcript = ChatTranscript(idType: Int64.self)
    @State private var isChoosing = false
    @State private var setup: SetupRequest?

    private var isResponding: Bool { workspace.reply?.chat == chat.id }

    var body: some View {
        if #available(macOS 26, *) {
            conversation.scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            conversation.toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        }
    }

    private var conversation: some View {
        ChatConversation(transcript: transcript, isResponding: isResponding) {
            ForEach(workspace.history.turns) { turn in
                ExchangeView(turn: turn, reply: workspace.reply?.turn == turn.id ? workspace.reply : nil)
            }
            if let error = workspace.currentError {
                ChatErrorMessage(content: error, onDismiss: workspace.dismissError)
            }
        } composer: {
            if let reply = workspace.reply, !isResponding {
                FritzButton(action: workspace.showReply) {
                    Label("Responding in \(reply.title)", systemImage: "bubble.left").lineLimit(1)
                }
            }
            ChatComposer(
                draft: Binding(get: { workspace.history.draft }, set: { workspace.editDraft($0, chat: chat.id) }),
                placeholder: workspace.history.turns.isEmpty ? "Ask Hancho anything" : "Ask for follow-up changes",
                canSend: workspace.canSend, isResponding: isResponding, isFocused: $focused,
                background: FritzWindowStyle.chatInputBackground, cornerRadius: FritzWindowStyle.cornerRadius,
                send: { workspace.send() }, stop: workspace.stop
            ) {
                HStack(spacing: 6) {
                    if let id = chat.model, workspace.installed.contains(id) {
                        ChatLocalModelButton(status: controlStatus(id), modelName: workspace.modelName(id),
                                             action: { workspace.toggle(id) })
                            .disabled(!workspace.canToggle(id))
                    }
                    picker.disabled(isResponding)
                }
            }
            .padding([.horizontal, .bottom], 8)
        }
        .onChange(of: workspace.reply?.text) { if isResponding { transcript.followLatest() } }
        .onChange(of: workspace.history.turns.last?.id) { transcript.followLatest() }
        .sheet(item: $setup) { ModelSetup(workspace: workspace, request: $0) }
        .defaultFocus($focused, true)
        .task {
            await Task.yield()
            if !Task.isCancelled { focused = true }
        }
        .onExitCommand { if isResponding { workspace.stop() } }
    }

    private func controlStatus(_ id: String) -> ChatLocalModelButton.Status {
        guard let status = workspace.status, status.id == id else { return .stopped }
        switch status.phase {
        case .starting: return .starting
        case .stopping: return .stopping
        case .loaded, .running: return .running
        }
    }

    private var picker: some View {
        let selected = workspace.selectedModel
        let guidance = selected?.guidance
        let efforts = guidance?.efforts ?? []
        return ChatModelPickerButton(title: selected?.displayName ?? chat.model.map(workspace.modelName),
                                     details: efforts.isEmpty ? [] : [workspace.effort.displayName],
                                     isPresented: $isChoosing) {
            ChatModelConfiguration(
                efforts: efforts, defaultEffort: guidance?.defaultEffort,
                selectedEffort: Binding(get: { workspace.effort }, set: { workspace.setEffort($0) })
            ) {
                LocalModelPicker(workspace: workspace, selection: chat.model, showsRecents: true) { model in
                    isChoosing = false
                    if workspace.installed.contains(model.id) { workspace.selectModel(model.id) }
                    else { setup = SetupRequest(model: model, target: .chat(chat.id)) }
                } configure: {
                    isChoosing = false
                    openWindow(id: "local-models")
                }
            }
        }
    }
}

private struct ExchangeView: View {
    let turn: Turn
    let reply: Workspace.Reply?

    var body: some View {
        VStack(alignment: .leading, spacing: ChatLayout.transcriptSpacing) {
            ChatUserMessage(content: turn.prompt)
            if let reply {
                ChatActivityIndicator(label: reply.loading.map { LocalModelStatus.startupTitle(loadProgress: $0) } ?? "Thinking")
            }
            let text = reply?.text ?? turn.response
            if !text.isEmpty {
                ChatReply(copy: {
                    NSPasteboard.general.clearContents()
                    return NSPasteboard.general.setString(text, forType: .string)
                }) {
                    ChatMarkdown(text, allowsAttachments: false)
                }
            }
            if reply == nil {
                switch turn.outcome {
                case .complete: EmptyView()
                case .failed: ChatErrorMessage(content: turn.error ?? "The response failed.")
                case .interrupted: ChatStatusMessage(content: "Response interrupted")
                case .stopped: ChatStatusMessage(content: "Response stopped")
                case .truncated: ChatStatusMessage(content: "Response reached the token limit")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
