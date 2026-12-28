import Foundation
import FritzChatCore
import FritzChatUI
import Observation
import OSLog

@MainActor @Observable
final class Workspace {
    struct Reply {
        let project: Int64
        let chat: Int64
        let turn: Int64
        let title: String
        var loading: Double?
        var text = ""
    }

    let db: ChatDatabase
    let runtime: NativeRuntime
    private(set) var catalog: NativeRuntime.Catalog
    private(set) var checkingCatalog = false
    private(set) var modelStorage: ModelStorage
    var modelsDirectory: URL { modelStorage.directory }
    let importer = HuggingFaceImport()
    private(set) var history: ChatHistory
    private(set) var reply: Reply?
    private var failures: [Int64: String] = [:]
    var storageError: String?
    var editor: ProjectDraft?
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
        history = try db.history()
        files = try db.localFiles().map(LocalModel.init(file:))
        contextFits = try db.contextFits()
        recentIDs = try db.recentModels()
        refreshModels()
        if history.projects.isEmpty { newProject() }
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
        !busy && history.chat?.model != nil && !history.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var currentError: String? { history.chat.flatMap { failures[$0.id] } }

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

    func newProject() {
        let suggested = recentIDs.first(where: installed.contains) ?? models.first(where: { installed.contains($0.id) })?.id
        editor = ProjectDraft(name: history.projects.isEmpty ? "First Project" : "", model: suggested)
    }

    func editProject(_ id: Int64) {
        guard let project = history.projects.first(where: { $0.id == id }) else { return }
        editor = ProjectDraft(project: id, name: project.name, model: project.model)
    }

    func saveProject(_ draft: ProjectDraft, model: String?) {
        guard draft.validate(against: history.projects) else { return }
        do {
            history = try db.change {
                if let id = draft.project {
                    try db.editProject(id, name: draft.trimmed, model: model)
                    // An explicit change in Project Settings also applies to its open chat.
                    if let model, let project = history.projects.first(where: { $0.id == id }),
                       model != project.model, let chat = project.currentChat, chat != reply?.chat {
                        try db.selectModel(model, chat: chat, project: id)
                    }
                } else {
                    try db.createProject(draft.trimmed, model: model)
                }
                if let model { try db.recordSelection(model) }
            }
            editor = nil
            recentIDs = try db.recentModels()
        } catch {
            draft.error = error.localizedDescription
        }
    }

    func deleteProject(_ id: Int64) {
        guard reply?.project != id else { return }
        if change({ try db.deleteProject(id) }) { editor = nil }
    }

    func selectProject(_ id: Int64) {
        guard id != history.project?.id, history.projects.contains(where: { $0.id == id }) else { return }
        change { try db.selectProject(id) }
    }

    func newChat() {
        if let project = history.project { newChat(in: project.id) }
    }

    func newChat(in project: Int64) {
        change {
            if project != history.project?.id { try db.selectProject(project) }
            try db.newChat(in: project)
        }
    }

    func selectChat(_ id: Int64) {
        guard id != history.chat?.id, let project = history.project(containing: id),
              project.chats.contains(where: { $0.id == id && !$0.archived }) else { return }
        change {
            if project.id != history.project?.id { try db.selectProject(project.id) }
            try db.selectChat(id, in: project.id)
        }
    }

    func showReply() {
        if let reply { selectChat(reply.chat) }
    }

    func renameChat(_ id: Int64, title: String) {
        guard history.project(containing: id) != nil, !title.isEmpty else { return }
        if change({ try db.renameChat(id, title: title) }) { renamingChat = nil }
    }

    func updateChat(_ id: Int64, action: ChatHistoryAction) {
        guard let project = history.project(containing: id), reply?.chat != id else { return }
        if change({ try db.updateChat(id, in: project.id, action: action) }), action == .delete {
            failures[id] = nil
        }
    }

    func editDraft(_ draft: String, chat: Int64) {
        guard history.chat?.id == chat, draft != history.draft else { return }
        do {
            try db.saveDraft(draft, chat: chat)
            history.draft = draft
        } catch {
            storageError = error.localizedDescription
        }
    }

    func selectModel(_ model: String) {
        guard let chat = history.chat, let project = history.project, chat.id != reply?.chat else { return }
        if model.hasPrefix("/") {
            guard URL(filePath: model).pathExtension.lowercased() == "gguf" else { return }
        } else {
            guard installed.contains(model) else { return }
        }
        guard chat.model != model else { return }
        if change({
            try db.selectModel(model, chat: chat.id, project: project.id)
            try db.recordSelection(model)
            recentIDs = try db.recentModels()
        }) { failures[chat.id] = nil }
    }

    var effort: ChatReasoningEffort {
        history.chat?.effort ?? selectedModel?.guidance.defaultEffort ?? .none
    }

    func setEffort(_ value: ChatReasoningEffort) {
        guard let chat = history.chat, reply?.chat != chat.id, selectedModel?.guidance.efforts.contains(value) == true else { return }
        change { try db.saveEffort(value, chat: chat.id) }
    }

    func send() {
        guard canSend, let project = history.project, let chat = history.chat, let model = chat.model else { return }
        if let reason = beginInference(model, operation: "Send") {
            failures[chat.id] = reason
            return
        }
        let draft = history.draft
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let messages = history.turns.flatMap(\.messages) + [Message(role: .user, content: prompt)]
        guard change({ try db.begin(prompt, chat: chat.id) }), let turn = history.turns.last else {
            memoryAttempt?.outcome = "Failed"
            return
        }

        failures[chat.id] = nil
        reply = Reply(project: project.id, chat: chat.id, turn: turn.id, title: history.chat?.title ?? chat.title)
        let request = ModelRequest(operation: .chat, directory: modelsDirectory.path, model: model, messages: messages,
                                   effort: chat.effort)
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
        if saved && restored { failures[reply.chat] = error }
    }

    func dismissError() {
        if let chat = history.chat { failures[chat.id] = nil }
    }

    func stop() { task?.cancel() }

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
            memoryAttempt?.outcome = reply == nil ? "Loaded" : "Completed"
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
        guard !busy, let current = status, current.phase == .loaded, current.memory != nil else {
            idleContext.resetSamples()
            return
        }
        let pressure = readPressure()
        if let pressure, pressure.contains(.critical) {
            memoryPressureChanged(pressure)
            return
        }
        guard let direction = idleContext.sample(pressure, freeAndCached: freeAndCached, now: now) else { return }
        do {
            try await runtime.run(ModelRequest(operation: .resize, grow: direction == .grow)) { event in
                guard !shuttingDown, status?.id == current.id, status?.phase == .loaded else { return }
                // Leave the explicit load/send attempt, timing, usage and saved
                // model preference alone. A skipped resize produces no event.
                if event.type == .loaded { status?.memory = event.modelMemory }
                if event.type == .unloaded { status = nil }
            }
        } catch {
            if !Task.isCancelled {
                Logger(subsystem: "dev.fritz.Hancho", category: "Inference")
                    .error("Idle context check failed. \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func releaseForMemoryPressure() {
        guard !shuttingDown, status?.phase != .stopping else { return }
        let starting = task != nil && transferID == nil
        guard status != nil || starting else { return }
        guard busy else { unload(); return }
        // Unload on the serial runtime queue as soon as the worker unwinds.
        // A cancelled download can resume from its partial file.
        interruptedForMemory = true
        unloadWhenIdle = true
        status?.phase = .stopping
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
            unloadWhenIdle = false
            unload()
        }
    }

    func shutdown() async {
        shuttingDown = true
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
