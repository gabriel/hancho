import FritzChatCore
import FritzChatUI
import FritzUpdates
import SwiftUI
import XCTest
@testable import Hancho

@MainActor enum MemoryFixture {
    static let gib: UInt64 = 1 << 30
    static let system = SystemMemorySample(
        total: 32 * gib, freeAndCached: 4 * gib, pressure: .normal, pageable: 7 * gib / 2,
        unused: gib / 4, wired: 3 * gib, compressed: 2 * gib, hostEstimate: 5 * gib,
        metal: 13 * gib, recommended: 24 * gib, swap: 2 * gib, swapIn: gib, swapOut: 3 * gib
    )

    static func glimmer() throws -> LocalModelStatus {
        var model = LocalModelStatus(id: "muse", name: "Muse Glimmer 1.5 30B (30B-UD-IQ3-XXS)", phase: .loaded)
        model.memory = try JSONDecoder().decode(LocalModelMemory.self, from: Data("""
            {"weightBytes":13111281664,"contextBytes":931201024,
             "computeBytes":164279296,"mappedBytes":0,"contextTokens":32768,"allocatedTokens":32768,
             "batchTokens":512,"microbatchTokens":128,"quantized":true,
             "previousContextTokens":4096,"previousBufferBytes":13366328320,"fit":{
             "systemBytes":1095480320,"systemLimitBytes":1178431651,"metalBytes":1065064448,
             "metalLimitBytes":6733228032,"transferBytes":67108864,"contextTokens":32768,
             "microbatchTokens":128,"quantized":true,"pageable":false,"expandedMetal":false,
             "minimumContextTokens":5120,"targetContextTokens":32768}}
            """.utf8))
        model.lastUsage = LocalModelUsage(inputTokens: 2_656, cachedInputTokens: 2_614, outputTokens: 152)
        return model
    }

    static func rejection() throws -> ModelEvent {
        try JSONDecoder().decode(ModelEvent.self, from: Data("""
            {"type":"error","message":"Insufficient unified memory","memoryFailure":{"reason":"system","fit":{
             "systemBytes":13366328320,"systemLimitBytes":11932139520,"metalBytes":12594124800,
             "metalLimitBytes":11301773824,"transferBytes":0,"contextTokens":4096,
             "minimumContextTokens":4096,"targetContextTokens":32768,
             "microbatchTokens":128,"quantized":true,"pageable":true,"expandedMetal":false}}}
            """.utf8))
    }
}

@MainActor final class MemoryMenuTests: XCTestCase {
    func testSavedMenuTabsUseCurrentTitles() throws {
        let decoder = JSONDecoder()
        let overview = try decoder.decode(MemoryOptions.Tab.self, from: Data(#""Priority""#.utf8))
        let details = try decoder.decode(MemoryOptions.Tab.self, from: Data(#""All Usage""#.utf8))
        XCTAssertEqual(overview.title, "Overview")
        XCTAssertEqual(details.title, "Details")
    }

    func testTrendInspectionUsesElapsedTimeAcrossRefreshIntervals() {
        let start = Date()
        let points = [0.0, 1, 2, 12, 42].map { MemorySample.Point(date: start.addingTimeInterval($0), free: 10) }
        XCTAssertNil(MemoryTrend.nearest(0, in: []))
        XCTAssertEqual(MemoryTrend.nearest(0, in: points), 0)
        XCTAssertEqual(MemoryTrend.nearest(0.5, in: points), 3)
        XCTAssertEqual(MemoryTrend.nearest(1, in: points), 4)
    }

    func testLocalDiagnosticsExcludeNamesPathsAndContentAndRespectPrivacy() throws {
        let previous = MemoryBoard(sample: .init(system: MemoryFixture.system), options: .init(), layout: .init())
        var attempt = ModelMemoryAttempt(modelName: "/Users/secret/MyPrivate.gguf", operation: "Private content", pressure: .warning)
        attempt.failure = try MemoryFixture.rejection().memoryFailure
        attempt.outcome = "Failed"
        var sample = MemorySample(system: MemoryFixture.system, model: try MemoryFixture.glimmer(), attempt: attempt)
        sample.system.pressure = .warning
        let next = MemoryBoard(sample: sample, options: .init(), layout: .init())
        var log = MemoryEventLog()
        log.record(next, after: previous, level: .error)
        XCTAssertEqual(log.lines.count, 1)
        XCTAssertTrue(log.lines[0].contains("shortfall"))
        log.record(next, after: previous, level: .info)
        XCTAssertTrue(log.lines.contains { $0.contains("context 32768") })
        XCTAssertTrue(log.lines.contains { $0.contains("pressure Warning") })
        XCTAssertFalse(log.lines.contains { $0.contains("Private") || $0.contains("secret") || $0.contains("Glimmer") })
        let before = log.lines
        var options = MemoryOptions()
        options.privacy = true
        log.record(MemoryBoard(sample: sample, options: options, layout: .init()), after: previous, level: .debug)
        XCTAssertEqual(log.lines, before)
        for _ in 0..<120 { log.record(next, after: next, level: .debug) }
        XCTAssertEqual(log.lines.count, 100)
        XCTAssertTrue(log.lines.allSatisfy { $0.contains("[Debug] Free 4 GiB") })
    }

    func testCommandUsesOnlyItsOwnLinkAndPreservesConflicts() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let command = TerminalCommand(.memory, bundle: root, home: root)
        let executable = command.executable
        let link = command.link
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(command.status, .missing)
        try Data("fixture".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        XCTAssertEqual(command.status, .available)
        try command.install()
        XCTAssertEqual(command.status, .installed)
        XCTAssertEqual(try Data(contentsOf: link), Data("fixture".utf8))
        try command.uninstall()
        XCTAssertTrue(files.fileExists(atPath: executable.path))
        try Data("unrelated".utf8).write(to: link)
        XCTAssertEqual(command.status, .occupied)
        XCTAssertThrowsError(try command.install())
        XCTAssertThrowsError(try command.uninstall())
        XCTAssertEqual(try Data(contentsOf: link), Data("unrelated".utf8))
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: root.appending(path: "missing"))
        XCTAssertEqual(command.status, .occupied)
        XCTAssertThrowsError(try command.uninstall())
    }

    func testCLIAndMemoryHelperInstallAndUninstallIndependently() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let bundle = root.appending(path: "Hancho Debug.app")
        let cli = TerminalCommand(.hancho, bundle: bundle, home: root)
        let memory = TerminalCommand(.memory, bundle: bundle, home: root)
        XCTAssertEqual(cli.link.path, root.appending(path: ".local/bin/hancho").path)
        XCTAssertEqual(cli.executable.path, bundle.appending(path: "Contents/Helpers/hancho").path)
        try files.createDirectory(at: cli.executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        for command in [cli, memory] {
            try Data("fixture".utf8).write(to: command.executable)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.executable.path)
            try command.install()
        }
        XCTAssertEqual(cli.status, .installed)
        XCTAssertEqual(memory.status, .installed)
        let other = TerminalCommand(.hancho, bundle: root.appending(path: "Hancho.app"), home: root)
        XCTAssertEqual(other.status, .occupied)
        XCTAssertThrowsError(try other.uninstall())
        try cli.uninstall()
        XCTAssertEqual(cli.status, .available)
        XCTAssertEqual(memory.status, .installed)
        XCTAssertTrue(files.fileExists(atPath: cli.executable.path))
    }

    func testLiveMemoryReadingsRespectPhysicalCapacity() throws {
        for source in MemorySource.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: source.symbol, accessibilityDescription: nil), source.rawValue)
        }
        let current = SystemMemorySample.read()
        XCTAssertEqual(current.total, ProcessInfo.processInfo.physicalMemory)
        let free = try XCTUnwrap(current.freeAndCached)
        let pageable = try XCTUnwrap(current.pageable)
        XCTAssertLessThanOrEqual(free + pageable, current.total)
        XCTAssertNotNil(current.pressure)
        XCTAssertNotNil(current.wired)
        XCTAssertNotNil(current.compressed)
        XCTAssertNotNil(current.swap)
        if current.metal != nil { XCTAssertGreaterThan(try XCTUnwrap(current.recommended), 0) }
    }

    func testMemoryAccountingUsesFreeAndCachedAndRealContext() throws {
        let sample = MemorySample(system: MemoryFixture.system, model: try MemoryFixture.glimmer())
        var options = MemoryOptions()
        let left = MemoryBoard(sample: sample, options: options, layout: .init())
        let rows = Dictionary(uniqueKeysWithValues: left.rows.map { ($0.id, $0) })
        XCTAssertEqual(rows[.ram]?.label, "Free")
        XCTAssertEqual(rows[.ram]?.value, "4 GiB")
        XCTAssertEqual(rows[.available]?.value, MemoryReading.bytes(MemoryFixture.gib * 15 / 2))
        XCTAssertEqual(rows[.ram]?.fraction, 0.125)
        XCTAssertEqual(rows[.pressure]?.value, "Normal")
        XCTAssertEqual(rows[.ram]?.level, .warning)
        XCTAssertEqual(rows[.metal]?.value, "11 GiB")
        XCTAssertEqual(rows[.buffers]?.value, MemoryReading.bytes(14_206_761_984))
        XCTAssertEqual(rows[.window]?.compact, "32K")
        XCTAssertEqual(rows[.usage]?.fraction, Double(32_768 - 2_808) / 32_768)
        XCTAssertEqual(rows[.reused]?.fraction, Double(2_614) / 2_656)
        XCTAssertEqual(rows[.microbatch]?.compact, "128")
        XCTAssertEqual(rows[.precision]?.compact, "Q8")
        XCTAssertEqual(rows[.transfer]?.value, "64 MiB")
        XCTAssertEqual(left.priority.map(\.id), [.ram])
        XCTAssertEqual(left.pinned.map(\.id), [.buffers, .window])
        options.amount = .used
        let used = MemoryBoard(sample: sample, options: options, layout: .init())
        XCTAssertEqual(used.priority.first?.label, "RAM used")
        XCTAssertEqual(used.priority.first?.value, "28 GiB")
        XCTAssertEqual(used.priority.first?.level, .warning)
        XCTAssertEqual(used.rows.first { $0.id == .usage }?.fraction, Double(2_808) / 32_768)
        XCTAssertEqual(used.rows.first { $0.id == .metal }?.value, "13 GiB")
    }

    func testPersistentLayoutGroupingRestoreUndoAndUnavailableMetrics() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = MemoryPreferences(defaults: defaults)
        XCTAssertEqual(Set(MemorySource.allCases.flatMap(\.metrics)), Set(MemoryMetric.allCases))
        preferences.options.maxSources = 1
        preferences.options.combineModel = true
        preferences.edit {
            $0.move(.model, to: .system)
            $0.move(.cache, to: .buffers)
            $0.pins.insert(.cache)
        }
        let sample = MemorySample(system: MemoryFixture.system, model: try MemoryFixture.glimmer())
        func board() -> MemoryBoard {
            let restored = MemoryPreferences(defaults: defaults)
            return MemoryBoard(sample: sample, options: restored.options, layout: restored.layout)
        }
        XCTAssertEqual(board().strip.first?.readings.map(\.id), [.cache, .buffers, .window])
        preferences.edit { $0.hidden.insert(.cache) }
        XCTAssertEqual(board().strip.first?.readings.map(\.id), [.buffers, .window])
        XCTAssertTrue(board().layout.pins.contains(.cache))
        preferences.undo()
        XCTAssertEqual(board().strip.first?.readings.map(\.id), [.cache, .buffers, .window])
        preferences.options.combineModel = false
        XCTAssertEqual(board().strip.first?.readings.map(\.id), [.cache, .buffers])
        preferences.options.priorityOnly = true
        XCTAssertEqual(board().strip.first?.id, .system)
        preferences.undo()
        XCTAssertFalse(preferences.canUndo)
        XCTAssertTrue(board().options.priorityOnly)
        let unavailable = MemoryBoard(sample: .init(system: .init(total: 100)), options: .init(), layout: .init())
        XCTAssertEqual(unavailable.strip.first?.readings.first?.value, "—")
        XCTAssertTrue(unavailable.priority.isEmpty)
        XCTAssertFalse(unavailable.cards.contains { $0.id == .context })
        var loading = try MemoryFixture.glimmer()
        loading.lastUsage = nil
        var pins = MemoryLayoutChoice()
        pins.pins = [.reused]
        let idle = MemoryBoard(sample: .init(system: MemoryFixture.system, model: loading), options: .init(), layout: pins)
        XCTAssertEqual(idle.strip.first?.readings.first?.value, "—")
        XCTAssertEqual(idle.strip.first?.readings.first?.id, .reused)
    }

    func testStripPairsWithinSourcesAndKeepsFirstFittingReadings() throws {
        var options = MemoryOptions()
        var layout = MemoryLayoutChoice()
        layout.pins.formUnion([.pressure, .compressed, .swap])
        let sample = MemorySample(system: MemoryFixture.system, model: try MemoryFixture.glimmer())
        func strip(_ width: CGFloat) -> MemoryStrip {
            MemoryStrip(MemoryBoard(sample: sample, options: options, layout: layout), width: width)
        }
        let full = strip(500)
        XCTAssertEqual(full.groups.count, 3)
        XCTAssertEqual(full.groups.first?.columns.map(\.count), [2, 1])
        XCTAssertEqual(full.groups.last?.columns, [["32K"]])
        XCTAssertTrue(full.spoken.contains("Muse Glimmer"))
        XCTAssertTrue(full.image()?.isTemplate == true)
        XCTAssertLessThan(strip(100).groups.count, full.groups.count)
        XCTAssertEqual(strip(100).groups.first?.columns.first, full.groups.first?.columns.first)
        XCTAssertTrue(strip(20).groups.isEmpty)
        options.privacy = true
        XCTAssertTrue(strip(500).groups.isEmpty)
        XCTAssertEqual(strip(500).spoken, "Hancho")
        options.privacy = false
        XCTAssertEqual(strip(500), full)
        options.stripStyle = .labels
        let labeled = strip(500)
        XCTAssertTrue(labeled.labeled)
        XCTAssertEqual(labeled.groups.first?.columns.first?.first, "RAM")
        XCTAssertEqual(labeled.groups.first?.columns.count, 3)
        layout.pins.removeAll()
        XCTAssertTrue(strip(500).groups.isEmpty)
        var alert = sample
        alert.system.pressure = .critical
        let icon = MemoryStrip(MemoryBoard(sample: alert, options: options, layout: layout), width: 500)
        XCTAssertFalse(icon.warning)
        XCTAssertTrue(icon.spoken.contains("Critical"))
    }

    func testMetalOverTargetAndZeroContextRoomStayDistinct() throws {
        var model = try MemoryFixture.glimmer()
        model.lastUsage = .init(inputTokens: 32_768, cachedInputTokens: 0, outputTokens: 1)
        var vm = MemoryFixture.system
        vm.metal = 25 * MemoryFixture.gib
        let sample = MemorySample(system: vm, model: model)
        let board = MemoryBoard(sample: sample, options: MemoryOptions(), layout: MemoryLayoutChoice())
        let metal = try XCTUnwrap(board.rows.first { $0.id == .metal })
        XCTAssertEqual(metal.label, "Over target")
        XCTAssertEqual(metal.value, "1 GiB")
        XCTAssertEqual(metal.compact, "+1G")
        XCTAssertEqual(metal.level, .critical)
        XCTAssertEqual(board.rows.first { $0.id == .usage }?.fraction, 0)
        XCTAssertEqual(board.rows.first { $0.id == .ram }?.value, "4 GiB")
    }

    func testCombinedSourceMovesTogetherAndRetainsEachOrder() throws {
        var layout = MemoryLayoutChoice()
        var options = MemoryOptions()
        options.combineModel = true
        layout.move(.context, to: .model)
        layout.move(.model, to: .metal, grouping: options)
        XCTAssertEqual(layout.sources, [.system, .metal, .context, .model, .swap, .attempt])
        let original = layout.metrics
        layout.move(.usage, to: .buffers)
        XCTAssertEqual(layout.metrics, original)
        layout.move(.model, to: .system, grouping: options)
        XCTAssertEqual(layout.sources.prefix(2), [.context, .model])
    }

    func testPressureShortfallsAndPrivacyRemainSeparateFromCurrentModel() throws {
        let model = try MemoryFixture.glimmer()
        var attempt = ModelMemoryAttempt(modelName: "Private GGUF", operation: "Send", pressure: .warning)
        attempt.failure = try XCTUnwrap(try MemoryFixture.rejection().memoryFailure)
        attempt.outcome = "Failed"
        var options = MemoryOptions()
        options.privacy = true
        let board = MemoryBoard(sample: .init(system: MemoryFixture.system, model: model, attempt: attempt),
                                options: options, layout: .init())
        let rows = Dictionary(uniqueKeysWithValues: board.rows.map { ($0.id, $0) })
        XCTAssertEqual(rows[.peakPressure]?.value, "Warning")
        XCTAssertEqual(rows[.pressure]?.value, "Normal")
        XCTAssertEqual(rows[.systemShortfall]?.value, MemoryReading.bytes(1_434_188_800))
        XCTAssertEqual(rows[.metalShortfall]?.value, MemoryReading.bytes(1_292_350_976))
        XCTAssertEqual(board.priority.first?.id, .outcome)
        XCTAssertFalse(board.cards.map(\.title).joined().contains("Glimmer"))
        XCTAssertFalse(board.cards.flatMap(\.details).map(\.value).joined().contains("Private"))
        options.privacy = false
        options.priorityOnly = true
        var layout = MemoryLayoutChoice()
        layout.pins = [.systemShortfall, .metalShortfall]
        let pinned = MemoryBoard(sample: board.sample, options: options, layout: layout)
        XCTAssertTrue(pinned.pinned.isEmpty)
        XCTAssertEqual(pinned.strip.flatMap(\.readings).map(\.id), [.systemShortfall, .metalShortfall])
        options.priority.remove(.failure)
        let quiet = MemoryBoard(sample: board.sample, options: options, layout: layout)
        XCTAssertTrue(quiet.strip.isEmpty)
        XCTAssertEqual(quiet.pinned.map(\.id), [.systemShortfall, .metalShortfall])
    }

    func testAlertsFireOnceWithRecoveryAndIndependentPriority() {
        var tracker = MemoryAlertTracker()
        var options = MemoryOptions()
        options.setCritical(25)
        options.setWarning(20)
        XCTAssertEqual(options.critical, 15)
        options.setCritical(25)
        XCTAssertEqual(options.warning, 30)
        options.setCritical(10)
        options.notify = [.warning, .critical, .pressure]
        options.priority.remove(.pressure)
        var system = SystemMemorySample(total: 100, freeAndCached: 50, pressure: .normal)
        var layout = MemoryLayoutChoice()
        func board() -> MemoryBoard { MemoryBoard(sample: .init(system: system), options: options, layout: layout) }
        func notices(_ free: UInt64) -> [MemoryAlert] {
            system.freeAndCached = free
            return tracker.changes(board()).map(\.alert)
        }
        XCTAssertTrue(notices(50).isEmpty)
        XCTAssertEqual(notices(30), [.warning])
        XCTAssertTrue(notices(29).isEmpty)
        XCTAssertEqual(notices(10), [.critical])
        XCTAssertTrue(notices(11).isEmpty)
        XCTAssertTrue(notices(12).isEmpty)
        XCTAssertTrue(notices(9).isEmpty)
        XCTAssertTrue(notices(30).isEmpty)
        XCTAssertTrue(notices(50).isEmpty)
        system.pressure = .warning
        XCTAssertEqual(notices(50), [.pressure])
        XCTAssertTrue(board().priority.isEmpty)
        system.pressure = .critical
        XCTAssertEqual(notices(50), [.pressure])
        XCTAssertTrue(notices(50).isEmpty)
        layout.hidden.insert(.ram)
        XCTAssertTrue(notices(5).isEmpty)
        layout.hidden.remove(.ram)
        XCTAssertEqual(notices(5), [.critical])
    }

    func testHistoryTracksDropsAndCounterResetsWithoutStoringChats() {
        var history = MemoryHistory()
        let origin = Date()
        func at(_ seconds: Double, free: UInt64, swapped: UInt64) -> MemorySample {
            let system = SystemMemorySample(total: 100, freeAndCached: free, pressure: .normal, swapOut: swapped)
            var sample = MemorySample(date: origin.addingTimeInterval(seconds), system: system)
            history.update(&sample)
            return sample
        }
        XCTAssertNil(at(0, free: 80, swapped: 4).swapOutDelta)
        XCTAssertFalse(at(5, free: 68, swapped: 10).falling)
        let sample = at(16, free: 64, swapped: 25)
        XCTAssertTrue(sample.falling)
        XCTAssertEqual(sample.swapOutDelta, 15)
        XCTAssertEqual(sample.peaks[.ram], 0.36)
        let recovered = at(24, free: 77, swapped: 2)
        XCTAssertFalse(recovered.falling)
        XCTAssertNil(recovered.swapOutDelta)
        XCTAssertEqual(recovered.peaks[.ram], 0.36)
        XCTAssertEqual(recovered.recent.map(\.free), [80, 68, 64, 77])
        let afterSleep = at(1000, free: 25, swapped: 55)
        XCTAssertFalse(afterSleep.falling)
        XCTAssertEqual(afterSleep.recent.map(\.free), [25])
    }
}

extension ChatWindowTests {
    func testMenuPickerPinsSelectionBeforeRecentAndUnusedModels() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = try Workspace(database: root.appending(path: "recents.sqlite"),
                                      modelStorage: .init(override: root), runtime: NativeRuntime(),
                                      readPressure: { .normal })
        removeFixture(root, afterClosing: workspace)
        let models = Array(workspace.models.prefix(5))
        XCTAssertEqual(models.count, 5)
        workspace.installed = Set(models.map(\.id))
        for id in [models[2].id, models[1].id, models[3].id, "no-longer-installed"] {
            try workspace.recordModelSelection(id)
        }
        workspace.status = LocalModelStatus(id: models[2].id, name: models[2].name, phase: .loaded)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let preferences = MemoryPreferences(defaults: defaults)
        preferences.options.privacy = true
        let menu = MemoryMenuController(workspace: workspace, updater: AppUpdater(),
                                        preferences: preferences, readSystem: { MemoryFixture.system })
        menu.refresh()
        func picker() -> LocalModelPicker {
            LocalModelPicker(workspace: workspace, selection: menu.modelSelection, menu: menu,
                             select: menu.pickModel, configure: menu.openModels)
        }
        let choices = picker().choices
        XCTAssertEqual(choices.map(\.id), [2, 3, 1, 0, 4].map { models[$0].id })
        XCTAssertEqual(choices.map(\.displayName), ["Model 3", "Model 4", "Model 2", "Model 1", "Model 5"])
        menu.pickModel(models[4])
        menu.refresh()
        XCTAssertEqual(picker().choices.first?.displayName, "Model 5")
        XCTAssertEqual(workspace.status?.id, models[2].id)
        XCTAssertNil(workspace.history.chat.model)
        XCTAssertTrue(menu.markdown.contains("**Selected model** Local Model"))
        XCTAssertFalse(menu.markdown.contains(models[4].name))
        workspace.status = nil
        await workspace.shutdown()
    }

    func testMenuFollowsARealGGUFReplyAndUnloadsTheResidentModel() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let model = root.appending(path: "Menu integration.gguf")
        try TinyModel.write(to: model)
        let workspace = try Workspace(database: root.appending(path: "menu-live.sqlite"),
                                      modelStorage: .init(override: root), runtime: NativeRuntime(),
                                      readPressure: { .normal })
        removeFixture(root, afterClosing: workspace)
        let chat = workspace.history.chat
        let menu = MemoryMenuController(workspace: workspace, updater: AppUpdater(),
                                        preferences: MemoryPreferences(defaults: defaults),
                                        readSystem: { MemoryFixture.system })
        menu.start()
        defer { menu.stop() }

        func settle(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while (workspace.busy || !condition()) && ContinuousClock.now < deadline {
                if let message = workspace.storageError ?? workspace.currentError { return XCTFail(message) }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(workspace.busy)
            XCTAssertTrue(condition())
        }
        workspace.openFile(model, for: workspace.modelTarget)
        try await settle { workspace.selectedModel != nil }
        workspace.editDraft("Hello", chat: chat.id)
        workspace.send()
        try await settle { menu.board.sample.model?.lastUsage?.outputTokens == 1 }
        let memory = try XCTUnwrap(workspace.status?.memory)
        XCTAssertEqual(menu.board.rows.first { $0.id == .buffers }?.value, MemoryReading.bytes(memory.bufferBytes))
        XCTAssertEqual(menu.board.rows.first { $0.id == .window }?.compact, "1K")
        workspace.editDraft("Another?", chat: chat.id)
        workspace.send()
        try await settle { (menu.board.sample.model?.lastUsage?.cachedInputTokens ?? 0) > 0 }
        XCTAssertEqual(workspace.history.turns.map(\.response), ["OK", "Again"])
        XCTAssertTrue(menu.board.rows.contains { $0.id == .reused && ($0.fraction ?? 0) > 0 })
        menu.show()
        let panel = try XCTUnwrap(menu.panel)
        try await capture(panel, name: "menu-gguf")
        let dropdown = NSPoint(x: 170, y: 90)
        let modelAction = NSPoint(x: panel.frame.width - 40, y: 90)
        try click(dropdown, in: panel)
        try await settle { menu.pickingModel }
        try await capture(panel, name: "menu-picker-active")
        try click(NSPoint(x: 18, y: panel.frame.height - 24), in: panel)
        try await settle { !menu.pickingModel }
        try await capture(panel, name: "menu-unload")
        try click(modelAction, in: panel)
        try await settle { workspace.status == nil && menu.board.sample.model == nil }
        XCTAssertFalse(menu.board.rows.contains { $0.id == .buffers || $0.id == .usage })

        let other = root.appending(path: "Another local model with a long name (Q4_K_M).gguf")
        try TinyModel.write(to: other)
        workspace.openFile(other, for: nil)
        try await settle { workspace.installed.contains(other.path) }
        XCTAssertEqual(workspace.files.first?.id, other.path)
        XCTAssertEqual(menu.modelSelection, model.path)
        try click(dropdown, in: panel)
        try await settle { menu.pickingModel }
        try await capture(panel, name: "menu-picker")
        // The selected model stays first even though the new file came first on disk.
        try click(NSPoint(x: 170, y: panel.frame.height - 104), in: panel)
        try await settle { !menu.pickingModel }
        XCTAssertEqual(menu.modelSelection, other.path)
        XCTAssertEqual(workspace.recentIDs, [other.path, model.path])
        XCTAssertEqual(workspace.history.chat.model, model.path)
        XCTAssertNil(workspace.status)
        try await capture(panel, name: "menu-load")
        try click(modelAction, in: panel)
        try await settle { menu.board.sample.model?.id == other.path }
        XCTAssertEqual(workspace.history.chat.model, model.path)
        try await capture(panel, name: "menu-loaded")
        try click(modelAction, in: panel)
        try await settle { workspace.status == nil }
        XCTAssertEqual(menu.modelSelection, other.path)
        menu.stop()
        await workspace.shutdown()
    }

    func testMemoryPanelFitsAboveALowToolbarWithoutAStatusItem() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = MemoryPreferences(defaults: defaults)
        preferences.options.enabled = false
        let menu = MemoryMenuController(workspace: nil, updater: AppUpdater(), preferences: preferences,
                                        readSystem: { MemoryFixture.system })
        let screen = try XCTUnwrap(NSScreen.main).visibleFrame
        let window = NSWindow(contentRect: NSRect(x: screen.midX, y: screen.minY + 20, width: 360, height: 60),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let toolbar = try XCTUnwrap(window.contentView)
        menu.toggleChatPopover(from: toolbar)
        defer { menu.stop() }
        let panel = try XCTUnwrap(menu.panel)
        XCTAssertTrue(panel.parent === window)
        XCTAssertNil(menu.item)
        XCTAssertTrue(screen.contains(panel.frame))
        XCTAssertGreaterThan(panel.frame.minY, window.frame.maxY)
        XCTAssertFalse(preferences.options.enabled)
    }

    func testMemoryStatusItemTogglesAtScreenEdge() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let menu = MemoryMenuController(workspace: nil, updater: AppUpdater(),
                                        preferences: MemoryPreferences(defaults: defaults),
                                        readSystem: { MemoryFixture.system })
        menu.start()
        defer { menu.stop() }
        let button = try XCTUnwrap(menu.item?.button)
        let window = try XCTUnwrap(button.window)
        // A screen can be assigned before AppKit moves the item from its
        // placeholder at the origin to the menu bar.
        func buttonFrame() -> NSRect? {
            window.layoutIfNeeded()
            let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
            guard let screen = window.screen, frame.intersects(screen.frame),
                  frame.maxY >= screen.frame.maxY - max(screen.safeAreaInsets.top, frame.height) else { return nil }
            return frame
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while buttonFrame() == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        func mouse(_ type: NSEvent.EventType, at point: NSPoint, number: Int, global: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: global ? point : window.convertPoint(fromScreen: point),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: global ? 0 : window.windowNumber, context: nil,
                eventNumber: number, clickCount: 1, pressure: 1))
        }

        // Forward presses through AppKit, including the copy from the global
        // monitor. The two deliveries need not have the same event number.
        for number in 1...5 {
            let frame = try XCTUnwrap(buttonFrame(), "Status item hasn't reached the menu bar: \(window.frame)")
            let edge = NSPoint(x: frame.midX, y: try XCTUnwrap(window.screen).frame.maxY)
            XCTAssertFalse(frame.contains(edge), "The display edge is outside the button's half-open bounds")
            let before = menu.panel
            if before != nil {
                menu.handleMouseDown(try mouse(.leftMouseDown, at: edge, number: 100 + number, global: true))
                XCTAssertTrue(menu.panel === before)
            }
            NSApp.postEvent(try mouse(.leftMouseUp, at: edge, number: number), atStart: true)
            NSApp.postEvent(try mouse(.leftMouseDown, at: edge, number: number), atStart: true)
            let limit = ContinuousClock.now + .seconds(2)
            while menu.panel === before && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(menu.panel?.isVisible == true, number % 2 == 1, "Press \(number) at \(edge), item \(frame)")
            XCTAssertNil(before?.contentViewController)
        }
        // The hit area must not spread horizontally to the neighboring item.
        let neighbor = NSPoint(x: try XCTUnwrap(buttonFrame()).maxX, y: try XCTUnwrap(window.screen).frame.maxY)
        menu.handleMouseDown(try mouse(.leftMouseDown, at: neighbor, number: 200, global: true))
        XCTAssertNil(menu.panel)
    }

    func testMemoryStatusItemTogglesAfterMenuBarMouseDown() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let menu = MemoryMenuController(workspace: nil, updater: AppUpdater(),
                                        preferences: MemoryPreferences(defaults: defaults),
                                        readSystem: { MemoryFixture.system })
        menu.start()
        defer { menu.stop() }
        let button = try XCTUnwrap(menu.item?.button)
        button.performClick(nil)
        let first = try XCTUnwrap(menu.panel)
        XCTAssertTrue(first.isVisible)

        let window = try XCTUnwrap(button.window)
        window.layoutIfNeeded()
        let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let screenPoint = window.convertPoint(toScreen: center)
        func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, number: Int) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: type == .leftMouseDown ? 0 : window.windowNumber, context: nil,
                eventNumber: number, clickCount: 1, pressure: 1))
        }

        // Model the system menu bar reporting the press before AppKit
        // delivers it to our status button. Only the button toggles.
        let press = try mouseEvent(.leftMouseDown, at: screenPoint, number: 1)
        XCTAssertNil(press.window)
        menu.handleMouseDown(press)
        XCTAssertTrue(menu.panel === first)
        button.performClick(nil)
        await Task.yield()
        XCTAssertNil(menu.panel)
        XCTAssertFalse(first.isVisible)

        button.performClick(nil)
        let reopened = try XCTUnwrap(menu.panel)
        XCTAssertFalse(reopened === first)
        XCTAssertTrue(reopened.isVisible)

        // A queued geometry update from the old view must not resize its replacement.
        let frame = reopened.frame
        menu.resize(first, to: 100)
        XCTAssertEqual(reopened.frame, frame)

        let outside = NSPoint(x: window.frame.minX - 1, y: screenPoint.y)
        menu.handleMouseDown(try mouseEvent(.leftMouseDown, at: outside, number: 2))
        XCTAssertNil(menu.panel)
        XCTAssertFalse(reopened.isVisible)

        // A distinct click opens immediately. If the global monitor sees a
        // press outside a stale frame, the matching button action must not reopen it.
        for number in [3, 5, 7] {
            menu.handleStatusClick(button, event: try mouseEvent(.leftMouseUp, at: center, number: number))
            let visible = try XCTUnwrap(menu.panel)
            XCTAssertTrue(visible.isVisible)
            menu.handleMouseDown(try mouseEvent(.leftMouseDown, at: outside, number: number + 1))
            menu.handleStatusClick(button, event: try mouseEvent(.leftMouseUp, at: center, number: number + 1))
            XCTAssertNil(menu.panel)
            XCTAssertFalse(visible.isVisible)
        }
    }

    func testMemoryStatusItemPanelAndPreferences() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let workspace = try Workspace(database: root.appending(path: "menu.sqlite"),
                                      modelStorage: .init(override: root), runtime: NativeRuntime(),
                                      readPressure: { .normal })
        removeFixture(root, afterClosing: workspace)
        let preferences = MemoryPreferences(defaults: defaults)
        preferences.options.theme = .dark
        var vm = MemoryFixture.system
        let menu = MemoryMenuController(workspace: workspace, updater: AppUpdater(),
                                        preferences: preferences, readSystem: { vm })
        menu.start()
        defer { menu.stop() }
        let button = try XCTUnwrap(menu.item?.button)
        XCTAssertTrue(button.image?.isTemplate == true)
        XCTAssertFalse(button.toolTip?.contains("Muse") == true)

        func waitFor(_ note: String, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !ready() && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(ready(), note)
        }
        func press(_ key: String, code: UInt16, flags: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: menu.panel?.windowNumber ?? 0,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            menu.panel?.sendEvent(event)
        }

        button.performClick(nil)
        let panel = try XCTUnwrap(menu.panel)
        XCTAssertTrue(panel.isVisible)
        let screen = try XCTUnwrap(panel.screen)
        XCTAssertTrue(screen.visibleFrame.contains(panel.frame), "Initial panel frame \(panel.frame)")
        XCTAssertFalse(menu.showingDetails)
        try await capture(panel, name: "menu-idle")
        XCTAssertTrue(menu.markdown.hasPrefix("# Hancho "))
        XCTAssertTrue(menu.markdown.contains("**After recovery**"))
        XCTAssertTrue(menu.markdown.contains("**Cached** 3.75 GiB"))
        XCTAssertFalse(menu.markdown.contains("## Unified Memory"))
        try click(NSPoint(x: 292, y: 54), in: panel)
        try await waitFor("Refresh updates the menu") { menu.message == "Updated now" }
        menu.message = nil
        let model = try MemoryFixture.glimmer()
        XCTAssertNil(workspace.beginInference(model.id, operation: "Load"))
        workspace.status = model
        workspace.finishInference()
        try await waitFor("Model load updates the status item") { button.toolTip?.contains("Muse Glimmer") == true }
        try await capture(panel, name: "menu-overview")
        XCTAssertLessThanOrEqual(panel.frame.height, menu.panelLimit)
        XCTAssertTrue(screen.visibleFrame.contains(panel.frame), "Resized panel frame \(panel.frame)")
        let modelCard = try XCTUnwrap(menu.board.cards.first { $0.id == .model })
        let picture = try XCTUnwrap(menu.shareImage(card: modelCard, theme: .dark))
        XCTAssertEqual(picture.width, Int(MemoryPanel.width * 2))

        // The whole Details row, including the pressure summary, expands.
        let disclosure = NSPoint(x: 288, y: 135)
        try click(disclosure, in: panel)
        try await waitFor("Details opens") { menu.showingDetails }
        XCTAssertEqual(MemoryPreferences(defaults: defaults).options.initialTab, .details)
        try await capture(panel, name: "menu-details")
        try assertScrollableMemoryDetails(in: panel)
        try click(NSPoint(x: 292, y: 54), in: panel)
        try await waitFor("Refresh stays visible below scrolling details") { menu.message == "Updated now" }
        menu.message = nil
        XCTAssertTrue(menu.markdown.contains("## Unified Memory"))
        XCTAssertTrue(menu.markdown.contains("**Window**"))
        XCTAssertFalse(menu.markdown.contains("**Wired**"))
        try click(NSPoint(x: 158, y: panel.frame.height - 103), in: panel)
        try await waitFor("Details closes") { !menu.showingDetails }
        XCTAssertEqual(MemoryPreferences(defaults: defaults).options.initialTab, .overview)
        try await capture(panel, name: "menu-collapsed")
        try click(NSPoint(x: 22, y: 135), in: panel)
        try await waitFor("Details reopens") { menu.showingDetails }
        try await capture(panel, name: "menu-expanded")
        try click(NSPoint(x: 229, y: panel.frame.height - 26), in: panel)
        try await waitFor("Clicking toggles all limits to Used") { menu.board.options.amount == .used }
        XCTAssertEqual(menu.board.rows.first(where: { $0.id == .ram })?.value, "28 GiB")
        XCTAssertFalse(menu.markdown.contains("**After recovery**"))
        try await capture(panel, name: "menu-used")
        try click(NSPoint(x: 229, y: panel.frame.height - 26), in: panel)
        try await waitFor("Clicking again restores Left") { menu.board.options.amount == .left }
        try await capture(panel, name: "menu-free")
        try click(NSPoint(x: 306, y: panel.frame.height - 105), in: panel)
        try await waitFor("Customize starts") { menu.customizing }
        try await capture(panel, name: "menu-customize")
        try click(NSPoint(x: 32, y: panel.frame.height - 96), in: panel)
        try await waitFor("Unchecking a reading removes it from the strip") {
            !menu.board.strip.flatMap(\.readings).contains { $0.id == .ram }
        }
        try press("z", code: 6, flags: .command)
        XCTAssertTrue(preferences.layout.pins.contains(.ram))
        try click(NSPoint(x: 232, y: panel.frame.height - 28), in: panel)
        try await waitFor("Customize opens Display directly") { menu.settings == .display }
        try press("\u{1b}", code: 53)
        XCTAssertTrue(menu.customizing)
        try press(",", code: 43, flags: .command)
        XCTAssertEqual(menu.settings, .general)
        try await capture(panel, name: "menu-general")
        preferences.options.theme = .light
        try click(NSPoint(x: 136, y: panel.frame.height - 70), in: panel)
        try await waitFor("Display tab opens") { menu.settings == .display }
        try await capture(panel, name: "menu-display")
        menu.settings = .alerts
        try await capture(panel, name: "menu-alerts")
        menu.settings = .advanced
        try await capture(panel, name: "menu-advanced")
        try press("\u{1b}", code: 53)
        XCTAssertNil(menu.settings)
        XCTAssertTrue(menu.customizing)
        try press("\r", code: 36)
        XCTAssertFalse(menu.customizing)
        try await capture(panel, name: "menu-details-light")
        XCTAssertNotNil(menu.shareImage(card: modelCard, theme: .light))
        menu.expanded.insert(.system)
        menu.refresh()
        var trend = menu.board.sample
        trend.recent = [12, 10, 6, 6, 4, 7, 5, 4].enumerated().map { index, gib in
            .init(date: trend.date.addingTimeInterval(Double(index - 7) * 8), free: UInt64(gib) * MemoryFixture.gib)
        }
        menu.board = MemoryBoard(sample: trend, options: preferences.options, layout: preferences.layout)
        XCTAssertTrue(menu.markdown.contains("**Wired** 3 GiB"))
        XCTAssertTrue(menu.markdown.contains("**Free · 56s**"))
        XCTAssertTrue(menu.markdown.contains("Muse Glimmer"))
        var masked = preferences.options
        masked.maskScreenSharing = true
        menu.board = MemoryBoard(sample: trend, options: masked, layout: preferences.layout)
        XCTAssertFalse(menu.markdown.contains("Muse"))
        try await capture(panel, name: "menu-history")
        menu.expanded.remove(.system)

        // Changing the pressure and fit sample does not touch the native
        // runtime. Deliberately fail the next attempt after releasing Muse.
        workspace.status = nil
        vm.pressure = .warning
        let path = root.appending(path: "Muse Glimmer 1.5 30B.gguf").path
        XCTAssertNil(workspace.beginInference(path, operation: "Load"))
        workspace.finishInference(try XCTUnwrap(try MemoryFixture.rejection().error))
        menu.showingDetails = false
        try await waitFor("Both deficits are displayed") {
            menu.board.rows.contains { $0.id == .metalShortfall } && menu.board.sample.model == nil
        }
        try await capture(panel, name: "menu-failed")
        preferences.options.privacy = true
        try await waitFor("Privacy masks the strip") { button.toolTip == "Hancho" }
        XCTAssertFalse(menu.board.cards.flatMap(\.details).contains { $0.value.contains("Muse") })
        try press("\u{1b}", code: 53)
        XCTAssertNil(menu.panel)
        XCTAssertFalse(panel.isVisible)
        // A notification can open details without replacing the saved disclosure choice.
        menu.show(revealingAlert: true)
        XCTAssertTrue(menu.showingDetails)
        menu.dismiss()
        menu.show()
        XCTAssertFalse(menu.showingDetails)
        menu.showingDetails = true
        menu.dismiss()
        button.performClick(nil)
        XCTAssertTrue(menu.showingDetails)
        XCTAssertFalse(menu.customizing)
        var opened: String?
        menu.openWindow = { opened = $0 }
        let details = try XCTUnwrap(menu.panel)
        try await capture(details, name: "menu-recovery-action")
        try click(NSPoint(x: 203, y: 54), in: details)
        try await waitFor("Recovery opens from Details") { opened == "memory-recovery" && menu.panel == nil }
        menu.show()
        preferences.options.enabled = false
        try await waitFor("Turning off the menu removes the status item") { menu.item == nil && menu.panel == nil }
        XCTAssertTrue(menu.eventLog.lines.isEmpty)
        preferences.options.enabled = true
        try await waitFor("The menu can be restored in Hancho Settings") { menu.item?.button != nil }
        menu.stop()
        XCTAssertNil(menu.item)
        await workspace.shutdown()
    }

    func testMemoryMenuCompactStripVariants() async throws {
        var layout = MemoryLayoutChoice()
        let sample = MemorySample(system: MemoryFixture.system, model: try MemoryFixture.glimmer())
        func strip(_ options: MemoryOptions) -> MemoryStrip {
            MemoryStrip(MemoryBoard(sample: sample, options: options, layout: layout), width: 340)
        }
        let normal = strip(MemoryOptions())
        layout.pins.formUnion([.pressure, .cache, .usage])
        let pairs = strip(MemoryOptions())
        var options = MemoryOptions()
        options.stripStyle = .labels
        layout = MemoryLayoutChoice()
        let labeled = strip(options)
        options.stripStyle = .pairs
        options.priorityOnly = true
        let small = strip(options)
        let strips = [normal, pairs, labeled, small]
        let view = VStack(spacing: 0) {
            ForEach(strips.indices, id: \.self) { index in
                MemoryStripView(strip: strips[index])
                    .frame(width: 356, height: 30)
                    .foregroundStyle(index.isMultiple(of: 2) ? Color.black : .white)
                    .background(index.isMultiple(of: 2) ? .white : Color(white: 0.18))
            }
        }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 356, height: 120),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view)
        window.isReleasedWhenClosed = false
        window.center()
        window.orderFront(nil)
        defer { window.close() }
        try await capture(window, name: "menu-strips")
    }
}
