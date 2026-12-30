import FritzChatCore
import FritzChatUI
import SwiftUI
import UniformTypeIdentifiers

private extension LocalModel {
    func pickerDetails(speed: GenerationSpeed?) -> String {
        guard let speed else { return guidance.details }
        return ["Estimated speed · \(speed.summary)", guidance.details].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    @MainActor @ViewBuilder var speedRow: some View {
        if let speed = GenerationSpeed(self) {
            GridRow {
                Text("Estimated speed").foregroundStyle(.secondary)
                Text(speed.summary).monospacedDigit()
                    .help("Approximate output rate after loading, based on this Mac’s chip and the model’s active weights. Long prompts, reasoning and other apps can change the rate.")
            }
        }
    }
}

struct LocalModelPicker: View {
    let workspace: Workspace
    let selection: String?
    var showsRecents = false
    let select: (LocalModel) -> Void
    let configure: () -> Void

    var body: some View {
        let choices = workspace.pickerModels.map { model in
            let installed = workspace.installed.contains(model.id)
            return ModelPickerItem(
                id: model.id, value: model, displayName: model.name, modelID: model.id,
                provider: PickerProvider(id: "fritz", displayName: "Local", groupID: "fritz"),
                badge: installed ? .installed : .setup, isInstalled: installed,
                details: model.pickerDetails(speed: GenerationSpeed(model))
            )
        }
        // Keep the short Recent section independent of the full Installed history.
        let recent = workspace.recentIDs.prefix(6).compactMap { id in choices.first { $0.id == id } }
        ModelPickerContent(
            models: choices, recentModels: recent, selectedModelID: selection, runningModelID: workspace.status?.id,
            selectModel: { select($0.value) }, configureLocalModels: configure, showsRecents: showsRecents
        )
    }
}

struct SetupRequest: Identifiable {
    let model: LocalModel
    let target: Workspace.ModelTarget?
    var id: String { model.id }
}

struct ModelSetup: View {
    let workspace: Workspace
    let request: SetupRequest
    var memoryGB = LocalModelHardware.current.memoryGB
    var collapseRow: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let model = request.model
        let state = workspace.installState(model)
        let installed = state == .installed
        let canUse = request.target != nil && workspace.modelTarget == request.target
        let reopen = model.isFile && !installed && collapseRow != nil
        LocalModelSetupDialog(
            model: model, guidance: model.guidance, state: state, memoryGB: memoryGB,
            installedDirectory: installed ? model.url(in: workspace.modelsDirectory).deletingLastPathComponent() : nil,
            inline: collapseRow != nil,
            primaryActionTitle: reopen ? "Open GGUF…" : primaryTitle(state),
            canSubmit: installed ? canUse : !workspace.busy && (!model.isFile || reopen),
            isDownloading: !model.isFile && workspace.transferID == model.id,
            load: {
                workspace.use(model, for: request.target, loadImmediately: true)
                close()
                // Chat owns the confirmation for replacing a shared Local API model.
                if workspace.modelChange != nil { openWindow(id: "main") }
            }, canLoad: workspace.canLoadModel,
            close: close, stopDownload: { workspace.stopDownload(model.id) },
            submit: {
                if installed {
                    workspace.use(model, for: request.target)
                    close()
                } else if reopen {
                    workspace.chooseFile()
                } else {
                    workspace.install(model)
                }
            }
        ) {
            ModelDirectoryLabel(workspace.modelsDirectory)
        } status: {
            model.speedRow
        }
    }

    private func close() {
        if let collapseRow { collapseRow() }
        else { dismiss() }
    }

    private func primaryTitle(_ state: LocalModelInstallState) -> String {
        switch state {
        case .installed: "Use Model"
        case .failed: "Retry Download"
        default: "Download"
        }
    }
}

struct LocalModelsView: View {
    @Bindable var workspace: Workspace
    var hardwareSnapshot: (LocalModelMemory?) -> LocalModelHardware = LocalModelHardware.current(replacing:)
    var estimateSpeed: (LocalModel) -> GenerationSpeed? = { GenerationSpeed($0) }
    @State private var selection: (id: String, target: Workspace.ModelTarget?)?
    @State private var importing = false
    @Environment(\.scenePhase) private var phase

    private var rows: [LocalModelRow] {
        workspace.models.map { model in
            let state = workspace.installState(model)
            let status = workspace.status.flatMap { $0.id == model.id ? $0 : nil }
            let fits = workspace.contextFits[model.id]
            let speed = estimateSpeed(model)
            return LocalModelRow(
                id: model.id, name: model.name, variantGroup: model.isFile ? nil : model.displayName,
                help: [model.id, model.pickerDetails(speed: speed)].joined(separator: "\n"),
                searchTerms: model.searchTerms, descriptor: model,
                status: status?.title,
                isRunning: status?.phase == .running || status?.phase == .loaded, installed: state == .installed,
                cache: .init(active: status?.memory, standardFit: fits?.standard, quantizedFit: fits?.quantized),
                download: model.isFile && state.isBusy ? nil : state, estimatedTokensPerSecond: speed?.tokensPerSecond
            )
        }
    }

    var body: some View {
        LocalModelsCatalog(
            rows: rows, selection: Binding(get: { selection?.id }, set: { id in
                // Keep the original chat while the model downloads.
                guard selection?.id != id else { return }
                selection = id.map { ($0, workspace.modelTarget) }
            }), showsEstimatedSpeed: true, offersRecommendedVariants: true,
            hardwareSnapshot: hardwareSnapshot, openFile: workspace.chooseFile,
            importStatus: workspace.importState.downloadStatus, importModel: { importing = true },
            isRefreshingCatalog: workspace.checkingCatalog,
            refreshCatalog: { await workspace.refreshCatalog(manual: true) },
            actions: { id in
                if workspace.transferID == id, !workspace.files.contains(where: { $0.id == id }) {
                    Button("Stop Download") { workspace.stopDownload(id) }
                }
            }
        ) { id in
            if let model = workspace.models.first(where: { $0.id == id }) {
                ModelSetup(workspace: workspace, request: SetupRequest(model: model, target: selection?.target),
                           memoryGB: hardwareSnapshot(workspace.status?.memory).memoryGB) {
                    selection = nil
                }
            }
        }
        .sheet(isPresented: $importing) { importDialog }
        .fileImporter(isPresented: $workspace.choosingFile, allowedContentTypes: [UTType(filenameExtension: "gguf") ?? .data]) { result in
            do { workspace.openFile(try result.get(), for: workspace.fileTarget) }
            catch { workspace.modelError = error.localizedDescription }
            workspace.fileTarget = nil
        }
        .alert("Couldn’t Open Model", isPresented: Binding(
            get: { workspace.modelError != nil }, set: { if !$0 { workspace.modelError = nil } }
        )) { Button("OK") {} } message: { Text(workspace.modelError ?? "") }
        .onAppear { workspace.refreshModels() }
        .onChange(of: phase) { if phase == .active { workspace.refreshModels() } }
        .task(id: phase) {
            if phase == .active { await workspace.refreshCatalog() }
        }
    }

    private var importDialog: some View {
        let state = workspace.importState
        return HuggingFaceImportDialog(
            importer: workspace.importer, state: state, isDownloading: state.isBusy, canDownload: !workspace.busy,
            lookup: workspace.lookup, install: workspace.importModel, stop: workspace.stop
        ) {
            LabeledContent("Saving to") {
                ModelDirectoryLabel(workspace.modelsDirectory)
            }
        }
    }
}

struct ModelStatusView: View {
    let workspace: Workspace
    let model: LocalModelStatus

    var body: some View {
        let active = workspace.status.flatMap { $0.id == model.id ? $0 : nil }
        let metadata = workspace.models.first { $0.id == model.id }
        ModelStatusDialog(
            name: model.name, source: metadata?.downloadSource, status: active?.title ?? "Stopped",
            installedURL: metadata?.url(in: workspace.modelsDirectory), chatModel: active, isActive: active != nil,
            canToggle: workspace.canToggle(model.id), toggle: { workspace.toggle(model.id) }
        ) {
            if let metadata { metadata.speedRow }
        }
    }
}
