import Foundation
import FritzChatCore
import FritzChatUI
import Observation
import OSLog

@MainActor @Observable
final class Workspace {
    struct Reply {
        let chat: Int64
        let turn: Int64
        var loading: Double?
        var text = ""
    }

    let db: ChatDatabase
    let runtime: NativeRuntime
    var api: LocalAPI { runtime.api }
    private(set) var waitingForAPI = false
    var modelChange: ModelChange?
    private(set) var catalog: NativeRuntime.Catalog
    private(set) var checkingCatalog = false
    private(set) var modelStorage: ModelStorage
    var modelsDirectory: URL { modelStorage.directory }
    let importer = HuggingFaceImport()
    private(set) var history: ChatHistory
    private(set) var reply: Reply?
    private(set) var currentError: String?
    var storageError: String?
    var renamingChat: Chat?
    var deletingChat: Chat?

    var files: [LocalModel]
    var installed: Set<String> = []
    var recentIDs: [String]
    var contextFits: [String: ModelContextFits]
    var status: LocalModelStatus?
    private(set) var memoryAttempt: ModelMemoryAttempt?
    var lastTiming: LocalModelTiming? { status?.lastTiming }
    var transferID: String?
    var transfers: [String: LocalModelInstallState] = [:]
    var modelError: String?
    var catalogRequest: SetupRequest?
    var choosingFile = false
    var fileTarget: ModelTarget?
    var task: Task<Void, Never>?
    var lookupTask: Task<HuggingFaceRepository, Error>?
    var unloadWhenIdle = false
    private var shuttingDown = false
    private let readPressure: () -> DispatchSource.MemoryPressureEvent?
    @ObservationIgnored private var memoryMonitor: (any DispatchSourceMemoryPressure)?
    @ObservationIgnored private var contextMonitor: Task<Void, Never>?
    @ObservationIgnored private var idleContext = IdleContextPolicy()
    @ObservationIgnored private(set) var resizingContext = false
    private(set) var interruptedForMemory = false
    static let memoryMessage = "There isn’t enough memory for local chat right now. Close other apps or try again later."

    convenience init(database: URL, modelStorage: ModelStorage, runtime: NativeRuntime) throws {
        try self.init(database: database, modelStorage: modelStorage, runtime: runtime,
                      readPressure: { LocalModelHardware.memoryPressure })
        let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        monitor.setEventHandler { [weak self] in
            guard let self, let level = self.memoryMonitor?.data else { return }
            self.memoryPressureChanged(level)
        }
        memoryMonitor = monitor
        monitor.activate()
    }

    // Keep system notifications paired with the system reader. Tests that inject
    // pressure also drive changes explicitly through memoryPressureChanged(_:).
    init(database: URL, modelStorage: ModelStorage, runtime: NativeRuntime,
         readPressure: @escaping () -> DispatchSource.MemoryPressureEvent?) throws {
        let db = try ChatDatabase(url: database)
        self.db = db
        self.runtime = runtime
        catalog = runtime.initialCatalog
        self.readPressure = readPressure
        self.modelStorage = modelStorage
        history = try db.change { try db.pruneArchive(now: .now) }
        files = try db.localFiles().map(LocalModel.init(file:))
        contextFits = try db.contextFits()
        recentIDs = try db.recentModels()
        refreshModels()
        api.signal.onChange = { [weak self] in self?.processAPIQueue() }
    }

    var busy: Bool { task != nil || lookupTask != nil || shuttingDown }

    func setModelsDirectory(_ directory: URL) throws {
        guard !busy else { throw ChatFailure("Finish the current model operation and try again.") }
        guard directory.path != modelsDirectory.path else { return }
        try modelStorage.select(directory)
        transfers.removeAll()
        refreshModels()
        // A loaded catalog ID now resolves relative to a different folder.
        if let status, !status.id.hasPrefix("/") { unload() }
    }

    var canSend: Bool {
        let canQueue = api.active != nil && status?.phase == .running && status?.id == history.chat.model
        return !waitingForAPI && !shuttingDown && (!busy || canQueue) && history.chat.model != nil
            && !history.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var canReplaceChat: Bool { reply == nil && !waitingForAPI && !shuttingDown }

    @discardableResult
    func refreshCatalog(manual: Bool = false) async -> String? {
        guard let updates = runtime.updates else { return "Catalog updates are unavailable." }
        guard !checkingCatalog, !shuttingDown else { return nil }
        checkingCatalog = true
        defer { checkingCatalog = false }
        do {
            guard let next = try await updates.check(after: catalog.version, current: catalog.release, manual: manual),
                  !shuttingDown else { return nil }
            catalog = try await runtime.installCatalog(next)
            refreshModels()
            try await updates.save(next)
            return nil
        } catch {
            NativeRuntime.catalogLog.error("Model catalog refresh failed. \(error.localizedDescription, privacy: .private)")
            return error.localizedDescription
        }
    }

    func newChat() {
        replaceChat()
    }

    func deleteChat(_ id: Int64) {
        guard id == history.chat.id else { return }
        replaceChat(delete: true)
    }

    @discardableResult
    func restoreChat(_ id: Int64) -> Bool {
        guard history.archived.contains(where: { $0.id == id }) else { return false }
        return replaceChat(restoring: id)
    }

    @discardableResult
    private func replaceChat(restoring id: Int64? = nil, delete: Bool = false) -> Bool {
        guard canReplaceChat else { return false }
        do {
            history = try db.replaceChat(history.chat.id, restoring: id, delete: delete)
            currentError = nil
            return true
        } catch {
            storageError = error.localizedDescription
            return false
        }
    }

    func renameChat(_ id: Int64, title: String) {
        guard id == history.chat.id, !title.isEmpty else { return }
        if change({ try db.renameChat(id, title: title) }) { renamingChat = nil }
    }

    func deleteArchivedChat(_ id: Int64) {
        change { try db.deleteArchivedChat(id) }
    }

    func pruneArchive(now: Date = .now, retentionDays: Int? = nil) {
        guard !shuttingDown else { return }
        guard retentionDays != nil || history.expiredCount(after: history.retentionDays, now: now) > 0 else { return }
        change { try db.pruneArchive(now: now, retentionDays: retentionDays) }
    }

    func editDraft(_ draft: String, chat: Int64) {
        guard history.chat.id == chat, draft != history.draft else { return }
        waitingForAPI = false
        do {
            try db.saveDraft(draft, chat: chat)
            history.draft = draft
        } catch {
            storageError = error.localizedDescription
        }
    }

    func selectModel(_ model: String) {
        guard canReplaceChat else { return }
        let chat = history.chat
        if model.hasPrefix("/") {
            guard URL(filePath: model).pathExtension.lowercased() == "gguf" || files.contains(where: { $0.id == model }) else { return }
        } else {
            guard installed.contains(model) else { return }
        }
        guard chat.model != model else { return }
        if change({
            try db.selectModel(model, chat: chat.id)
            try recordModelSelection(model)
        }) { currentError = nil }
    }

    func recordModelSelection(_ id: String) throws {
        try db.recordSelection(id)
        recentIDs = try db.recentModels()
    }

    // Imported files have no effort parameter. Keep nil distinct from an
    // explicit Off, which must override a template that defaults to thinking.
    var requestEffort: ChatReasoningEffort? {
        history.chat.effort ?? selectedModel?.guidance.defaultEffort
    }

    var effort: ChatReasoningEffort { requestEffort ?? .none }

    func setEffort(_ value: ChatReasoningEffort) {
        guard canReplaceChat, selectedModel?.guidance.efforts.contains(value) == true else { return }
        change { try db.saveEffort(value, chat: history.chat.id) }
    }

    func send(replacing generation: UInt64? = nil) {
        let chat = history.chat
        guard canSend, let model = chat.model else { return }
        guard approveChange(to: model, replacing: generation, send: true) else { return }
        if api.active != nil {
            // Reserve the next turn for the UI. Leave the draft untouched until admission.
            waitingForAPI = true
            return
        }
        if let reason = beginInference(model, operation: "Send") {
            currentError = reason
            return
        }
        let draft = history.draft
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let messages = history.turns.flatMap(\.messages) + [Message(role: .user, content: prompt)]
        guard change({ try db.begin(prompt, chat: chat.id) }), let turn = history.turns.last else {
            memoryAttempt?.outcome = "Failed"
            return
        }

        currentError = nil
        reply = Reply(chat: chat.id, turn: turn.id)
        let request = ModelRequest(operation: .chat, directory: modelsDirectory.path, model: model, messages: messages,
                                   effort: requestEffort)
        task = Task { await generate(request, model: model, draft: draft) }
    }

    private func generate(_ request: ModelRequest, model: String, draft: String) async {
        defer {
            reply = nil
            endOperation()
        }
        do {
            var outcome: Turn.Outcome?
            try await runtime.run(request) { event in
                switch event.type {
                case .loading, .loaded:
                    reply?.loading = event.fraction
                    observeLoad(event, model: model)
                case .generating:
                    reply?.loading = nil
                    status?.phase = .running
                case .delta: reply?.text += event.text ?? ""
                case .complete:
                    guard let text = event.text, !text.isEmpty else { throw ChatFailure("The response was empty.") }
                    reply?.text = text
                    status?.lastUsage = event.usage
                    status?.lastTiming = event.timing
                    outcome = event.truncated == true ? .truncated : .complete
                default: throw ChatFailure("Unexpected event from the local model.")
                }
            }
            guard let outcome else { throw ChatFailure("The local model stopped before completing its response.") }
            finishInference()
            finish(draft: draft, outcome: outcome)
        } catch {
            finishInference(error)
            if interruptedForMemory {
                finish(draft: draft, outcome: .failed, error: Self.memoryMessage)
            } else if Task.isCancelled {
                finish(draft: draft, outcome: .stopped)
            } else {
                finish(draft: draft, outcome: .failed, error: error.localizedDescription)
            }
        }
    }

    private func finish(draft: String, outcome: Turn.Outcome, error: String? = nil) {
        guard let reply else { return }
        var restored = false
        let saved = change {
            if reply.text.isEmpty { restored = try db.restoreDraft(draft, chat: reply.chat, turn: reply.turn) }
            if !restored { try db.finish(reply.turn, response: reply.text, outcome: outcome, error: error) }
        }
        if saved && restored { currentError = error }
    }

    func dismissError() {
        currentError = nil
    }

    func stop() {
        if waitingForAPI { waitingForAPI = false }
        else if api.active == nil { task?.cancel() }
    }

    // Keep the latest attempt separate from the live model. A rejected fit
    // has no resident model and the chat banner may already be dismissed.
    func beginInference(_ model: String, operation: String) -> String? {
        if model == status?.id { idleContext.resetSamples() } else { idleContext = IdleContextPolicy() }
        let level = readPressure()
        memoryAttempt = ModelMemoryAttempt(modelName: modelName(model), operation: operation, pressure: level)
        guard level != .normal && level != .warning else { return nil }
        memoryAttempt?.outcome = level == .critical ? "Blocked" : "Pressure unavailable"
        releaseForMemoryPressure()
        return level == nil ? "Hancho couldn’t check memory pressure on this Mac. Try again." : Self.memoryMessage
    }

    func finishInference(_ error: Error? = nil) {
        recordPressure(readPressure())
        if interruptedForMemory {
            memoryAttempt?.outcome = "Interrupted"
        } else if Task.isCancelled {
            memoryAttempt?.outcome = "Stopped"
        } else if let error {
            let failure = (error as? ChatFailure)?.memoryFailure
            memoryAttempt?.failure = failure
            memoryAttempt?.outcome = failure?.reason == .pressure ? "Pressure blocked load" : "Failed"
        } else {
            memoryAttempt?.outcome = reply == nil && api.active == nil ? "Loaded" : "Completed"
        }
    }

    private func recordPressure(_ level: DispatchSource.MemoryPressureEvent?) {
        guard let level, memoryAttempt?.outcome == nil else { return }
        if level.contains(.critical) {
            memoryAttempt?.peakPressure = .critical
        } else if level.contains(.warning), memoryAttempt?.peakPressure != .critical {
            memoryAttempt?.peakPressure = .warning
        }
    }

    func memoryPressureChanged(_ level: DispatchSource.MemoryPressureEvent) {
        recordPressure(level)
        guard level.contains(.critical) else { return }
        if let status, status.phase != .stopping, memoryAttempt?.outcome != nil {
            memoryAttempt = ModelMemoryAttempt(modelName: status.name, operation: "Unload", pressure: .critical)
            memoryAttempt?.outcome = "Released"
        }
        releaseForMemoryPressure()
    }

    // The monitor is independent of the popover. Keep it off the foreground
    // task so a user can send or unload while a check is queued. NativeRuntime
    // serializes the work with all model operations.
    func monitorContext() {
        guard memoryMonitor != nil, contextMonitor == nil, !shuttingDown else { return }
        contextMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5), tolerance: .seconds(1)) }
                catch { return }
                guard let self else { return }
                guard self.status != nil else {
                    self.contextMonitor = nil
                    return
                }
                await self.checkIdleContext(freeAndCached: LocalModelHardware.freeAndCachedBytes)
            }
        }
    }

    func checkIdleContext(freeAndCached: UInt64?, now: ContinuousClock.Instant = .now) async {
        guard !busy, !resizingContext, !waitingForAPI, modelChange == nil, api.queued == 0,
              let current = status, current.phase == .loaded, current.memory != nil else {
            idleContext.resetSamples()
            return
        }
        let pressure = readPressure()
        if let pressure, pressure.contains(.critical) {
            memoryPressureChanged(pressure)
            return
        }
        guard let direction = idleContext.sample(pressure, freeAndCached: freeAndCached, now: now) else { return }
        resizingContext = true
        defer {
            resizingContext = false
            processAPIQueue()
        }
        do {
            try await runtime.run(ModelRequest(operation: .resize, grow: direction == .grow)) { event in
                guard !shuttingDown, status?.id == current.id, status?.phase == .loaded else { return }
                // Leave the explicit load/send attempt, timing, usage and saved
                // model preference alone. A skipped resize produces no event.
                if event.type == .loaded { status?.memory = event.modelMemory }
                if event.type == .unloaded { clearResidentModel() }
            }
        } catch {
            if !Task.isCancelled {
                Logger(subsystem: "dev.fritz.Hancho", category: "Inference")
                    .error("Idle context check failed. \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func releaseForMemoryPressure() {
        waitingForAPI = false
        guard !shuttingDown, status?.phase != .stopping else { return }
        let starting = task != nil && transferID == nil
        guard status != nil || starting else { return }
        guard busy else { unload(); return }
        // Unload on the serial runtime queue as soon as the worker unwinds.
        // A cancelled download can resume from its partial file.
        interruptedForMemory = true
        unloadWhenIdle = true
        status?.phase = .stopping
        api.interrupt()
        task?.cancel()
        lookupTask?.cancel()
    }

    func endOperation() {
        task = nil
        interruptedForMemory = false
        if status?.phase == .running { status?.phase = .loaded }
        if status?.phase == .starting {
            if Task.isCancelled { unloadWhenIdle = true } else { status = nil }
        }
        if unloadWhenIdle && !shuttingDown {
            waitingForAPI = false
            unloadWhenIdle = false
            unload()
        } else if waitingForAPI {
            waitingForAPI = false
            send()
        }
        processAPIQueue()
    }

    func shutdown() async {
        shuttingDown = true
        waitingForAPI = false
        api.stop(shutdown: true)
        memoryMonitor?.cancel()
        contextMonitor?.cancel()
        lookupTask?.cancel()
        task?.cancel()
        await task?.value
        await runtime.shutdown()
    }

    @discardableResult
    private func change(_ edit: () throws -> Void) -> Bool {
        do {
            history = try db.change(edit)
            return true
        } catch {
            storageError = error.localizedDescription
            return false
        }
    }
}
