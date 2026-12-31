import Foundation
import FritzChatCore
import FritzChatUI

/// Two consecutive idle samples must agree. A wider recovery threshold and
/// cooldown keep a resize from immediately triggering its own reversal.
struct IdleContextPolicy {
    enum Direction { case grow, shrink }
    private var pending: Direction?
    private var nextGrowth: ContinuousClock.Instant?
    private var nextShrink: ContinuousClock.Instant?

    mutating func resetSamples() { pending = nil }

    mutating func sample(_ pressure: DispatchSource.MemoryPressureEvent?, freeAndCached bytes: UInt64?,
                         now: ContinuousClock.Instant) -> Direction? {
        let gib: UInt64 = 1 << 30
        guard let bytes, pressure == .normal || pressure == .warning else {
            resetSamples()
            return nil
        }
        let direction: Direction
        if bytes < 2 * gib || (pressure == .warning && bytes < 5 * gib / 2) {
            direction = .shrink
        } else if pressure == .normal && bytes >= 3 * gib {
            direction = .grow
        } else {
            resetSamples()
            return nil
        }
        guard direction == pending else { pending = direction; return nil }
        switch direction {
        case .shrink:
            if let nextShrink, now < nextShrink { return nil }
            nextShrink = now.advanced(by: .seconds(30))
            nextGrowth = nextShrink
        case .grow:
            if let nextGrowth, now < nextGrowth { return nil }
            nextGrowth = now.advanced(by: .seconds(60))
        }
        resetSamples()
        return direction
    }
}

struct ModelStorage {
    private static let key = "modelsDirectory"
    private let defaults: UserDefaults
    let defaultDirectory: URL
    let isOverridden: Bool
    private(set) var directory: URL

    init(override: URL? = nil, defaults: UserDefaults = .standard,
         defaultDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Models")) {
        self.defaults = defaults
        self.defaultDirectory = defaultDirectory
        isOverridden = override != nil
        if let override {
            directory = override
        } else if let path = defaults.string(forKey: Self.key), path.hasPrefix("/") {
            directory = URL(filePath: path)
        } else {
            directory = defaultDirectory
        }
    }

    mutating func select(_ folder: URL) throws {
        guard !isOverridden else { throw ChatFailure("HANCHO_MODELS_DIR sets the model folder for this session.") }
        if folder.path == defaultDirectory.path {
            // The runtime creates ~/Models on the first download.
            defaults.removeObject(forKey: Self.key)
        } else {
            let manager = FileManager.default
            var isDirectory: ObjCBool = false
            guard folder.isFileURL, manager.fileExists(atPath: folder.path, isDirectory: &isDirectory),
                  isDirectory.boolValue, manager.isReadableFile(atPath: folder.path),
                  manager.isWritableFile(atPath: folder.path) else {
                throw ChatFailure("Choose a folder where Hancho can read and write files.")
            }
            defaults.set(folder.path, forKey: Self.key)
        }
        directory = folder
    }
}

extension Workspace {
    /// Preserve the intended selection while a separate model window is open.
    typealias ModelTarget = Int64

    var modelTarget: ModelTarget? { canReplaceChat ? history.chat.id : nil }

    var canLoadModel: Bool { !busy && modelChange == nil }

    func use(_ model: LocalModel, for target: ModelTarget?, loadImmediately: Bool = false) {
        guard let target, target == modelTarget, installed.contains(model.id),
              !loadImmediately || canLoadModel else { return }
        selectModel(model.id)
        // Never toggle off the resident model or load after a failed selection.
        if loadImmediately, history.chat.model == model.id, status?.id != model.id {
            toggle(model.id)
        }
    }

    var models: [LocalModel] { files + catalog.models + catalog.checkpoints }

    func catalogModels(for format: ModelFormat) -> [LocalModel] {
        models.filter { $0.format == format }
    }

    var modelRecency: [String: Int] {
        Dictionary(uniqueKeysWithValues: zip(recentIDs, recentIDs.indices))
    }

    var pickerModels: [LocalModel] {
        let installed = self.installed
        let current = models.filter { model in
            let available = installed.contains(model.id)
            return (model.format == .gguf || available || model.id == status?.id)
                && !model.belongsInArchive(installed: available)
        }
        let hardware = LocalModelHardware.current(replacing: status?.memory)
        let ranked = hardware.recommendations(from: current, quantized: {
            $0.id == status?.id && status?.memory?.quantized == true
        }) { $0 }
        let recommended = ranked.picks + ranked.remaining
        guard !installed.isEmpty else { return recommended }
        let recency = modelRecency
        // Stable sorting keeps the hardware recommendation order for equal or missing scores.
        let installedModels = recommended.filter { installed.contains($0.id) }.sorted { lhs, rhs in
            let left = recency[lhs.id] ?? Int.max
            let right = recency[rhs.id] ?? Int.max
            if left != right { return left < right }
            return (lhs.modelSpecs?.catalogScore?.points ?? -.infinity)
                > (rhs.modelSpecs?.catalogScore?.points ?? -.infinity)
        }
        return installedModels + recommended.filter { !installed.contains($0.id) }
    }

    var selectedModel: LocalModel? { models.first { $0.id == history.chat.model } }

    func modelName(_ id: String) -> String {
        if let model = models.first(where: { $0.id == id }) { return model.name }
        if id.hasPrefix("/") { return URL(filePath: id).deletingPathExtension().lastPathComponent }
        return "Unavailable Model"
    }

    func refreshModels() {
        installed = Set(models.compactMap { model in
            model.isInstalled(in: modelsDirectory) ? model.id : nil
        })
    }

    func installState(_ model: LocalModel) -> LocalModelInstallState {
        if let transfer = transfers[model.id] { return transfer }
        if installed.contains(model.id) { return .installed }
        if model.isFile { return .failed("This model is missing. Open its file or folder again.") }
        return .available
    }

    var importState: LocalModelInstallState {
        guard let id = importer.selectedFile?.id else { return .available }
        if let transfer = transfers[id] { return transfer }
        let path = modelsDirectory.appending(path: "\(id).gguf").path
        return installed.contains(path) ? .installed : .available
    }

    func lookup(_ query: String) async throws -> HuggingFaceRepository {
        guard !busy else { throw ChatFailure("Finish the current model operation and try again.") }
        let search = Task {
            var result: HuggingFaceRepository?
            try await runtime.run(ModelRequest(operation: .lookup, repository: query)) { event in
                result = event.repository
            }
            guard let result else { throw ChatFailure("No GGUF repository was returned.") }
            return result
        }
        lookupTask = search
        defer {
            lookupTask = nil
            endOperation()
        }
        return try await withTaskCancellationHandler { try await search.value } onCancel: { search.cancel() }
    }

    func install(_ model: LocalModel) {
        guard !model.isFile else { return }
        transfer(ModelRequest(operation: .download, directory: modelsDirectory.path, model: model.id), id: model.id)
    }

    func stopDownload(_ id: String) {
        // The menu can outlive its transfer. Never cancel a later chat or another model.
        guard transferID == id else { return }
        stop()
    }

    func importModel(_ repository: HuggingFaceRepository, file: HuggingFaceRepository.File) {
        let request = ModelRequest(operation: .import, directory: modelsDirectory.path,
                                   repository: repository.repository, revision: repository.revision, file: file.path)
        transfer(request, id: file.id)
    }

    func chooseFile() {
        guard !busy else {
            modelError = "Finish the current model operation before opening a file."
            return
        }
        fileTarget = modelTarget
        choosingFile = true
    }

    func openFile(_ url: URL, for target: ModelTarget?) {
        guard url.isFileURL, url.hasDirectoryPath || ["gguf", "safetensors"].contains(url.pathExtension.lowercased()) else {
            modelError = "Choose a GGUF file or a local Safetensors model folder."
            return
        }
        transfer(ModelRequest(operation: .inspect, model: url.path), id: url.path, target: target)
    }

    private func transfer(_ request: ModelRequest, id: String, target: ModelTarget? = nil) {
        guard !busy else { return }
        transferID = id
        transfers[id] = .checking
        task = Task {
            defer {
                transferID = nil
                endOperation()
            }
            do {
                var imported: LocalFile?
                try await runtime.run(request) { event in
                    switch event.type {
                    case .progress: transfers[id] = event.progress
                    case .imported: imported = event.file
                    default: throw ChatFailure("Unexpected model installation event.")
                    }
                }
                if let imported {
                    try db.register(imported)
                    files = try db.localFiles().map(LocalModel.init(file:))
                }
                refreshModels()
                guard installed.contains(imported?.path ?? id) else {
                    throw ChatFailure("The model could not be installed. Check the destination and try again.")
                }
                transfers[id] = nil
                if let imported, request.operation == .inspect { use(LocalModel(file: imported), for: target) }
            } catch {
                transfers[id] = nil
                if interruptedForMemory {
                    transfers[id] = .failed(Self.memoryMessage)
                } else if !Task.isCancelled {
                    if request.operation == .inspect { modelError = error.localizedDescription }
                    else { transfers[id] = .failed(error.localizedDescription) }
                }
            }
        }
    }

    func observeLoad(_ event: ModelEvent, model: String) {
        api.modelID = event.modelID
        api.generation = event.generation
        api.toolCalling = event.toolCalling == true
        if event.type == .loading {
            status = LocalModelStatus(id: model, name: modelName(model), phase: .starting, loadProgress: event.fraction)
            return
        }
        // A reused model emits loaded again without a preceding loading event.
        var loaded = LocalModelStatus(id: model, name: modelName(model), phase: .loaded)
        loaded.memory = event.modelMemory
        if status?.id == model {
            loaded.lastUsage = status?.lastUsage
            loaded.lastTiming = status?.lastTiming
        }
        status = loaded
        monitorContext()
        if let memory = event.modelMemory {
            var fits = contextFits[model] ?? ModelContextFits()
            let lastFit = memory.quantized ? fits.quantized : fits.standard
            guard lastFit != memory.contextTokens else { return }
            if memory.quantized { fits.quantized = memory.contextTokens }
            else { fits.standard = memory.contextTokens }
            do {
                try db.saveContextFits(fits, for: model)
                contextFits[model] = fits
            } catch {
                storageError = error.localizedDescription
            }
        }
    }

    func canToggle(_ id: String) -> Bool {
        if status?.id == id { return status?.phase != .stopping && transferID == nil && lookupTask == nil }
        return !busy && installed.contains(id)
    }

    func toggle(_ id: String, replacing generation: UInt64? = nil) {
        guard canToggle(id) else { return }
        if status?.id != id {
            guard approveChange(to: id, replacing: generation, send: false) else { return }
            load(id)
        } else if let task {
            unloadWhenIdle = true
            status?.phase = .stopping
            api.interrupt()
            task.cancel()
        } else {
            unload()
        }
    }

    private func load(_ id: String) {
        guard !busy else { return }
        if let reason = beginInference(id, operation: "Load") {
            storageError = reason
            return
        }
        let request = ModelRequest(operation: .load, directory: modelsDirectory.path, model: id)
        task = Task {
            defer { endOperation() }
            do {
                try await runtime.run(request) { event in
                    observeLoad(event, model: id)
                }
                finishInference()
            } catch {
                finishInference(error)
                if interruptedForMemory { storageError = Self.memoryMessage }
                else if !Task.isCancelled { storageError = error.localizedDescription }
            }
        }
    }

    func clearResidentModel() {
        status = nil
        api.modelID = nil
        api.generation = nil
        api.toolCalling = false
    }

    func unload() {
        guard !busy else { return }
        status?.phase = .stopping
        task = Task {
            defer { endOperation() }
            do {
                try await runtime.run(ModelRequest(operation: .unload)) { _ in
                    clearResidentModel()
                }
            } catch {
                status?.phase = .loaded
                if !Task.isCancelled { storageError = error.localizedDescription }
            }
        }
    }
}
