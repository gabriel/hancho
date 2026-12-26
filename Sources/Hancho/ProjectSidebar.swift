import FritzChatUI
import SwiftUI

struct ProjectSidebar: View {
    let workspace: Workspace
    @State private var expanded: Set<Row> = []
    @State private var query = ""

    private enum Row: Hashable {
        case project(Int64)
        case chat(Int64)
        case archive(Int64)
    }

    private var selection: Binding<Row?> {
        Binding(get: { workspace.history.chat.map { .chat($0.id) } }, set: { row in
            switch row {
            case .project(let id):
                expanded.insert(.project(id))
                workspace.selectProject(id)
            case .chat(let id):
                workspace.selectChat(id)
            case .archive, nil: break
            }
        })
    }

    private var folders: [(project: Project, chats: [Chat])] {
        workspace.history.projects.compactMap { project in
            let chats = query.isEmpty ? project.chats : project.chats.filter { $0.title.localizedCaseInsensitiveContains(query) }
            return chats.isEmpty ? nil : (project, chats)
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: selection) {
                let results = folders
                if results.isEmpty && !query.isEmpty {
                    Text("No matching chats").foregroundStyle(.secondary).selectionDisabled()
                } else {
                    Section("Projects") {
                        ForEach(results, id: \.project.id) { result in
                            folder(result.project, chats: result.chats)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $query, placement: .sidebar, prompt: "Search chats")
            .task(id: workspace.history.chat?.id) {
                guard let id = workspace.history.chat?.id, let project = workspace.history.project else { return }
                query = ""
                expanded.insert(.project(project.id))
                // Let the list insert the child before scrolling to it.
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(Row.chat(id)) }
            }
        }
        .toolbar {
            Button("New Project", systemImage: "folder.badge.plus", action: workspace.newProject)
                .help("New Project (⇧⌘N)")
        }
    }

    private func expansion(_ row: Row) -> Binding<Bool> {
        Binding(get: { !query.isEmpty || expanded.contains(row) }, set: { value in
            if value { expanded.insert(row) } else { expanded.remove(row) }
        })
    }

    private func folder(_ project: Project, chats: [Chat]) -> some View {
        let archived = chats.filter(\.archived)
        return DisclosureGroup(isExpanded: expansion(.project(project.id))) {
            ForEach(chats.filter { !$0.archived }) { chat in
                chatRow(chat).tag(Row.chat(chat.id))
            }
            if !archived.isEmpty {
                DisclosureGroup(isExpanded: expansion(.archive(project.id))) {
                    ForEach(archived) { chat in
                        chatRow(chat).selectionDisabled()
                    }
                } label: {
                    Label("Archived", systemImage: "archivebox").foregroundStyle(.secondary)
                }
            }
        } label: {
            HStack {
                Label(project.name, systemImage: "folder")
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .help(project.name)
                Spacer(minLength: 2)
                Button("New Chat", systemImage: "square.and.pencil") { workspace.newChat(in: project.id) }
                    .buttonStyle(FritzButtonStyle(.inline))
                    .labelStyle(.iconOnly)
                    .help("New Chat in \(project.name)")
                    .accessibilityLabel("New Chat in \(project.name)")
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button("New Chat", systemImage: "square.and.pencil") { workspace.newChat(in: project.id) }
                Button("Project Settings…", systemImage: "gearshape") { workspace.editProject(project.id) }
            }
        }
        .tag(Row.project(project.id))
    }

    private func chatRow(_ chat: Chat) -> some View {
        HStack {
            Text(chat.title).lineLimit(1)
            if chat.archived {
                Spacer(minLength: 2)
                Button("Restore Chat", systemImage: "arrow.uturn.backward") {
                    workspace.updateChat(chat.id, action: .restore)
                }
                .buttonStyle(FritzButtonStyle(.inline))
                .labelStyle(.iconOnly)
                .help("Restore Chat")
            }
        }
        .padding(.leading, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help("\(chat.title)\n\(chat.updated.formatted())")
        .contextMenu {
            Button("Rename Chat…", systemImage: "pencil") { workspace.renamingChat = chat }
            if chat.archived {
                Button("Restore Chat", systemImage: "arrow.uturn.backward") {
                    workspace.updateChat(chat.id, action: .restore)
                }
            } else {
                Button("Archive Chat", systemImage: "archivebox") { workspace.updateChat(chat.id, action: .archive) }
                    .disabled(workspace.reply?.chat == chat.id)
            }
            Divider()
            Button("Delete Chat…", systemImage: "trash", role: .destructive) { workspace.deletingChat = chat }
                .disabled(workspace.reply?.chat == chat.id)
        }
    }
}
