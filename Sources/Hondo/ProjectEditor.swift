import FritzChatUI
import SwiftUI

@MainActor @Observable
final class ProjectDraft: Identifiable {
    let id = UUID()
    let project: Int64?
    var name: String
    var model: String?
    var choosingModel = false
    var error: String?
    var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(project: Int64? = nil, name: String, model: String?) {
        self.project = project
        self.name = name
        self.model = model
    }

    func validate(against projects: [Project]) -> Bool {
        if trimmed.isEmpty { error = "Enter a project name." }
        else if projects.contains(where: { $0.id != project && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) {
            error = "A project with this name already exists."
        } else {
            error = nil
        }
        return error == nil
    }
}

struct ProjectEditor: View {
    let workspace: Workspace
    @Bindable var draft: ProjectDraft
    @Environment(\.openWindow) private var openWindow
    @State private var picking = false
    @State private var setup: SetupRequest?
    @State private var deleting = false

    var body: some View {
        Group {
            if let id = draft.project {
                ChatProjectSettings(error: draft.error) {
                    ChatProjectDetails(name: $draft.name)
                    modelSection
                } actions: {
                    FritzButton("Delete Project…", role: .destructive) { deleting = true }
                        .disabled(workspace.reply?.project == id)
                    Spacer(minLength: 0)
                    cancel
                    primaryAction
                }
                .alert("Delete Project?", isPresented: $deleting) {
                    Button("Delete", role: .destructive) { workspace.deleteProject(id) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("All chats and drafts in “\(draft.name)” will be permanently deleted.")
                }
            } else {
                ChatProjectSetup(
                    name: draft.name, firstProject: workspace.history.projects.isEmpty, choosingModel: draft.choosingModel,
                    canContinue: !draft.trimmed.isEmpty, error: draft.error,
                    next: {
                        if draft.validate(against: workspace.history.projects) { draft.choosingModel = true }
                    }, back: { draft.choosingModel = false }
                ) {
                    if draft.choosingModel { modelSection }
                    else { ChatProjectDetails(name: $draft.name) }
                } actions: {
                    primaryAction
                } secondary: {
                    if draft.choosingModel && !ready {
                        FritzButton("Create Without Model") { workspace.saveProject(draft, model: nil) }
                    }
                    cancel
                }
            }
        }
        .onChange(of: draft.name) { draft.error = nil }
        .sheet(item: $setup) { ModelSetup(workspace: workspace, request: $0) }
    }

    private var ready: Bool { draft.model.map(workspace.installed.contains) ?? false }

    private var modelSection: some View {
        Section {
            ChatModelPickerField("Default Model", title: draft.model.map(workspace.modelName) ?? "Choose Model…",
                                 isPresented: $picking) {
                LocalModelPicker(workspace: workspace, selection: draft.model) { model in
                    picking = false
                    draft.model = model.id
                } configure: {
                    picking = false
                    openWindow(id: "local-models")
                }
            }
        }
    }

    @ViewBuilder private var primaryAction: some View {
        if ready || (draft.project != nil && draft.model == nil) {
            FritzButton(draft.project == nil ? "Create Project" : "Save", isPrimary: true) {
                workspace.saveProject(draft, model: draft.model)
            }
            .disabled(draft.trimmed.isEmpty)
            .keyboardShortcut(.defaultAction)
        } else {
            let model = workspace.models.first { $0.id == draft.model }
            FritzButton("Set Up Model…", isPrimary: true) {
                if let model { setup = SetupRequest(model: model, target: .project(draft.id)) }
            }
            .disabled(model == nil)
            .keyboardShortcut(.defaultAction)
        }
    }

    private var cancel: some View {
        FritzButton("Cancel") { workspace.editor = nil }.keyboardShortcut(.cancelAction)
    }
}
