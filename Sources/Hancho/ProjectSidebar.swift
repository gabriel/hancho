import FritzChatUI
import SwiftUI

extension Project: ChatThreadProject {}
extension Chat: ChatThreadItem {}

struct ProjectSidebar: View {
    let workspace: Workspace

    var body: some View {
        ProjectChatThreads(projects: workspace.history.projects,
                           selectedProject: workspace.history.project?.id,
                           selectedChat: workspace.history.chat?.id,
                           respondingChat: workspace.reply?.chat) { action in
            switch action {
            case .newProject: workspace.newProject()
            case .selectProject(let id): workspace.selectProject(id)
            case .editProject(let id): workspace.editProject(id)
            case .newChat(let id): workspace.newChat(in: id)
            case .selectChat(let id): workspace.selectChat(id)
            case .rename(let chat): workspace.renamingChat = chat
            case .archive(let id): workspace.updateChat(id, action: .archive)
            case .restore(let id): workspace.updateChat(id, action: .restore)
            case .delete(let chat): workspace.deletingChat = chat
            }
        }
    }
}
