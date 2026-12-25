import SQLite3
import XCTest
@testable import Hancho

@MainActor final class WorkspaceTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func open(_ directory: URL) throws -> Workspace {
        try Workspace(database: directory.appending(path: "chat.sqlite"), modelsDirectory: directory,
                      runtime: NativeRuntime())
    }

    func testArchivedModelReturnsToPickerWhileInstalled() throws {
        let directory = try directory()
        let workspace = try open(directory)
        let archived = try XCTUnwrap(workspace.models.first(where: \.isArchived))
        let file = archived.url(in: directory)
        XCTAssertFalse(workspace.pickerModels.contains { $0.id == archived.id })
        XCTAssertTrue(workspace.pickerModels.contains { !$0.isArchived })

        try Data().write(to: file)
        workspace.refreshModels()
        XCTAssertTrue(workspace.pickerModels.contains { $0.id == archived.id })
        try FileManager.default.removeItem(at: file)
        workspace.refreshModels()
        XCTAssertFalse(workspace.pickerModels.contains { $0.id == archived.id })
        XCTAssertTrue(workspace.models.contains { $0.id == archived.id })
    }

    private func firstProject(_ workspace: Workspace) throws {
        let editor = try XCTUnwrap(workspace.editor)
        XCTAssertEqual(editor.name, "First Project")
        XCTAssertTrue(workspace.history.projects.isEmpty)
        workspace.saveProject(editor, model: nil)
        XCTAssertNil(workspace.editor)
    }

    private func waitForOperation(_ workspace: Workspace) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while workspace.busy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(workspace.busy)
        XCTAssertNil(workspace.reply)
        XCTAssertNil(workspace.storageError)
    }

    func testModelStatusTracksLoadedBuffersAndReusedPrompt() async throws {
        let root = try directory()
        let model = root.appending(path: "memory.gguf")
        try TinyModel.write(to: model)
        let workspace = try open(root)
        try firstProject(workspace)
        let chat = try XCTUnwrap(workspace.history.chat)
        workspace.openFile(model, for: workspace.modelTarget)
        try await waitForOperation(workspace)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)

        let standard = try XCTUnwrap(workspace.status?.memory)
        XCTAssertEqual(standard.contextTokens, 1024)
        XCTAssertFalse(standard.quantized)
        XCTAssertGreaterThan(standard.weightBytes, 0)
        XCTAssertGreaterThan(standard.contextBytes, 0)
        XCTAssertGreaterThan(standard.computeBytes, 0)
        XCTAssertEqual(standard.mappedBytes, 0)
        XCTAssertNil(workspace.status?.lastUsage)

        workspace.editDraft("Hello", chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        let first = try XCTUnwrap(workspace.status?.lastUsage)
        XCTAssertEqual(first.cachedInputTokens, 0)
        XCTAssertEqual(first.outputTokens, 1)
        workspace.editDraft("What else?", chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        let second = try XCTUnwrap(workspace.status?.lastUsage)
        XCTAssertGreaterThan(second.inputTokens, first.inputTokens)
        XCTAssertGreaterThan(second.cachedInputTokens, 0)
        XCTAssertLessThanOrEqual(second.cachedInputTokens, first.inputTokens)

        workspace.setQuantized(true, for: model.path)
        XCTAssertEqual(workspace.status?.memory, standard, "Preferences only apply on the next load")
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        XCTAssertNil(workspace.status)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        let compact = try XCTUnwrap(workspace.status?.memory)
        XCTAssertTrue(compact.quantized)
        XCTAssertEqual(compact.contextTokens, standard.contextTokens)
        XCTAssertLessThan(compact.contextBytes, standard.contextBytes)
        XCTAssertNil(workspace.status?.lastUsage)
        await workspace.shutdown()
    }

    func testNativeTurnStaysWithItsChatAcrossProjectSwitchAndRelaunch() async throws {
        let root = try directory()
        let model = root.appending(path: "tiny chat.gguf")
        try TinyModel.write(to: model)
        let workspace = try open(root)
        try firstProject(workspace)
        let firstProject = try XCTUnwrap(workspace.history.project)
        let original = try XCTUnwrap(workspace.history.chat)
        workspace.editDraft("Hello", chat: original.id)
        XCTAssertFalse(workspace.canSend)
        workspace.openFile(model, for: workspace.modelTarget)
        try await waitForOperation(workspace)
        XCTAssertEqual(workspace.selectedModel?.id, model.path, workspace.modelError ?? "")
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        XCTAssertEqual(workspace.status?.phase, .loaded)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        XCTAssertNil(workspace.status)
        workspace.send()
        XCTAssertNotNil(workspace.reply)
        workspace.newChat()
        let next = try XCTUnwrap(workspace.history.chat)
        XCTAssertEqual(next.model, model.path)
        workspace.editDraft("Independent draft", chat: next.id)
        workspace.newProject()
        let editor = try XCTUnwrap(workspace.editor)
        editor.name = "Notes"
        workspace.saveProject(editor, model: nil)
        let notes = try XCTUnwrap(workspace.history.chat)
        XCTAssertNil(notes.model)
        workspace.editDraft("Notes draft", chat: notes.id)
        try await waitForOperation(workspace)
        XCTAssertTrue(workspace.history.turns.isEmpty)
        XCTAssertEqual(workspace.history.draft, "Notes draft")
        await workspace.shutdown()

        let reopened = try open(root)
        XCTAssertEqual(reopened.history.chat?.id, notes.id)
        XCTAssertEqual(reopened.history.draft, "Notes draft")
        reopened.selectProject(firstProject.id)
        XCTAssertEqual(reopened.history.chat?.id, next.id)
        XCTAssertEqual(reopened.selectedModel?.name, "tiny chat")
        XCTAssertTrue(reopened.installed.contains(model.path))
        XCTAssertEqual(reopened.history.chat?.title, "Independent draft")
        XCTAssertEqual(reopened.history.chat?.model, model.path)
        XCTAssertEqual(reopened.history.draft, "Independent draft")
        reopened.selectChat(original.id)
        XCTAssertEqual(reopened.history.turns.map(\.response), ["OK"], reopened.currentError ?? "")
        reopened.editDraft("What else?", chat: original.id)
        reopened.send()
        try await waitForOperation(reopened)
        XCTAssertEqual(reopened.history.turns.map(\.response), ["OK", "Again"], reopened.currentError ?? "")
        reopened.selectChat(next.id)
        reopened.send()
        try await waitForOperation(reopened)
        XCTAssertEqual(reopened.history.turns.map(\.response), ["OK"], "The resident model must not carry history between chats.")
        reopened.deleteChat(next.id)
        XCTAssertEqual(reopened.history.chat?.id, original.id)
        XCTAssertEqual(reopened.history.turns.count, 2)
        reopened.deleteProject(firstProject.id)
        XCTAssertEqual(reopened.history.chat?.id, notes.id)
        XCTAssertEqual(reopened.history.draft, "Notes draft")
        await reopened.shutdown()
    }

    func testFailedLoadsAndCancellationPreserveTheRightDraft() async throws {
        let root = try directory()
        let workspace = try open(root)
        try firstProject(workspace)
        let chat = try XCTUnwrap(workspace.history.chat)
        let model = root.appending(path: "absent.gguf")
        workspace.selectModel(model.path)
        workspace.editDraft("  Try this\n", chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        XCTAssertNotNil(workspace.currentError)
        XCTAssertEqual(workspace.history.draft, "  Try this\n")
        XCTAssertTrue(workspace.history.turns.isEmpty)

        workspace.send()
        workspace.editDraft("New question", chat: chat.id)
        workspace.stop()
        try await waitForOperation(workspace)
        XCTAssertEqual(workspace.history.turns.last?.outcome, .stopped)
        XCTAssertEqual(workspace.history.draft, "New question")
        workspace.send()
        await workspace.shutdown()
        let reopened = try open(root)
        XCTAssertEqual(reopened.history.draft, "New question")
        XCTAssertEqual(reopened.history.turns.map(\.prompt), ["Try this"])
    }

    func testOnlyLocalWeightsCanBeSelectedAndStreamed() async throws {
        let root = try directory()
        let runtime = try NativeRuntime()
        let workspace = try Workspace(database: root.appending(path: "state.sqlite"), modelsDirectory: root, runtime: runtime)
        try firstProject(workspace)
        let model = try XCTUnwrap(workspace.models.first)
        let path = root.appending(path: model.file)
        try TinyModel.write(to: path)
        workspace.refreshModels()
        workspace.selectModel(model.id)
        for invalid in ["http://127.0.0.1:11434", "ollama", "openai", "bosun", "/tmp/model.bin"] {
            workspace.selectModel(invalid)
            XCTAssertEqual(workspace.history.chat?.model, model.id)
        }

        let request = ModelRequest(operation: .chat, directory: root.path, model: path.path,
                                   messages: [Message(role: .user, content: "Hi")])
        var streamed = ""
        var complete: String?
        try await runtime.run(request) { event in
            if event.type == .delta { streamed += try XCTUnwrap(event.text) }
            if event.type == .complete { complete = event.text }
        }
        XCTAssertEqual(streamed, "OK")
        XCTAssertEqual(complete, streamed)
        await workspace.shutdown()
    }

    func testPreviousChatsAndModelChoicesStayWithTheRightProject() async throws {
        let root = try directory()
        let workspace = try open(root)
        try firstProject(workspace)
        let first = try XCTUnwrap(workspace.history.chat)
        let model = try XCTUnwrap(workspace.models.first { $0.guidance.efforts.count > 1 })
        let effort = try XCTUnwrap(model.guidance.efforts.first { $0 != model.guidance.defaultEffort })
        try TinyModel.write(to: model.url(in: root))
        workspace.refreshModels()
        let target = workspace.modelTarget
        workspace.newChat()
        let second = try XCTUnwrap(workspace.history.chat)
        workspace.use(model, for: target)
        XCTAssertNil(workspace.history.chat?.model, "A selection from another chat must not replace this chat's model.")
        workspace.selectChat(first.id)
        workspace.use(model, for: target)
        workspace.setEffort(effort)
        workspace.setQuantized(true, for: model.id)
        workspace.editDraft("Unfinished", chat: first.id)
        workspace.selectChat(second.id)
        try workspace.updatePreviousChat(first.id, action: .archive)
        workspace.selectChat(first.id)
        XCTAssertEqual(workspace.history.chat?.id, second.id)
        await workspace.shutdown()

        let reopened = try open(root)
        let previous = try XCTUnwrap(reopened.history.previous.first)
        XCTAssertTrue(previous.archived)
        XCTAssertEqual(previous.title, "Unfinished")
        try reopened.updatePreviousChat(previous.id, action: .restore)
        reopened.selectChat(previous.id)
        XCTAssertEqual(reopened.history.draft, "Unfinished")
        XCTAssertEqual(reopened.effort, effort)
        XCTAssertTrue(reopened.quantized(model.id))
        XCTAssertEqual(reopened.recentIDs.first, model.id)
        try reopened.updatePreviousChat(second.id, action: .delete)
        XCTAssertEqual(reopened.history.chat?.id, first.id)
        XCTAssertTrue(reopened.history.previous.isEmpty)
        await reopened.shutdown()
    }

    func testAmbiguousPreviousDebugProfilesStaySeparate() throws {
        let root = try directory()
        let old = root.appending(path: "Hondo")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        for suffix in ["12345678", "87654321"] {
            let database = try ChatDatabase(url: old.appending(path: "dev.fritz.Hondo.debug.\(suffix).sqlite"))
            try database.createProject(suffix)
        }
        let target = try PreviousChats.database(in: root, bundleID: "dev.fritz.Hancho.debug.99999999")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(try ChatDatabase(url: target).history().projects.isEmpty)
    }

    func testPreviousDatabaseWithLiveWALUpgradesWithoutLosingDraftOrHistory() async throws {
        let root = try directory()
        let legacy = root.appending(path: "Hondo")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let url = legacy.appending(path: "dev.fritz.Hondo.debug.12345678.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let result = sqlite3_exec(connection, """
            PRAGMA journal_mode = WAL;
            CREATE TABLE projects(id INTEGER PRIMARY KEY, name TEXT, selected INTEGER, current_chat INTEGER, model TEXT);
            CREATE TABLE chats(id INTEGER PRIMARY KEY, project INTEGER, title TEXT, draft TEXT, model TEXT);
            CREATE TABLE turns(id INTEGER PRIMARY KEY, chat INTEGER, prompt TEXT, response TEXT, outcome TEXT, error TEXT);
            INSERT INTO projects VALUES (7, 'Research', 1, 9, NULL);
            INSERT INTO chats VALUES (9, 7, 'Earlier chat', 'Follow-up', NULL);
            INSERT INTO turns VALUES (4, 9, 'Hello', 'OK', 'complete', NULL);
            PRAGMA user_version = 1;
            """, nil, nil, nil)
        XCTAssertEqual(result, SQLITE_OK)
        let id = "dev.fritz.Hancho.debug.87654321"
        let target = try PreviousChats.database(in: root, bundleID: id)
        let workspace = try Workspace(database: target, modelsDirectory: root, runtime: NativeRuntime())
        XCTAssertNil(workspace.editor)
        XCTAssertEqual(workspace.history.project?.name, "Research")
        XCTAssertEqual(workspace.history.chat?.title, "Earlier chat")
        XCTAssertEqual(workspace.history.draft, "Follow-up")
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK"])
        workspace.editDraft("Updated", chat: 9)
        await workspace.shutdown()
        let reopened = try PreviousChats.database(in: root, bundleID: id)
        XCTAssertEqual(try ChatDatabase(url: reopened).history().draft, "Updated")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let other = try PreviousChats.database(in: root, bundleID: "dev.fritz.Hancho.debug.00000000")
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
    }
}
