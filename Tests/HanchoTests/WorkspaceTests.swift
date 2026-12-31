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
        // A local database with the correct catalog header still needs a signature.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(cache.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA application_id=1296253268; PRAGMA user_version=2;",
                                    nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let unsigned = try Data(contentsOf: cache)
        try (Data(count: 64) + unsigned).write(to: cache)
        let runtime = try NativeRuntime(catalogURL: cache)
        let bundled = try NativeRuntime()
        XCTAssertEqual(runtime.initialCatalog.version, bundled.initialCatalog.version)
        XCTAssertEqual(runtime.initialCatalog.models.map(\.id), bundled.initialCatalog.models.map(\.id))
        XCTAssertFalse(runtime.initialCatalog.models.isEmpty)
        XCTAssertEqual(runtime.initialCatalog.checkpoints.map(\.id), bundled.initialCatalog.checkpoints.map(\.id))
        XCTAssertNil(runtime.initialCatalog.release)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["catalog.signed"])
        await runtime.shutdown()
        await bundled.shutdown()
    }

    func testCatalogCanReplaceDirectoryDownloadsAndRejectConflictingIDs() throws {
        let baseline = try NativeRuntime().initialCatalog
        func decode(_ id: String, format: String) throws -> [LocalModel] {
            let row: [String: Any] = ["id": id, "name": "New", "file": id, "family": "test",
                                      "size": 20, "memory_gb": 4, "context": 4096, "format": format]
            let data = try JSONSerialization.data(withJSONObject: ["checkpoints": [row]])
            return try NativeRuntime.Catalog.checkpoints(from: data, alongside: baseline.models)
        }
        for format in [ModelFormat.mlx, .safetensors] {
            let pins = try decode("new-download", format: format.rawValue)
            XCTAssertEqual(pins.map(\.id), ["new-download"])
            XCTAssertEqual(pins.first?.format, format)
        }
        XCTAssertThrowsError(try decode(baseline.models[0].id, format: "MLX"))
        XCTAssertThrowsError(try decode("invalid", format: "GGUF"))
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

    func testSplitCatalogDownloadNeedsBothCompleteFiles() throws {
        let root = try directory()
        let data = Data("""
            {"models":[], "split_models":[
              {"id":"pair","name":"Example","file":"first.gguf","family":"Example",
               "size":5,"memory_gb":4,"context":4096,
               "shards":[{"file":"first.gguf","size":2},{"file":"second.gguf","size":3}]}
            ]}
            """.utf8)
        let model = try XCTUnwrap(NativeRuntime.Catalog.models(from: data).first)
        try Data(count: 2).write(to: model.url(in: root))
        XCTAssertFalse(model.isInstalled(in: root))
        let companion = root.appending(path: "second.gguf")
        try Data(count: 1).write(to: companion)
        XCTAssertFalse(model.isInstalled(in: root))
        try Data(count: 3).write(to: companion)
        XCTAssertTrue(model.isInstalled(in: root))
    }

    func testQwen4BuildsKeepTheLookupTableOutOfResidentMemory() throws {
        let models = try NativeRuntime().initialCatalog.models
        let builds = models.filter { $0.repository == "unsloth/Qwen4-35B-A3B-GGUF" }
        let examples: [(String, Int, UInt64)] = [
            ("UD-IQ3_XXS", 24, 28_822_122_784),
            ("UD-IQ4_XS", 32, 32_036_540_704),
            ("UD-Q4_K_XL", 48, 36_616_810_784),
        ]
        for (quant, ram, size) in examples {
            let model = try XCTUnwrap(builds.first { $0.quantization == quant })
            XCTAssertEqual(model.displayName, "Qwen 4 35B")
            XCTAssertEqual(model.memoryGB, ram)
            XCTAssertEqual(model.size, size)
            XCTAssertEqual(model.residentWeightBytes, size - 11_520_258_048)
            XCTAssertNil(model.localEvaluation)
            if quant == "UD-Q4_K_XL" {
                XCTAssertNil(model.hardwareVerifications)
            } else {
                XCTAssertTrue(try XCTUnwrap(model.hardwareVerifications).contains { $0.chip == "Apple M2 Pro" })
            }
            XCTAssertEqual(model.comparison.score?.configuration, "Qwen4 35B A3B (Xhigh)")
            XCTAssertEqual(model.comparison.score?.points, 24)
        }
    }

    func testQwen4IQ1MRequestsDirectAnswersUnlessTheUserChoosesThinking() async throws {
        let root = try directory()
        let workspace = try open(root)
        let iq1 = try XCTUnwrap(workspace.models.first { $0.id == "qwen4-35b-a3b-iq1_m" })
        let iq3 = try XCTUnwrap(workspace.models.first { $0.id == "qwen4-35b-a3b-iq3_xxs" })
        try TinyModel.write(to: iq1.url(in: root))
        try TinyModel.write(to: iq3.url(in: root))
        workspace.refreshModels()
        workspace.selectModel(iq1.id)
        XCTAssertEqual(workspace.effort, .none)
        XCTAssertEqual(workspace.requestEffort, ChatReasoningEffort.none)
        workspace.setEffort(.high)
        XCTAssertEqual(workspace.requestEffort, .high)
        workspace.selectModel(iq3.id)
        XCTAssertEqual(workspace.requestEffort, .high)
        workspace.selectModel(iq1.url(in: root).path)
        XCTAssertNil(workspace.requestEffort)
        await workspace.shutdown()
    }

    func testEstimatedSpeedUsesChipAndActiveResidentWeights() throws {
        let models = try NativeRuntime().initialCatalog.models
        let baseline = try XCTUnwrap(models.first { $0.id == "qwen4-35b-a3b-iq3_xxs" })
        let small = try XCTUnwrap(models.first { $0.id == "qwen4-35b-a3b-ud-iq3_xxs" })
        let large = try XCTUnwrap(models.first { $0.id == "qwen4-35b-a3b-ud-q4_k_xl" })
        let pro = LocalModelHardware(memoryGB: 32, appleSilicon: true, chip: "Apple M2 Pro")
        let newer = LocalModelHardware(memoryGB: 48, appleSilicon: true, chip: "Apple M4 Pro")
        let reference = try XCTUnwrap(GenerationSpeed(baseline, on: pro))
        XCTAssertTrue(reference.tokensPerSecond.contains(26))
        XCTAssertTrue(reference.summary.contains("tokens/s on Apple M2 Pro"))
        let speed = try XCTUnwrap(GenerationSpeed(small, on: newer))
        let slower = try XCTUnwrap(GenerationSpeed(small, on: pro))
        let heavier = try XCTUnwrap(GenerationSpeed(large, on: newer))
        XCTAssertGreaterThan(speed.tokensPerSecond.lowerBound, slower.tokensPerSecond.lowerBound)
        XCTAssertGreaterThan(speed.tokensPerSecond.lowerBound, heavier.tokensPerSecond.lowerBound)
        // The download exceeds 24 GiB. Only the resident weights need to fit.
        let compact = LocalModelHardware(memoryGB: 24, appleSilicon: true, chip: "Apple M4 Pro")
        XCTAssertEqual(GenerationSpeed(small, on: compact)?.tokensPerSecond, speed.tokensPerSecond)
        XCTAssertNil(GenerationSpeed(large, on: compact))
        let dense = try XCTUnwrap(models.first { $0.id == "qwen3-8b-q4_k_m" })
        XCTAssertTrue(try XCTUnwrap(GenerationSpeed(dense, on: newer)).tokensPerSecond.contains(35))
    }

    func testEstimatedSpeedNeedsKnownHardwareAndCatalogSpecs() throws {
        let model = try XCTUnwrap(NativeRuntime().initialCatalog.models.first { $0.id == "qwen3-8b-q4_k_m" })
        XCTAssertNil(GenerationSpeed(model, on: .init(memoryGB: 32, appleSilicon: true, chip: "Apple M10")))
        XCTAssertNil(GenerationSpeed(model, on: .init(memoryGB: 32, appleSilicon: true, metalAvailable: false, chip: "Apple M2")))
        XCTAssertNil(GenerationSpeed(model, on: .init(memoryGB: 32, appleSilicon: false, chip: "Apple M2")))
        let file = LocalFile(path: "/" + model.file, name: model.name, size: model.size,
                             context: model.contextTokens, repository: nil)
        XCTAssertNil(GenerationSpeed(LocalModel(file: file), on: .init(memoryGB: 32, appleSilicon: true, chip: "Apple M2")))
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

    func testVariantGroupsAgreeOnBaseScoreAndAttribution() throws {
        let models = try NativeRuntime().initialCatalog.models
        let examples: [(String, String, String, Double)] = [
            ("unsloth/Inkling-2-Mini-GGUF", "UD-IQ2_XXS", "UD-IQ4_XS", 19),
            ("unsloth/Muse-Glimmer-1.5-30B-GGUF", "UD-IQ2_M", "UD-Q5_K_M", 31),
        ]
        for (repository, lighter, heavier, score) in examples {
            let variants = models.filter { $0.repository == repository }
            let small = try XCTUnwrap(variants.first { $0.quantization == lighter })
            let large = try XCTUnwrap(variants.first { $0.quantization == heavier })
            XCTAssertLessThan(small.size, large.size)
            XCTAssertNotEqual(small.modelSHA256, large.modelSHA256)
            XCTAssertEqual(small.comparison.score?.points, score)
            XCTAssertEqual(large.comparison.score, small.comparison.score)
        }
    }

    func testBundledDownloadsUseOnlyPublishedCatalogScores() throws {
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
            XCTAssertEqual(comparison.score, model.modelSpecs?.catalogScore, model.id)
            let repository = try XCTUnwrap(model.repository, model.id)
            let downloads = try XCTUnwrap(model.modelSpecs?.huggingFaceDownloads, model.id)
            if let prior = byRepository.updateValue(downloads, forKey: repository) {
                XCTAssertEqual(prior, downloads, repository)
            }
        }
        XCTAssertGreaterThan(byRepository.count, 1)
        XCTAssertLessThan(byRepository.count, models.count)
    }

    func testConsumerThroughputStaysAvailableWithoutAPublishedScore() throws {
        let models = try NativeRuntime().initialCatalog.models
        let direct = try XCTUnwrap(models.first { $0.id == "qwen3-8b-q4_k_m" })
        let throughput = try XCTUnwrap(direct.comparison.throughput)
        XCTAssertEqual(throughput.fileSHA256, try XCTUnwrap(direct.modelSHA256))
        XCTAssertEqual(throughput.measurements.count, 3)
        XCTAssertNil(direct.comparison.score)
        let dynamic = try XCTUnwrap(models.first { $0.id == "qwen3.8-27b-ud-q4_k_m" })
        XCTAssertEqual(dynamic.comparison.quantization?.format, "UD-Q4_K")
        XCTAssertEqual(dynamic.comparison.throughput?.measurements.first?.tokensPerSecond, 14.9)
        XCTAssertNil(dynamic.comparison.score)
        let tuned = try XCTUnwrap(models.first { $0.id == "gguf-2f60415c7d53ee5e" })
        XCTAssertNil(tuned.comparison.throughput)
        XCTAssertNil(tuned.comparison.score)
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
        XCTAssertEqual(comparison.score?.source, "Artificial Analysis Intelligence Index")
        let other = try XCTUnwrap(workspace.models.first { $0.id == "qwen4-35b-a3b-iq1_m" })
        XCTAssertEqual(other.comparison.score, comparison.score)
        XCTAssertEqual(other.comparison.quantization?.variant, "M")
        let source = try XCTUnwrap(comparison.throughput)
        XCTAssertNil(source.fileSHA256)
        XCTAssertEqual(source.measurements.map(\.tokensPerSecond), [47.9, 55.8])
        XCTAssertTrue(source.measurements.allSatisfy { $0.file != model.file && $0.file != other.file })
        XCTAssertEqual(comparison.score?.points, 24)
        XCTAssertEqual(other.comparison.score?.points, 24)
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
        XCTAssertNil(imported.comparison.score)
        XCTAssertNil(imported.comparison.throughput)
        XCTAssertNil(imported.modelSHA256)
        XCTAssertNil(imported.modelSpecs?.huggingFaceDownloads)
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
        // Each folder gets one placeholder for a single-file download.
        let first = try XCTUnwrap(workspace.models.first { $0.id == "qwen4-35b-a3b-iq1_m" })
        let second = try XCTUnwrap(workspace.models.first { $0.id == "qwen4-35b-a3b-iq3_xxs" })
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

    func testInstalledPickerUsesFullSelectionHistoryThenScore() throws {
        let root = try directory()
        let workspace = try open(root)
        let models = workspace.pickerModels
        let scored = models.compactMap { model in
            model.modelSpecs?.catalogScore.map { (id: model.id, points: $0.points) }
        }
        let high = try XCTUnwrap(scored.max { $0.points < $1.points })
        let low = try XCTUnwrap(scored.min { $0.points < $1.points })
        XCTAssertGreaterThan(high.points, low.points)
        let unscored = try XCTUnwrap(models.first { $0.modelSpecs?.catalogScore == nil })
        workspace.installed = [low.id, unscored.id, high.id]
        func installedIDs() -> [String] {
            workspace.pickerModels.prefix(3).map(\.id)
        }
        XCTAssertEqual(installedIDs(), [high.id, low.id, unscored.id])

        workspace.selectModel(unscored.id)
        // A selection outside the short Recent list still outranks unused downloads.
        for i in 0..<6 { try workspace.db.recordSelection("removed-\(i)") }
        workspace.selectModel(low.id)
        XCTAssertEqual(installedIDs(), [low.id, unscored.id, high.id])
        workspace.selectModel(unscored.id)
        XCTAssertEqual(installedIDs(), [unscored.id, low.id, high.id])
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

    // TinyModel supports both standard and Q8 caches. A busy host can require
    // the bounded pageable retry even though the fixture itself is small.
    @discardableResult
    private func assertTinyFit(_ memory: LocalModelMemory, target: UInt32 = 1024,
                               minimum: UInt32 = 1024, transferFrom previous: LocalModelFit? = nil) throws -> LocalModelFit {
        let fit = try XCTUnwrap(memory.fit)
        XCTAssertEqual(fit.minimumContextTokens, minimum)
        XCTAssertEqual(fit.targetContextTokens, target)
        XCTAssertGreaterThanOrEqual(fit.contextTokens, minimum)
        XCTAssertLessThanOrEqual(fit.contextTokens, target)
        XCTAssertTrue(fit.contextTokens == minimum || fit.contextTokens.isMultiple(of: 256))
        let allocated = (fit.contextTokens + 255) / 256 * 256
        XCTAssertEqual(memory.allocatedTokens, allocated)
        XCTAssertEqual(memory.contextTokens, fit.pageable ? min(allocated, target) : fit.contextTokens)
        XCTAssertEqual(memory.batchTokens, 512)
        XCTAssertEqual(memory.microbatchTokens, fit.microbatchTokens)
        XCTAssertEqual(fit.transferBytes > 0, previous != nil)
        XCTAssertEqual(memory.quantized, fit.quantized)
        XCTAssertGreaterThan(fit.systemBytes, 0)
        XCTAssertLessThanOrEqual(fit.systemBytes, fit.systemLimitBytes)
        XCTAssertLessThanOrEqual(fit.metalBytes, fit.metalLimitBytes)
        if !fit.pageable || minimum == target { XCTAssertEqual(fit.checkedAfterLoad, false) }
        if let previous {
            XCTAssertFalse(fit.pageable)
            XCTAssertLessThanOrEqual(fit.transferBytes, 768 << 20)
            XCTAssertEqual(fit.contextTokens, target)
            XCTAssertEqual(fit.microbatchTokens, 128)
            XCTAssertEqual(fit.quantized, previous.quantized)
        } else if fit.pageable {
            if fit.contextTokens > minimum { XCTAssertEqual(fit.checkedAfterLoad, true) }
            XCTAssertEqual(fit.microbatchTokens, 128)
            XCTAssertTrue(fit.quantized)
        } else {
            // Adaptive fitting tries 512 then 128, with Q8 and shorter
            // whole blocks available when the full allocation cannot fit.
            XCTAssertTrue([128, 512].contains(fit.microbatchTokens))
            // Conservatively scale this one-layer fixture's measured buffers
            // to the full window, F16 cache and preferred physical batch.
            let blocks = UInt64((target + allocated - 1) / max(allocated, 1))
            let cache = memory.contextBytes * (fit.quantized ? 2 : 1)
            let compute = memory.computeBytes * (fit.microbatchTokens == 128 ? 4 : 1)
            let full = memory.weightBytes + (cache + compute) * blocks
            if min(fit.systemLimitBytes, fit.metalLimitBytes) >= full {
                XCTAssertEqual(fit.contextTokens, target)
                XCTAssertEqual(fit.microbatchTokens, 512)
                XCTAssertFalse(fit.quantized)
            }
        }
        return fit
    }

    func testCheckpointCatalogKeepsDownloadsOutOfChatUntilInstalled() throws {
        let root = try directory()
        let workspace = try open(root)
        let ids = workspace.models.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(workspace.pickerModels.allSatisfy { $0.format == .gguf })
        for format in [ModelFormat.mlx, .safetensors] {
            let models = workspace.catalogModels(for: format)
            let model = try XCTUnwrap(models.first)
            XCTAssertTrue(models.allSatisfy { $0.format == format && !$0.isFile && $0.repository != nil })
            XCTAssertEqual(workspace.installState(model), .available)
            let folder = model.url(in: root)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appending(path: "model.safetensors"))
            workspace.refreshModels()
            XCTAssertFalse(workspace.installed.contains(model.id))
            workspace.installed.insert(model.id)
            XCTAssertTrue(workspace.pickerModels.contains { $0.id == model.id })
            workspace.use(model, for: workspace.modelTarget)
            XCTAssertEqual(workspace.selectedModel?.id, model.id)
        }
    }

    func testOpenSafetensorsRegistersOneFolderAndPersistsSelection() async throws {
        let root = try directory()
        let folder = root.appending(path: "Tiny MLX", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"model_type":"llama","max_position_embeddings":4096}"#.utf8)
            .write(to: folder.appending(path: "config.json"))
        try Data("{}".utf8).write(to: folder.appending(path: "tokenizer.json"))
        let weights = folder.appending(path: "model.safetensors")
        try Data(count: 32).write(to: weights)
        let workspace = try open(root)
        for url in [weights, folder] {
            workspace.openFile(url, for: workspace.modelTarget)
            try await waitForOperation(workspace)
            XCTAssertNil(workspace.modelError)
            XCTAssertEqual(workspace.files.count, 1)
            XCTAssertEqual(workspace.history.chat.model, folder.path)
            XCTAssertEqual(workspace.selectedModel?.name, "Tiny MLX")
        }
        await workspace.shutdown()
        let reopened = try open(root)
        XCTAssertEqual(reopened.selectedModel?.id, folder.path)
        XCTAssertTrue(reopened.installed.contains(folder.path))
        await reopened.shutdown()
    }

    func testLoadModelRespectsOriginalChatAndReusesResidentModel() async throws {
        let root = try directory()
        let workspace = try open(root)
        let file = root.appending(path: "installed.gguf")
        try TinyModel.write(to: file)
        workspace.openFile(file, for: nil)
        try await waitForOperation(workspace)
        let model = try XCTUnwrap(workspace.files.first)
        let target = workspace.modelTarget
        workspace.editDraft("Keep this", chat: workspace.history.chat.id)
        workspace.newChat()
        workspace.use(model, for: target, loadImmediately: true)
        XCTAssertNil(workspace.history.chat.model)
        XCTAssertNil(workspace.memoryAttempt)

        workspace.use(model, for: workspace.modelTarget, loadImmediately: true)
        XCTAssertFalse(workspace.canLoadModel)
        try await waitForOperation(workspace)
        XCTAssertEqual(workspace.status?.id, model.id)
        workspace.selectModel(root.appending(path: "another.gguf").path)
        workspace.use(model, for: workspace.modelTarget, loadImmediately: true)
        XCTAssertEqual(workspace.history.chat.model, model.id)
        XCTAssertFalse(workspace.busy)
        XCTAssertEqual(workspace.status?.phase, .loaded)
        await workspace.shutdown()
    }

    func testManualLoadAndChatChooseCacheAutomatically() async throws {
        let root = try directory()
        let model = root.appending(path: "previous.gguf")
        try TinyModel.write(to: model)
        let database = root.appending(path: "chat.sqlite")
        try ChatDatabase(url: database).recordSelection(model.path)
        let workspace = try open(root)
        XCTAssertEqual(workspace.recentIDs, [model.path])
        let chat = workspace.history.chat
        workspace.openFile(model, for: workspace.modelTarget)
        try await waitForOperation(workspace)
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        try assertTinyFit(XCTUnwrap(workspace.status?.memory))
        workspace.toggle(model.path)
        try await waitForOperation(workspace)
        XCTAssertNil(workspace.status)
        workspace.editDraft("Hello", chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK"])
        try assertTinyFit(XCTUnwrap(workspace.status?.memory))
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

        let initial = try XCTUnwrap(workspace.status?.memory)
        try assertTinyFit(initial)
        XCTAssertGreaterThan(initial.weightBytes, 0)
        XCTAssertGreaterThan(initial.contextBytes, 0)
        XCTAssertGreaterThan(initial.computeBytes, 0)
        XCTAssertEqual(initial.mappedBytes, 0)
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
        try assertTinyFit(reloaded)
        XCTAssertEqual(reloaded.weightBytes, initial.weightBytes)
        if reloaded.quantized == initial.quantized && reloaded.microbatchTokens == initial.microbatchTokens {
            XCTAssertEqual(reloaded.bufferBytes, initial.bufferBytes)
        }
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

    func testIdleChecksRequireSustainedRoomAndDoNotReverseAShrinkImmediately() {
        let gib: UInt64 = 1 << 30
        let start = ContinuousClock.now
        var policy = IdleContextPolicy()
        func sample(_ seconds: Int, _ level: DispatchSource.MemoryPressureEvent?, _ bytes: UInt64?) -> IdleContextPolicy.Direction? {
            policy.sample(level, freeAndCached: bytes, now: start.advanced(by: .seconds(seconds)))
        }
        XCTAssertNil(sample(0, .warning, 2 * gib))
        XCTAssertNil(sample(5, .normal, 2 * gib))
        XCTAssertNil(sample(10, .warning, 2 * gib))
        XCTAssertEqual(sample(15, .warning, 2 * gib), .shrink)
        XCTAssertNil(sample(20, .normal, 4 * gib))
        XCTAssertNil(sample(25, .normal, 4 * gib))
        XCTAssertNil(sample(40, .warning, 4 * gib))
        XCTAssertNil(sample(45, .normal, 4 * gib))
        XCTAssertEqual(sample(50, .normal, 4 * gib), .grow)
        XCTAssertNil(sample(55, .normal, 4 * gib))
        XCTAssertNil(sample(60, .normal, 4 * gib))
        XCTAssertNil(sample(65, .normal, gib))
        XCTAssertEqual(sample(70, .normal, gib), .shrink)
        XCTAssertNil(sample(130, .normal, 4 * gib))
        XCTAssertNil(sample(135, nil, 4 * gib))
        XCTAssertNil(sample(140, .normal, 4 * gib))
        XCTAssertNil(sample(145, .normal, nil))
        XCTAssertNil(sample(150, .critical, 4 * gib))
    }

    func testIdleShrinkReturnsBuffersAndReplaysHistoryWithoutLosingTheDraftOrLastAttempt() async throws {
        let root = try directory()
        let model = root.appending(path: "idle.gguf")
        try TinyModel.write(to: model, contextLength: 65_536)
        let workspace = try open(root)
        let chat = workspace.history.chat
        workspace.openFile(model, for: workspace.modelTarget)
        try await waitForOperation(workspace)
        workspace.editDraft("Hello", chat: chat.id)
        workspace.send()
        await workspace.checkIdleContext(freeAndCached: 1 << 30)
        try await waitForOperation(workspace)
        let before = try XCTUnwrap(workspace.status?.memory)
        let usage = try XCTUnwrap(workspace.status?.lastUsage)
        let attempt = try XCTUnwrap(workspace.memoryAttempt)
        try assertTinyFit(before, target: 32_768, minimum: 4096)
        workspace.editDraft("What else?", chat: chat.id)
        await workspace.checkIdleContext(freeAndCached: 1 << 30)
        XCTAssertEqual(workspace.status?.memory, before)
        await workspace.checkIdleContext(freeAndCached: 1 << 30)
        let after = try XCTUnwrap(workspace.status?.memory)
        XCTAssertEqual(after.contextTokens, 4096)
        if before.contextTokens == 4096 {
            // A fit already at the floor keeps its context and live prompt.
            XCTAssertEqual(after, before)
        } else {
            XCTAssertEqual(after.previousContextTokens, before.contextTokens)
            XCTAssertEqual(after.previousBufferBytes, before.bufferBytes)
            XCTAssertEqual(after.weightBytes, before.weightBytes)
            XCTAssertEqual(after.quantized, before.quantized)
            XCTAssertLessThan(after.bufferBytes, before.bufferBytes)
        }
        XCTAssertEqual(workspace.status?.lastUsage, usage)
        XCTAssertEqual(workspace.memoryAttempt?.started, attempt.started)
        XCTAssertEqual(workspace.memoryAttempt?.outcome, "Completed")
        XCTAssertEqual(workspace.history.draft, "What else?")
        XCTAssertTrue(workspace.canSend)
        workspace.send()
        try await waitForOperation(workspace)
        let expectedReuse = before.contextTokens == 4096 ? usage.inputTokens + usage.outputTokens : 0
        XCTAssertEqual(workspace.status?.lastUsage?.cachedInputTokens, expectedReuse)
        workspace.editDraft("More?", chat: chat.id)
        workspace.send()
        try await waitForOperation(workspace)
        XCTAssertGreaterThan(try XCTUnwrap(workspace.status?.lastUsage?.cachedInputTokens), 0)
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK", "Again", "Again"])
        XCTAssertEqual(workspace.status?.memory?.contextTokens, 4096)
        await workspace.shutdown()
    }

    func testIdleGrowthReusesTheShorterCheckpointOnlyWhenTheChatStillMatches() async throws {
        for edited in [false, true] {
            let root = try directory()
            let model = root.appending(path: "checkpoint.gguf")
            try TinyModel.write(to: model, contextLength: 65_536)
            let runtime = try NativeRuntime()
            var loaded: UInt32?
            try await runtime.run(ModelRequest(operation: .load, directory: root.path, model: model.path)) { event in
                if event.type == .loaded { loaded = event.modelMemory?.contextTokens }
            }
            // Under pressure the initial fit can already be at the minimum.
            // A no-op shrink emits nothing, so retain the actual loaded window.
            var window = try XCTUnwrap(loaded)
            try await runtime.run(ModelRequest(operation: .resize, grow: false)) { event in
                XCTAssertEqual(event.type, .loaded)
                let shrunk = try XCTUnwrap(event.modelMemory)
                XCTAssertEqual(shrunk.previousContextTokens, window)
                XCTAssertLessThan(shrunk.contextTokens, window)
                window = shrunk.contextTokens
            }
            XCTAssertEqual(window, 4096)

            // TinyModel writes a different assistant cue on replay. The live
            // sequence won't match, but the prompt up to the cue still can.
            var request = ModelRequest(operation: .chat, directory: root.path, model: model.path, messages: [
                Message(role: .user, content: "Hello"), Message(role: .assistant, content: "OK"),
                Message(role: .user, content: "What else?")
            ])
            var input: UInt64 = 0
            try await runtime.run(request) { event in
                XCTAssertNotEqual(event.type, .loading)
                if event.type == .complete {
                    XCTAssertEqual(event.text, "Again")
                    input = try XCTUnwrap(event.usage?.inputTokens)
                }
            }
            XCTAssertGreaterThan(input, 0)
            // Native pressure and Metal limits remain live in the test host.
            // If optional growth declines, the same prefix must still work.
            try await runtime.run(ModelRequest(operation: .resize, grow: true)) { event in
                XCTAssertEqual(event.type, .loaded)
                let grown = try XCTUnwrap(event.modelMemory)
                XCTAssertEqual(grown.previousContextTokens, window)
                XCTAssertGreaterThan(grown.contextTokens, 4096)
                XCTAssertGreaterThan(try XCTUnwrap(grown.fit?.transferBytes), 0)
                window = grown.contextTokens
            }
            if edited { request.messages?[0] = Message(role: .user, content: "Changed") }
            request.messages?.append(Message(role: .assistant, content: "Again"))
            request.messages?.append(Message(role: .user, content: "More?"))
            var cached: UInt64?
            try await runtime.run(request) { event in
                XCTAssertNotEqual(event.type, .loading)
                if event.type == .loaded { XCTAssertEqual(event.modelMemory?.contextTokens, window) }
                if event.type == .complete { cached = event.usage?.cachedInputTokens }
            }
            let reused = try XCTUnwrap(cached)
            XCTAssertEqual(reused > 0, !edited)
            XCTAssertLessThan(reused, input)
            await runtime.shutdown()
        }
    }

    private func assertTinyRefit(_ windows: [LocalModelMemory], usage: LocalModelUsage?,
                                 reusable: UInt64 = 0) throws {
        XCTAssertEqual(windows.count, 2)
        let first = try assertTinyFit(XCTUnwrap(windows.first), target: 32_768, minimum: 4096)
        let usage = try XCTUnwrap(usage)
        // Chat reserves 2,048 output tokens on both initial windows.
        let required = try XCTUnwrap(UInt32(exactly: usage.inputTokens + 2048))
        XCTAssertGreaterThan(required, 32_768)
        XCTAssertLessThanOrEqual(required, 65_536)
        let expanded = try XCTUnwrap(windows.last)
        let fit = try XCTUnwrap(expanded.fit)
        let transferred = fit.transferBytes > 0
        if reusable == 0 || fit.pageable {
            XCTAssertFalse(transferred)
        } else if !transferred && !first.pageable {
            // A cold refit can succeed when copying the exact prefix cannot.
            // The transfer keeps the old allocation, reserves one extra GiB
            // and allows up to 768 MiB for temporary sequence state.
            let host = first.systemBytes + fit.systemBytes + (1 << 30) + (768 << 20)
            let metal = first.metalBytes + fit.metalBytes
            XCTAssertTrue(min(first.systemLimitBytes, fit.systemLimitBytes) < host ||
                          min(first.metalLimitBytes, fit.metalLimitBytes) < metal,
                          "Expected prefix transfer with ample memory")
        }
        try assertTinyFit(expanded, target: 65_536, minimum: required, transferFrom: transferred ? first : nil)
        XCTAssertEqual(usage.cachedInputTokens, transferred ? reusable : 0)
    }

    func testLongPromptRefitsOnceBeforeStreamingAndKeepsTheLargerWindowWarm() async throws {
        let root = try directory()
        let model = root.appending(path: "long.gguf")
        try TinyModel.write(to: model, contextLength: 65_536)
        let runtime = try NativeRuntime()
        var request = ModelRequest(operation: .chat, directory: root.path, model: model.path,
                                   messages: [Message(role: .user, content: String(repeating: "z", count: 31_000))])
        var windows: [LocalModelMemory] = []
        var usage: LocalModelUsage?
        var output = ""
        try await runtime.run(request) { event in
            if event.type == .loaded { windows.append(try XCTUnwrap(event.modelMemory)) }
            if event.type == .delta { output += try XCTUnwrap(event.text) }
            if event.type == .complete { usage = event.usage }
        }
        try assertTinyRefit(windows, usage: usage)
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
            var windows: [LocalModelMemory] = []
            var usage: LocalModelUsage?
            var output = ""
            try await runtime.run(request) { event in
                if event.type == .loaded { windows.append(try XCTUnwrap(event.modelMemory)) }
                if event.type == .delta { output += try XCTUnwrap(event.text) }
                if event.type == .complete { usage = event.usage }
            }
            try assertTinyRefit(windows, usage: usage, reusable: scenario == .unchanged ? previous : 0)
            XCTAssertEqual(output, "Again", "\(scenario)")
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
}
