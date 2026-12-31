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

extension LocalModelStatus {
    var loadingPercentage: String? {
        guard phase == .starting, let loadProgress, loadProgress < 1 else { return nil }
        return loadProgress.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down))
    }
}

struct ModelLoadingProgress: View {
    let model: LocalModelStatus

    var body: some View {
        if model.phase == .starting {
            if let progress = model.loadProgress, let percent = model.loadingPercentage {
                ProgressView(value: progress).progressViewStyle(.linear).frame(width: 44)
                Text(percent).monospacedDigit().fixedSize()
            } else {
                Text(model.title).font(.caption).fixedSize()
            }
        }
    }
}

/// Both pickers use the same search and rows. The memory panel only lists
/// installed models and never changes the conversation's selection.
struct LocalModelPicker: View {
    let workspace: Workspace
    let selection: String?
    var menu: MemoryMenuController?
    let select: (LocalModel) -> Void
    let configure: () -> Void
    @State private var search = ""
    @FocusState private var focused: Bool

    private var masked: Bool { menu?.board.options.privacy == true }

    var choices: [ModelPickerItem<LocalModel>] {
        let models = menu == nil ? workspace.pickerModels : workspace.models.filter {
            workspace.installed.contains($0.id) || workspace.status?.id == $0.id
        }
        let items = models.enumerated().map { index, model in
            let name = masked ? "Model \(index + 1)" : model.name
            return ModelPickerItem(
                id: model.id, value: model, displayName: name, modelID: masked ? name : model.id,
                provider: PickerProvider(id: "fritz", displayName: "Local", groupID: "fritz"),
                isInstalled: workspace.installed.contains(model.id)
            )
        }
        guard menu != nil else { return items }
        // Assign privacy labels before sorting so picking a model doesn't renumber it.
        var recency = workspace.modelRecency
        if let selection { recency[selection] = -1 }
        return items.sorted { (recency[$0.id] ?? .max) < (recency[$1.id] ?? .max) }
    }

    var body: some View {
        let items = choices
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = ModelPickerData.search(items, query: query)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let menu {
                    FritzIconButton("Back", systemImage: "chevron.left", action: menu.back)
                        .help("Back to memory")
                }
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search models", text: $search)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit {
                        if !query.isEmpty, let first = matches.first { select(first.value) }
                    }
                if !search.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") {
                        search = ""
                        focused = true
                    }
                    .labelStyle(.iconOnly).foregroundStyle(.secondary)
                }
                if menu != nil {
                    FritzIconButton("Local Models", systemImage: "cpu", action: configure)
                } else {
                    Button("Local Models", systemImage: "cpu", action: configure)
                        .modifier(FritzPanelIconControl(isEmphasized: true))
                        .help("Local Models")
                }
            }
            .padding(12)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if matches.isEmpty {
                        Text(query.isEmpty ? "No installed models" : "No matching models")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 48)
                    } else if query.isEmpty && menu == nil {
                        let recent = workspace.recentIDs.prefix(6).compactMap { id in items.first { $0.id == id } }
                        let sections = ModelPickerData.sections(from: items, recentModels: recent, providerOrder: [],
                                                               selectedModelID: selection, runningModelID: workspace.status?.id)
                        ForEach(sections) { section in
                            Section {
                                rows(section.models, in: section.id)
                            } header: {
                                Text(section.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.top, 10).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
                            }
                        }
                    } else {
                        rows(matches)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.plain)
        .frame(width: menu == nil ? 440 : MemoryPanel.width, height: min(380, menu?.panelLimit ?? 380))
        .onAppear { focused = true }
    }

    // LazyVStack flattens its sections. A model in both Recent and Installed
    // needs two row identities while keeping the same model ID for actions.
    private struct RowID: Hashable {
        let section: ModelPickerSection<LocalModel>.ID?
        let model: String
    }

    private func rows(_ items: [ModelPickerItem<LocalModel>], in section: ModelPickerSection<LocalModel>.ID? = nil) -> some View {
        let rows = items.map { (id: RowID(section: section, model: $0.id), item: $0) }
        return ForEach(rows, id: \.id) { row in
            ModelPickerRow(workspace: workspace, item: row.item, selected: row.item.id == selection,
                           menu: menu, masked: masked, select: select, configure: configure)
        }
    }
}

private struct ModelPickerRow: View {
    let workspace: Workspace
    let item: ModelPickerItem<LocalModel>
    let selected: Bool
    let menu: MemoryMenuController?
    let masked: Bool
    let select: (LocalModel) -> Void
    let configure: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var hovered = false

    private var model: LocalModel { item.value }
    private var status: LocalModelStatus? { workspace.status.flatMap { $0.id == model.id ? $0 : nil } }
    private var showsAction: Bool { menu == nil && (item.isInstalled || status != nil) }

    var body: some View {
        HStack(spacing: 8) {
            Button { select(model) } label: {
                HStack(spacing: 6) {
                    Image(systemName: selected ? "checkmark" : item.isInstalled ? "internaldrive" : "plus.circle")
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .frame(width: 16)
                    Text(item.displayName).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let status {
                        if menu != nil, !selected, status.phase != .starting {
                            Text(status.title).font(.caption).foregroundStyle(.secondary)
                        } else {
                            ModelLoadingProgress(model: status)
                        }
                    }
                }
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .help(masked ? item.displayName : model.pickerDetails(speed: GenerationSpeed(model)))
            .accessibilityAddTraits(selected ? .isSelected : [])
            if showsAction {
                ModelLoadButton(workspace: workspace, id: item.id, name: item.displayName)
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
        .background(.primary.opacity(selected ? 0.11 : hovered ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            if showsAction {
                ModelLoadButton(workspace: workspace, id: item.id, name: item.displayName)
                Divider()
            }
            if !masked {
                Button("Copy Name", systemImage: "doc.on.doc") { copy(model.name) }
                if !model.isFile {
                    Button("Copy Model ID", systemImage: "number") { copy(model.id) }
                }
                Button("Open in Model Catalog", systemImage: "cpu") {
                    workspace.catalogRequest = SetupRequest(model: model, target: workspace.modelTarget)
                    configure()
                }
                if item.isInstalled {
                    let url = model.url(in: workspace.modelsDirectory)
                    Divider()
                    Button("Show in Finder", systemImage: "folder") {
                        if let menu { menu.dismiss() } else { dismiss() }
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    Button("Copy File Path", systemImage: "doc.on.doc") { copy(url.path) }
                }
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct ModelLoadButton: View {
    let workspace: Workspace
    let id: String?
    let name: String
    var menu: MemoryMenuController?
    @Environment(\.dismiss) private var dismiss

    private var status: LocalModelStatus? { workspace.status.flatMap { $0.id == id ? $0 : nil } }
    private var actionTitle: String {
        switch status?.phase {
        case .starting: "Cancel"
        case .stopping: "Stopping…"
        case .loaded, .running: "Unload"
        case nil: "Load"
        }
    }
    private var canToggle: Bool {
        guard let id else { return false }
        return workspace.canToggle(id) && workspace.modelChange == nil && status?.phase != .running
    }

    var body: some View {
        Group {
            if menu != nil {
                FritzButton(isPrimary: true, action: toggle) {
                    Text(actionTitle).frame(minWidth: 46)
                }
                .tint(status == nil ? .blue : .orange)
            } else {
                Button(actionTitle, action: toggle)
            }
        }
        .disabled(!canToggle)
        .accessibilityLabel("\(actionTitle) \(name)")
    }

    private func toggle() {
        guard let id, canToggle else { return }
        if menu == nil, status == nil {
            guard let model = workspace.models.first(where: { $0.id == id }) else { return }
            workspace.use(model, for: workspace.modelTarget, loadImmediately: true)
        } else {
            workspace.toggle(id)
        }
        if workspace.modelChange != nil {
            if let menu { menu.openHancho() } else { dismiss() }
        }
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
            primaryActionTitle: reopen ? "Open Model…" : primaryTitle(state),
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
    @State private var catalogSession = UUID()
    @State private var format: ModelFormat = .gguf
    @State private var pendingReveal: SetupRequest?
    @State private var filteredModel: SetupRequest?
    @Environment(\.scenePhase) private var phase

    private var rows: [LocalModelRow] {
        workspace.catalogModels(for: format).map { model in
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
                // The catalog rejects an initial selection hidden by a saved
                // filter or collapsed family. Show that model without changing
                // the user's saved layout or download filters.
                if id == nil, let pendingReveal { filteredModel = pendingReveal }
                pendingReveal = nil
                selection = id.map { ($0, workspace.modelTarget) }
            }), showsEstimatedSpeed: true, offersRecommendedVariants: true,
            hardwareSnapshot: hardwareSnapshot, openFile: workspace.chooseFile,
            importStatus: workspace.importState.downloadStatus, importModel: { importing = true },
            isRefreshingCatalog: workspace.checkingCatalog,
            refreshCatalog: { await workspace.refreshCatalog(manual: true) },
            sources: {
                Picker("Model Format", selection: $format) {
                    ForEach(ModelFormat.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.menu).labelsHidden().fixedSize()
                .accessibilityLabel("Model Format")
                .help("Show GGUF, MLX or unquantized Safetensors models")
            },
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
                .onAppear {
                    if pendingReveal?.id == id { pendingReveal = nil }
                }
            }
        }
        .id(catalogSession)
        .onChange(of: workspace.catalogRequest?.id, initial: true) {
            guard let request = workspace.catalogRequest else { return }
            workspace.catalogRequest = nil
            format = request.model.format
            pendingReveal = request
            selection = (request.id, request.target)
            // Reopen the exact variant even if this window had a search in progress.
            catalogSession = UUID()
        }
        .sheet(item: $filteredModel) { ModelSetup(workspace: workspace, request: $0) }
        .sheet(isPresented: $importing) { importDialog }
        .fileImporter(isPresented: $workspace.choosingFile, allowedContentTypes: [
            UTType(filenameExtension: "gguf") ?? .data,
            UTType(filenameExtension: "safetensors") ?? .data, .folder
        ]) { result in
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
