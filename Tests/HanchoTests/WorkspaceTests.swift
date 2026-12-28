import FritzChatCore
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

    private func open(_ directory: URL, pressure: DispatchSource.MemoryPressureEvent? = .normal) throws -> Workspace {
        try Workspace(database: directory.appending(path: "chat.sqlite"), modelStorage: .init(override: directory),
                      runtime: NativeRuntime(), readPressure: { pressure })
    }

    func testBadOfflineCatalogCannotDisplaceBundledModelsOrInstallFiles() async throws {
        let root = try directory()
        let cache = root.appending(path: "catalog.signed")
        let unsigned = Data(#"{"catalog_version":1000000,"native_feed":"hancho","native_schema":1,"models":[]}"#.utf8)
        try unsigned.write(to: cache)
        let runtime = try NativeRuntime(catalogURL: cache)
        let bundled = try NativeRuntime()
        XCTAssertEqual(runtime.initialCatalog.version, bundled.initialCatalog.version)
        XCTAssertEqual(runtime.initialCatalog.models.map(\.id), bundled.initialCatalog.models.map(\.id))
        XCTAssertFalse(runtime.initialCatalog.models.isEmpty)
        XCTAssertNil(runtime.initialCatalog.release)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["catalog.signed"])
        await runtime.shutdown()
        await bundled.shutdown()
    }

    func testNewCatalogRowsSortBySizeAndCannotReplaceOpenedFiles() throws {
        let row: [String: Any] = ["id": "new", "name": "New", "file": "new.gguf", "family": "test",
                                  "size": 20, "memory_gb": 4, "context": 4096]
        func decode(_ models: [[String: Any]]) throws -> [LocalModel] {
            let data = try JSONSerialization.data(withJSONObject: ["models": models])
            return try NativeRuntime.Catalog.models(from: data)
        }
        var small = row
        small["id"] = "small"
        small["file"] = "small.gguf"
        small["size"] = 10
        let models = try decode([row, small])
        XCTAssertEqual(models.map(\.id), ["small", "new"])
        XCTAssertEqual(models.last?.contextTokens, 4096)
        XCTAssertNil(models.last?.modelSpecs?.huggingFaceDownloads)
        XCTAssertThrowsError(try decode([]))
        XCTAssertThrowsError(try decode([row, row]))
        XCTAssertThrowsError(try decode([row, ["id": "incomplete"]]))
        small["id"] = "/private/existing.gguf"
        XCTAssertThrowsError(try decode([row, small]))
    }

    func testComposerPrefersCatalogDisplayNameAndSupportsOlderFeeds() throws {
        let data = Data("""
            {"models":[
              {"id":"new","name":"Example Full (8B-Q4_K-M)","display_name":"Example",
               "file":"new.gguf","family":"Example","size":1,"memory_gb":4,"context":4096},
              {"id":"old","name":"Example Mini 8B (1.5B-UD-IQ3-XXS)",
               "file":"old.gguf","family":"Example","size":2,"memory_gb":4,"context":4096},
              {"id":"other","name":"Example (Preview)","display_name":"  ",
               "file":"other.gguf","family":"Example","size":3,"memory_gb":4,"context":4096}
            ]}
            """.utf8)
        let models = try NativeRuntime.Catalog.models(from: data)
        XCTAssertEqual(models.map(\.displayName), ["Example", "Example Mini 8B", "Example (Preview)"])
        XCTAssertEqual(models.first?.name, "Example Full (8B-Q4_K-M)")
    }

    func testEveryBundledDownloadHasComparableSpecificationsAndAScore() throws {
        let models = try NativeRuntime().initialCatalog.models
        XCTAssertTrue(models.contains(where: \.isArchived))
        var byRepository = [String: LocalModelSpecs.HuggingFaceDownloads]()
        for model in models {
            let comparison = model.comparison
            let total = try XCTUnwrap(model.modelSpecs?.parametersB, model.id)
            let active = try XCTUnwrap(model.modelSpecs?.activeParametersB, model.id)
            XCTAssertGreaterThan(active, 0, model.id)
            XCTAssertLessThanOrEqual(active, total, model.id)
            XCTAssertNotNil(model.quantization, model.id)
            XCTAssertEqual(comparison.quantization?.name, model.quantization, model.id)
            XCTAssertTrue((0...100).contains(comparison.score.points), model.id)
            let repository = try XCTUnwrap(model.repository, model.id)
            let downloads = try XCTUnwrap(model.modelSpecs?.huggingFaceDownloads, model.id)
            if let prior = byRepository.updateValue(downloads, forKey: repository) {
                XCTAssertEqual(prior, downloads, repository)
            }
        }
        XCTAssertGreaterThan(byRepository.count, 1)
        XCTAssertLessThan(byRepository.count, models.count)
    }

    func testConsumerBenchmarksKeepMeasurementsSeparateFromEstimates() throws {
        let models = try NativeRuntime().initialCatalog.models
        let direct = try XCTUnwrap(models.first { $0.id == "qwen3-8b-q4_k_m" })
        let score = direct.comparison.score
        XCTAssertFalse(score.isEstimate)
        XCTAssertEqual(score.benchmark?.source.fileSHA256, try XCTUnwrap(direct.modelSHA256))
        XCTAssertEqual(score.benchmark?.source.measurements.map(\.score), [69.8, 66.1, 73.8])
        XCTAssertEqual(score.points, 69.8)
        let dynamic = try XCTUnwrap(models.first { $0.id == "qwen3.8-27b-ud-q4_k_m" })
        XCTAssertEqual(dynamic.comparison.quantization?.format, "UD-Q4_K")
        XCTAssertEqual(dynamic.comparison.score.points, 93)
        let tuned = try XCTUnwrap(models.first { $0.id == "gguf-2f60415c7d53ee5e" })
        XCTAssertNil(tuned.comparison.score.benchmark)
    }

    func testHardwareResultsStayWithTheCatalogDownloadWhenOpeningAMatchingFilename() throws {
        let root = try directory()
        let workspace = try open(root)
        let model = try XCTUnwrap(workspace.models.first { $0.id == "qwen4-35b-a3b-iq3_xxs" })
        let run = try XCTUnwrap(model.hardwareVerifications?.first)
        let hancho = run.measurements.filter { $0.app == "Hancho" }
        XCTAssertEqual(hancho.map(\.minimumAvailableGiB).min(), 3.43)
        XCTAssertEqual(run.contextTokens, 32_768)
        XCTAssertEqual(model.contextTokens, 1_048_576)
        XCTAssertEqual(model.localEvaluation?.chatChecksPassed, 3)
        let comparison = model.comparison
        XCTAssertEqual(model.family, "Qwen")
        XCTAssertEqual(comparison.version, "4")
        XCTAssertEqual(comparison.parametersB, 35)
        XCTAssertEqual(comparison.activeParametersB, 3)
        XCTAssertEqual(comparison.quantization?.format, "IQ3")
        XCTAssertEqual(comparison.quantization?.variant, "XXS")
        XCTAssertEqual(comparison.score.reference?.model, "Qwen4-35B-A3B")
        let other = try XCTUnwrap(workspace.models.first { $0.id == "qwen4-35b-a3b-iq1_m" })
        XCTAssertEqual(other.comparison.score.reference, comparison.score.reference)
        XCTAssertEqual(other.comparison.quantization?.variant, "M")
        XCTAssertTrue(comparison.score.isEstimate)
        XCTAssertTrue(other.comparison.score.isEstimate)
        let source = try XCTUnwrap(comparison.score.benchmark?.source)
        XCTAssertNil(source.fileSHA256)
        XCTAssertEqual(source.measurements.map(\.tokensPerSecond), [47.9, 55.8])
        XCTAssertTrue(source.measurements.allSatisfy { $0.file != model.file && $0.file != other.file })
        XCTAssertEqual(comparison.score.points, 97.3)
        XCTAssertEqual(other.comparison.score.points, 67.3)
        XCTAssertLessThan(model.residentWeightBytes, model.size)
        XCTAssertNotNil(model.kvCacheEstimate)

        let file = LocalFile(path: root.appending(path: model.file).path, name: model.name,
                             size: model.size, context: model.contextTokens, repository: nil)
        let imported = LocalModel(file: file)
        XCTAssertEqual(imported.displayName, file.name)
        XCTAssertNil(imported.hardwareVerifications)
        XCTAssertNil(imported.localEvaluation)
        XCTAssertEqual(imported.family, model.family)
        XCTAssertEqual(imported.comparison.parametersB, comparison.parametersB)
        XCTAssertEqual(imported.comparison.activeParametersB, comparison.activeParametersB)
        XCTAssertEqual(imported.comparison.quantization, comparison.quantization)
        XCTAssertNil(imported.comparison.score.reference)
        XCTAssertNil(imported.comparison.score.benchmark)
        XCTAssertNil(imported.modelSHA256)
        XCTAssertNil(imported.modelSpecs?.huggingFaceDownloads)
        XCTAssertNil(imported.comparison.score.checks)
        XCTAssertEqual(imported.residentWeightBytes, file.size)
        XCTAssertNil(imported.kvCacheEstimate)
    }

    func testPicksCheckTheReferenceCacheAndAvailableRAMForBundledModels() throws {
        let models = try NativeRuntime().initialCatalog.models
        let large = try XCTUnwrap(models.first { $0.id == "qwopus3.8-27b-flash-q4_k_m" })
        let small = try XCTUnwrap(models.first { $0.id == "qwen4-35b-a3b-iq3_xxs" })
        let candidates = [large, small]
        // Both recommend 32 GB and pass the chat checks. At their reference
        // windows the resident weights and cache need 31.8 and 15.5 GiB.
        func picks(installed: Int, available: UInt64) -> Set<String> {
            let mac = LocalModelHardware(memoryGB: installed, appleSilicon: true,
                                         availableMemoryBytes: available << 30)
            let ranked = mac.recommendations(from: candidates) { $0 }
            return Set(ranked.picks.map(\.id))
        }
        XCTAssertEqual(picks(installed: 64, available: 50), [large.id, small.id])
        XCTAssertEqual(picks(installed: 32, available: 32), [small.id])
        XCTAssertTrue(picks(installed: 32, available: 16).isEmpty)
    }

    func testStaleDownloadActionsCannotStopAnotherModelOrChat() async throws {
        let workspace = try open(directory())
        let operation = Task<Void, Never> {}
        workspace.task = operation
        workspace.stopDownload("first")
        XCTAssertFalse(operation.isCancelled)
        workspace.transferID = "second"
        workspace.stopDownload("first")
        XCTAssertFalse(operation.isCancelled)
        workspace.stopDownload("second")
        XCTAssertTrue(operation.isCancelled)
        await workspace.shutdown()
    }

    func testModelFolderSwitchRefreshesCatalogAndPersistsUntilReset() async throws {
        let root = try directory()
        let custom = root.appending(path: "My Models")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func storage() -> ModelStorage { ModelStorage(defaults: defaults, defaultDirectory: root) }

        let workspace = try Workspace(database: root.appending(path: "chat.sqlite"), modelStorage: storage(),
                                      runtime: NativeRuntime())
        XCTAssertEqual(workspace.modelsDirectory, root)
        let first = try XCTUnwrap(workspace.models.first)
        let second = try XCTUnwrap(workspace.models.last)
        let original = first.url(in: root)
        try Data().write(to: original)
        try Data().write(to: second.url(in: custom))
        let opened = root.appending(path: "opened.gguf")
        try Data().write(to: opened)
        workspace.files = [LocalModel(file: LocalFile(path: opened.path, name: "Opened", size: 0,
                                                      context: 4096, repository: nil))]
        workspace.refreshModels()
        XCTAssertEqual(workspace.installed, [first.id, opened.path])
        workspace.transfers[second.id] = .failed("Previous download failed")
        try workspace.setModelsDirectory(custom)
        XCTAssertEqual(workspace.installed, [second.id, opened.path])
        XCTAssertEqual(workspace.installState(second), .installed)
        XCTAssertEqual(storage().directory.path, custom.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))

        var overridden = ModelStorage(override: root, defaults: defaults)
        XCTAssertEqual(overridden.directory, root)
        XCTAssertThrowsError(try overridden.select(custom))
        XCTAssertEqual(storage().directory.path, custom.path)

        XCTAssertThrowsError(try workspace.setModelsDirectory(original))
        XCTAssertEqual(workspace.modelsDirectory, custom)
        workspace.task = Task {}
        XCTAssertThrowsError(try workspace.setModelsDirectory(root))
        XCTAssertEqual(storage().directory.path, custom.path)
        workspace.endOperation()

        try workspace.setModelsDirectory(root)
        XCTAssertEqual(workspace.installed, [first.id, opened.path])
        XCTAssertEqual(ModelStorage(defaults: defaults).directory.path,
                       FileManager.default.homeDirectoryForCurrentUser.appending(path: "Models").path)
        await workspace.shutdown()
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

    private func waitForOperation(_ workspace: Workspace) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while workspace.busy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(workspace.busy)
        XCTAssertNil(workspace.reply)
        XCTAssertNil(workspace.storageError)
    }

    func testLegacyCacheOverrideIsIgnoredForManualLoadAndChat() async throws {
        let root = try directory()
        let model = root.appending(path: "previous.gguf")
        try TinyModel.write(to: model)
        let database = root.appending(path: "chat.sqlite")
        try ChatDatabase(url: database).recordSelection(model.path)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &connection), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(connection, "UPDATE model_settings SET quantized = 1", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_changes(connection), 1)
        sqlite3_close(connection)

        let workspace = try open(root)
        XCTAssertEqual(workspace.recentIDs, [model.path])
        let chat = workspace.history.chat
        workspace.openFile(model, for: workspace.modelTarget)
        try await waitForOperation(workspace)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        XCTAssertEqual(workspace.status?.memory?.quantized, false)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        XCTAssertNil(workspace.status)
        workspace.editDraft("Hello", chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK"])
        XCTAssertEqual(workspace.status?.memory?.quantized, false)
        await workspace.shutdown()
    }

    func testModelStatusTracksLoadedBuffersAndReusedPrompt() async throws {
        let root = try directory()
        let model = root.appending(path: "memory.gguf")
        try TinyModel.write(to: model)
        let workspace = try open(root)
        let chat = workspace.history.chat
        workspace.openFile(model, for: workspace.modelTarget)
        try await waitForOperation(workspace)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)

        let standard = try XCTUnwrap(workspace.status?.memory)
        XCTAssertEqual(standard.contextTokens, 1024)
        XCTAssertEqual(standard.allocatedTokens, 1024)
        XCTAssertEqual(standard.batchTokens, 512)
        XCTAssertEqual(standard.microbatchTokens, 512)
        let fit = try XCTUnwrap(standard.fit)
        XCTAssertFalse(fit.pageable)
        XCTAssertEqual(fit.contextTokens, 1024)
        XCTAssertGreaterThan(fit.systemBytes, 0)
        XCTAssertLessThanOrEqual(fit.systemBytes, fit.systemLimitBytes)
        XCTAssertLessThanOrEqual(fit.metalBytes, fit.metalLimitBytes)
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
        let timing = try XCTUnwrap(workspace.lastTiming)
        let firstText = try XCTUnwrap(timing.firstText)
        XCTAssertGreaterThan(timing.elapsed, 0)
        XCTAssertGreaterThanOrEqual(firstText, 0)
        XCTAssertLessThanOrEqual(firstText, timing.elapsed)
        workspace.editDraft("What else?", chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        let second = try XCTUnwrap(workspace.status?.lastUsage)
        XCTAssertGreaterThan(second.inputTokens, first.inputTokens)
        XCTAssertEqual(second.cachedInputTokens, first.inputTokens + first.outputTokens)
        workspace.editDraft("And again?", chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        let third = try XCTUnwrap(workspace.status?.lastUsage)
        XCTAssertGreaterThan(third.cachedInputTokens, 0)
        XCTAssertLessThanOrEqual(third.cachedInputTokens, second.inputTokens)
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK", "Again", "Again"])

        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        XCTAssertNil(workspace.status)
        XCTAssertNil(workspace.lastTiming)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        // The live budgets are measured again on a fresh load.
        let reloaded = try XCTUnwrap(workspace.status?.memory)
        XCTAssertEqual(reloaded.bufferBytes, standard.bufferBytes)
        XCTAssertEqual(reloaded.contextTokens, standard.contextTokens)
        XCTAssertEqual(reloaded.quantized, standard.quantized)
        XCTAssertNil(workspace.status?.lastUsage)
        await workspace.shutdown()
    }

    func testAutomaticCacheSelectionOnlyRecordsTheMeasuredFit() async throws {
        let root = try directory()
        let workspace = try open(root)
        let id = try XCTUnwrap(workspace.models.first?.id)
        // Simulate a tight fit without pressuring the test host.
        let event = try JSONDecoder().decode(ModelEvent.self, from: Data("""
            {"type":"loaded","modelMemory":{"weightBytes":10,"contextBytes":2,"computeBytes":3,
            "mappedBytes":0,"contextTokens":16384,"quantized":true}}
            """.utf8))
        workspace.observeLoad(event, model: id)
        XCTAssertEqual(workspace.status?.memory?.quantized, true)
        await workspace.shutdown()

        let reopened = try open(root)
        XCTAssertEqual(reopened.contextFits[id]?.quantized, 16_384)
        XCTAssertNil(reopened.contextFits[id]?.standard)
        await reopened.shutdown()
    }

    func testLongPromptRefitsOnceBeforeStreamingAndKeepsTheLargerWindowWarm() async throws {
        let root = try directory()
        let model = root.appending(path: "long.gguf")
        try TinyModel.write(to: model, contextLength: 65_536)
        let runtime = try NativeRuntime()
        var request = ModelRequest(operation: .chat, directory: root.path, model: model.path,
                                   messages: [Message(role: .user, content: String(repeating: "z", count: 31_000))])
        var windows: [UInt32] = []
        var output = ""
        try await runtime.run(request) { event in
            if event.type == .loaded { windows.append(try XCTUnwrap(event.modelMemory?.contextTokens)) }
            if event.type == .delta { output += try XCTUnwrap(event.text) }
        }
        XCTAssertEqual(windows, [32_768, 65_536])
        XCTAssertEqual(output, "OK")
        request.messages?.append(Message(role: .assistant, content: output))
        request.messages?.append(Message(role: .user, content: "More?"))
        var cached: UInt64?
        try await runtime.run(request) { event in
            XCTAssertNotEqual(event.type, .loading)
            if event.type == .complete { cached = event.usage?.cachedInputTokens }
        }
        XCTAssertGreaterThan(try XCTUnwrap(cached), 31_000)
        await runtime.shutdown()
    }

    func testMidChatExpansionReusesOnlyTheSameModelAndExactPrefix() async throws {
        enum Scenario: CaseIterable { case unchanged, edited, replaced }
        for scenario in Scenario.allCases {
            let root = try directory()
            let model = root.appending(path: "grow.gguf")
            try TinyModel.write(to: model, contextLength: 65_536)
            let runtime = try NativeRuntime()
            var request = ModelRequest(operation: .chat, directory: root.path, model: model.path,
                                       messages: [Message(role: .user, content: "Hello")])
            var previous: UInt64 = 0
            try await runtime.run(request) { event in
                if event.type == .complete {
                    XCTAssertEqual(event.text, "OK")
                    let usage = try XCTUnwrap(event.usage)
                    previous = usage.inputTokens + usage.outputTokens
                }
            }
            XCTAssertGreaterThan(previous, 0)
            if scenario == .edited {
                request.messages = [Message(role: .user, content: "A different question")]
            } else if scenario == .replaced {
                // Even identical bytes under a new file identity require a fresh load.
                try Data(contentsOf: model).write(to: model, options: .atomic)
            }
            request.messages?.append(Message(role: .assistant, content: "OK"))
            request.messages?.append(Message(role: .user, content: String(repeating: "z", count: 31_000)))
            var windows: [UInt32] = []
            var cached: UInt64?
            var output = ""
            try await runtime.run(request) { event in
                if event.type == .loaded {
                    let memory = try XCTUnwrap(event.modelMemory)
                    windows.append(memory.contextTokens)
                    XCTAssertFalse(memory.quantized)
                    if memory.contextTokens == 65_536 {
                        let fit = try XCTUnwrap(memory.fit)
                        XCTAssertEqual(fit.transferBytes > 0, scenario == .unchanged)
                        XCTAssertEqual(memory.microbatchTokens, scenario == .unchanged ? 128 : 512)
                    }
                }
                if event.type == .delta { output += try XCTUnwrap(event.text) }
                if event.type == .complete { cached = event.usage?.cachedInputTokens }
            }
            XCTAssertEqual(windows, [32_768, 65_536], "\(scenario)")
            XCTAssertEqual(output, "Again", "\(scenario)")
            let shouldReuse = scenario == .unchanged
            XCTAssertEqual(cached, shouldReuse ? previous : 0, "\(scenario)")
            await runtime.shutdown()
        }
    }

    func testCriticalOrUnknownPressureBlocksManualLoadAndChatBeforeStarting() async throws {
        let levels: [DispatchSource.MemoryPressureEvent?] = [.critical, .init(rawValue: 0), nil]
        for level in levels {
            let root = try directory()
            let model = root.appending(path: "paused.gguf")
            try TinyModel.write(to: model)
            let workspace = try open(root, pressure: level)
            let reason = level == nil ? "Hancho couldn’t check memory pressure on this Mac. Try again." : Workspace.memoryMessage
            let chat = workspace.history.chat
            workspace.openFile(model, for: workspace.modelTarget)
            try await waitForOperation(workspace)
            workspace.toggle(model.path)
            XCTAssertFalse(workspace.busy)
            XCTAssertEqual(workspace.storageError, reason)
            XCTAssertEqual(workspace.memoryAttempt?.operation, "Load")
            XCTAssertEqual(workspace.memoryAttempt?.peakPressure, level)
            workspace.storageError = nil
            workspace.editDraft("Hold this question", chat: chat.id)
            workspace.send()
            XCTAssertFalse(workspace.busy)
            XCTAssertNil(workspace.status)
            XCTAssertEqual(workspace.currentError, reason)
            XCTAssertEqual(workspace.memoryAttempt?.operation, "Send")
            XCTAssertEqual(workspace.memoryAttempt?.peakPressure, level)
            XCTAssertNil(workspace.memoryAttempt?.failure?.shortfallBytes)
            XCTAssertEqual(workspace.history.draft, "Hold this question")
            XCTAssertTrue(workspace.history.turns.isEmpty)
            await workspace.shutdown()
        }
    }

    func testWarningAllowsManualLoadAndWarmChat() async throws {
        let root = try directory()
        let model = root.appending(path: "warning.gguf")
        try TinyModel.write(to: model)
        let workspace = try open(root, pressure: .warning)
        let chat = workspace.history.chat
        workspace.openFile(model, for: workspace.modelTarget)
        try await waitForOperation(workspace)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        XCTAssertNotNil(workspace.status?.memory)
        workspace.editDraft("Hello", chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK"])
        XCTAssertEqual(workspace.memoryAttempt?.peakPressure, .warning)
        XCTAssertEqual(workspace.memoryAttempt?.outcome, "Completed")
        XCTAssertNil(workspace.currentError)
        await workspace.shutdown()
    }

    func testCriticalPressureReleasesIdleAndActiveModelsWithoutLosingDrafts() async throws {
        let root = try directory()
        let model = root.appending(path: "pressure.gguf")
        try TinyModel.write(to: model)
        let workspace = try open(root)
        let chat = workspace.history.chat
        workspace.openFile(model, for: workspace.modelTarget)
        try await waitForOperation(workspace)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        XCTAssertNotNil(workspace.status?.memory)

        workspace.memoryPressureChanged(.critical)
        try await waitForOperation(workspace)
        XCTAssertNil(workspace.status)
        XCTAssertNil(workspace.currentError)
        let draft = "  Please keep this draft.\n"
        workspace.editDraft(draft, chat: chat.id)
        workspace.send()
        XCTAssertNotNil(workspace.reply)
        workspace.memoryPressureChanged(.critical)
        try await waitForOperation(workspace)
        XCTAssertNil(workspace.status)
        XCTAssertEqual(workspace.currentError, Workspace.memoryMessage)
        XCTAssertEqual(workspace.memoryAttempt?.peakPressure, .critical)
        XCTAssertEqual(workspace.memoryAttempt?.outcome, "Interrupted")
        XCTAssertEqual(workspace.history.draft, draft)
        XCTAssertTrue(workspace.history.turns.isEmpty)

        workspace.send()
        workspace.memoryPressureChanged(.warning)
        workspace.memoryPressureChanged(.normal)
        try await waitForOperation(workspace)
        XCTAssertNil(workspace.currentError)
        XCTAssertEqual(workspace.memoryAttempt?.peakPressure, .warning)
        XCTAssertEqual(workspace.memoryAttempt?.outcome, "Completed")
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK"])
        XCTAssertNotNil(workspace.status?.memory)
        await workspace.shutdown()
    }

    func testPromptBeyondTheModelsWindowLeavesTheOriginalDraft() async throws {
        let root = try directory()
        let model = root.appending(path: "small.gguf")
        try TinyModel.write(to: model)
        let workspace = try open(root)
        let chat = workspace.history.chat
        workspace.selectModel(model.path)
        let oversized = String(repeating: "z", count: 1200)
        workspace.editDraft(oversized, chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        XCTAssertEqual(workspace.history.draft, oversized)
        XCTAssertTrue(workspace.history.turns.isEmpty)
        XCTAssertTrue(workspace.currentError?.contains("context") == true)
        await workspace.shutdown()
    }

    func testNewChatWaitsForTheNativeTurnAndRestoreSurvivesRelaunch() async throws {
        let root = try directory()
        let model = root.appending(path: "tiny chat.gguf")
        try TinyModel.write(to: model)
        let workspace = try open(root)
        let original = workspace.history.chat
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
        XCTAssertFalse(workspace.canReplaceChat)
        workspace.newChat()
        workspace.deleteChat(original.id)
        XCTAssertEqual(workspace.history.chat.id, original.id)
        try await waitForOperation(workspace)
        XCTAssertTrue(workspace.canReplaceChat)
        workspace.newChat()
        let next = workspace.history.chat
        XCTAssertNotEqual(next.id, original.id)
        XCTAssertEqual(next.model, model.path)
        XCTAssertEqual(workspace.status?.phase, .loaded)
        XCTAssertEqual(workspace.history.archived.map(\.id), [original.id])
        workspace.editDraft("Independent draft", chat: next.id)
        XCTAssertTrue(workspace.history.turns.isEmpty)
        await workspace.shutdown()

        let reopened = try open(root)
        XCTAssertEqual(reopened.history.chat.id, next.id)
        XCTAssertEqual(reopened.selectedModel?.name, "tiny chat")
        XCTAssertTrue(reopened.installed.contains(model.path))
        XCTAssertEqual(reopened.history.draft, "Independent draft")
        XCTAssertTrue(reopened.restoreChat(original.id))
        XCTAssertEqual(reopened.history.archived.map(\.title), ["Independent draft"])
        XCTAssertEqual(reopened.history.turns.map(\.response), ["OK"])
        reopened.editDraft("What else?", chat: original.id)
        reopened.send()
        XCTAssertFalse(reopened.restoreChat(next.id))
        try await waitForOperation(reopened)
        XCTAssertEqual(reopened.history.turns.map(\.response), ["OK", "Again"], reopened.currentError ?? "")
        XCTAssertTrue(reopened.restoreChat(next.id))
        reopened.send()
        try await waitForOperation(reopened)
        XCTAssertEqual(reopened.history.turns.map(\.response), ["OK"], "The resident model must not carry history between chats.")
        reopened.deleteChat(next.id)
        XCTAssertTrue(reopened.history.turns.isEmpty)
        XCTAssertEqual(reopened.history.archived.map(\.id), [original.id])
        XCTAssertFalse(reopened.restoreChat(next.id))
        await reopened.shutdown()
    }

    func testFailedLoadsAndCancellationPreserveTheRightDraft() async throws {
        let root = try directory()
        let workspace = try open(root)
        let chat = workspace.history.chat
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
        let workspace = try Workspace(database: root.appending(path: "state.sqlite"), modelStorage: .init(override: root), runtime: runtime)
        let model = try XCTUnwrap(workspace.models.first)
        let path = root.appending(path: model.file)
        try TinyModel.write(to: path)
        workspace.refreshModels()
        workspace.selectModel(model.id)
        for invalid in ["http://127.0.0.1:11434", "ollama", "openai", "bosun", "/tmp/model.bin"] {
            workspace.selectModel(invalid)
            XCTAssertEqual(workspace.history.chat.model, model.id)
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

    func testSingleChatSkipsBlanksAndGuardsStaleActions() async throws {
        let workspace = try open(directory())
        XCTAssertTrue(workspace.history.archived.isEmpty)
        XCTAssertEqual(workspace.history.retentionDays, 30)
        workspace.newChat()
        XCTAssertTrue(workspace.history.archived.isEmpty)
        let first = workspace.history.chat
        workspace.editDraft("  Field\nnotes", chat: first.id)
        workspace.newChat()
        let second = workspace.history.chat
        XCTAssertEqual(workspace.history.archived.map(\.title), ["Field notes"])
        workspace.editDraft("Late edit", chat: first.id)
        workspace.deleteChat(first.id)
        workspace.deleteArchivedChat(second.id)
        XCTAssertEqual(workspace.history.chat.id, second.id)
        XCTAssertEqual(workspace.history.draft, "")
        XCTAssertTrue(workspace.restoreChat(first.id))
        XCTAssertEqual(workspace.history.draft, "  Field\nnotes")
        XCTAssertTrue(workspace.history.archived.isEmpty)
        workspace.renameChat(first.id, title: "Trip")
        workspace.newChat()
        XCTAssertEqual(workspace.history.archived.map(\.title), ["Trip"])
        workspace.deleteArchivedChat(first.id)
        XCTAssertFalse(workspace.restoreChat(first.id))
        XCTAssertTrue(workspace.history.archived.isEmpty)
        await workspace.shutdown()
    }

    func testArchivedChatsKeepTheirModelAndReasoningLevel() async throws {
        let root = try directory()
        let workspace = try open(root)
        let first = workspace.history.chat
        let model = try XCTUnwrap(workspace.models.first { $0.guidance.efforts.count > 1 })
        let effort = try XCTUnwrap(model.guidance.efforts.first { $0 != model.guidance.defaultEffort })
        try TinyModel.write(to: model.url(in: root))
        workspace.refreshModels()
        let target = workspace.modelTarget
        workspace.use(model, for: target)
        workspace.setEffort(effort)
        workspace.editDraft("Unfinished", chat: first.id)
        workspace.newChat()
        let second = workspace.history.chat
        XCTAssertEqual(second.model, model.id)
        XCTAssertEqual(second.effort, effort)
        let other = root.appending(path: "Other.gguf").path
        workspace.selectModel(other)
        workspace.use(model, for: target)
        XCTAssertEqual(workspace.history.chat.model, other)
        workspace.editDraft("Second draft", chat: second.id)
        await workspace.shutdown()

        let reopened = try open(root)
        XCTAssertEqual(reopened.history.chat.id, second.id)
        XCTAssertTrue(reopened.restoreChat(first.id))
        XCTAssertEqual(reopened.history.draft, "Unfinished")
        XCTAssertEqual(reopened.history.chat.model, model.id)
        XCTAssertEqual(reopened.effort, effort)
        XCTAssertEqual(reopened.history.archived.map(\.id), [second.id])
        XCTAssertTrue(reopened.restoreChat(second.id))
        XCTAssertEqual(reopened.history.draft, "Second draft")
        XCTAssertEqual(reopened.history.chat.model, other)
        await reopened.shutdown()
    }

    func testArchiveAgeUsesTimeOfArchivingAndCascadesOnlyExpiredTurns() async throws {
        let root = try directory()
        let url = root.appending(path: "chat.sqlite")
        let db = try ChatDatabase(url: url)
        let day: TimeInterval = 86_400
        let now = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970))
        let first = try db.history().chat.id
        try db.begin("Old question", chat: first)
        let second = try db.replaceChat(first, now: now.addingTimeInterval(-31 * day)).chat.id
        try db.saveDraft("Keep", chat: second)
        let active = try db.replaceChat(second, now: now.addingTimeInterval(-12 * day)).chat.id
        try db.saveDraft("Active", chat: active)
        try db.begin("Current question", chat: active)
        try db.saveDraft("Current draft", chat: active)

        let workspace = try open(root)
        XCTAssertEqual(workspace.history.archived.map(\.id), [second], "Opening the app prunes expired chats.")
        XCTAssertFalse(workspace.restoreChat(first))
        workspace.pruneArchive(now: now, retentionDays: 12)
        XCTAssertEqual(workspace.history.archived.map(\.id), [second], "Keep chats at the exact cutoff.")
        workspace.pruneArchive(now: now.addingTimeInterval(1))
        XCTAssertTrue(workspace.history.archived.isEmpty)
        workspace.pruneArchive(now: now.addingTimeInterval(400 * day))
        XCTAssertEqual(workspace.history.chat.id, active)
        XCTAssertEqual(workspace.history.turns.map(\.prompt), ["Current question"])
        XCTAssertEqual(workspace.history.draft, "Current draft")
        await workspace.shutdown()
        XCTAssertEqual(try ChatDatabase(url: url).history().retentionDays, 12)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT chat FROM turns", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int64(statement, 0), active)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

    func testFailedRestoreRollsBackAndRearchiveStartsANewRetentionPeriod() throws {
        let db = try ChatDatabase(url: directory().appending(path: "chats.sqlite"))
        let initial = try db.history().chat.id
        try db.saveDraft("Draft", chat: initial)
        let then = Date(timeIntervalSince1970: 1_700_000_000)
        let second = try db.replaceChat(initial, now: then).chat.id
        try db.saveDraft("Other", chat: second)
        XCTAssertThrowsError(try db.replaceChat(second, restoring: -1))
        XCTAssertEqual(try db.history().draft, "Other")
        XCTAssertEqual(try db.history().archived.map(\.id), [initial])
        let later = then.addingTimeInterval(20 * 86_400)
        _ = try db.replaceChat(second, restoring: initial, now: later)
        let history = try db.replaceChat(initial, restoring: second, now: later)
        XCTAssertEqual(history.archived.first?.archivedAt, later)
        XCTAssertThrowsError(try db.change { try db.pruneArchive(now: later, retentionDays: 0) })
        XCTAssertEqual(try db.history().retentionDays, 30)
        let pruned = try db.change { try db.pruneArchive(now: later.addingTimeInterval(10 * 86_400), retentionDays: 7) }
        XCTAssertTrue(pruned.archived.isEmpty)
        XCTAssertEqual(pruned.draft, "Other")
    }

    func testUpgradeKeepsSelectedChatAndGivesAllOlderChatsAFullRetentionPeriod() async throws {
        let root = try directory()
        let path = root.appending(path: "chat.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &connection), SQLITE_OK)
        let result = sqlite3_exec(connection, """
            CREATE TABLE projects(id INTEGER PRIMARY KEY, name TEXT, selected INTEGER, current_chat INTEGER, model TEXT);
            CREATE TABLE chats(id INTEGER PRIMARY KEY, project INTEGER, title TEXT, draft TEXT, model TEXT,
                               archived INTEGER, updated_at INTEGER, effort TEXT);
            CREATE TABLE turns(id INTEGER PRIMARY KEY, chat INTEGER REFERENCES chats ON DELETE CASCADE,
                               prompt TEXT, response TEXT, outcome TEXT, error TEXT);
            CREATE TABLE local_files(path TEXT, name TEXT, size INTEGER, context INTEGER, repository TEXT);
            CREATE TABLE model_settings(id TEXT, quantized INTEGER, standard_fit INTEGER, quantized_fit INTEGER, last_used INTEGER);
            INSERT INTO projects VALUES (1, 'Other', 0, 1, NULL), (2, 'Selected', 1, 3, NULL);
            INSERT INTO chats VALUES (1, 1, NULL, 'From another project', NULL, 0, 1000, NULL),
                                     (2, 2, 'Previously archived', '', 'older', 1, 500, NULL),
                                     (3, 2, 'Current', 'Keep typing', 'selected', 0, 900, NULL);
            INSERT INTO turns VALUES (1, 2, 'Hello', 'OK', 'complete', NULL);
            PRAGMA user_version = 2;
            """, nil, nil, nil)
        sqlite3_close(connection)
        XCTAssertEqual(result, SQLITE_OK)
        let start = Date.now.addingTimeInterval(-1)
        let workspace = try open(root)
        XCTAssertEqual(workspace.history.chat.id, 3)
        XCTAssertEqual(workspace.history.chat.model, "selected")
        XCTAssertEqual(workspace.history.draft, "Keep typing")
        XCTAssertEqual(workspace.history.archived.map(\.title), ["From another project", "Previously archived"])
        XCTAssertTrue(workspace.history.archived.allSatisfy { $0.archivedAt >= start })
        XCTAssertTrue(workspace.restoreChat(2))
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK"])
        XCTAssertTrue(workspace.restoreChat(1))
        XCTAssertEqual(workspace.history.draft, "From another project")
        await workspace.shutdown()
    }

    func testAmbiguousPreviousDebugProfilesStaySeparate() throws {
        let root = try directory()
        let old = root.appending(path: "Hondo")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        for suffix in ["12345678", "87654321"] {
            let database = try ChatDatabase(url: old.appending(path: "dev.fritz.Hondo.debug.\(suffix).sqlite"))
            try database.saveDraft(suffix, chat: database.history().chat.id)
        }
        let target = try PreviousChats.database(in: root, bundleID: "dev.fritz.Hancho.debug.99999999")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(try ChatDatabase(url: target).history().draft.isEmpty)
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
        let workspace = try Workspace(database: target, modelStorage: .init(override: root), runtime: NativeRuntime())
        XCTAssertEqual(workspace.history.chat.id, 9)
        XCTAssertEqual(workspace.history.chat.title, "Earlier chat")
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
