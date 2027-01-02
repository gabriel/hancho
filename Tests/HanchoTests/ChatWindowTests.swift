import FritzChatCore
import FritzUpdates
import ScreenCaptureKit
import SwiftUI
import XCTest
@testable import Hancho

@MainActor final class ChatWindowTests: XCTestCase {
    private func showWindow(_ window: NSWindow) {
        // A command-line test host can be prohibited from activating its
        // windows. Inactive windows desaturate the native glass controls.
        let takingSnapshots = ProcessInfo.processInfo.environment["HANCHO_SNAPSHOTS"] != nil
        if takingSnapshots && NSApp.activationPolicy() == .prohibited {
            NSApp.setActivationPolicy(.accessory)
            addTeardownBlock { @MainActor in NSApp.setActivationPolicy(.prohibited) }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if takingSnapshots { window.orderFrontRegardless() }
    }

    func testIdleMemoryPopoverSharesPanelAndRemembersDetails() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = root.appending(path: "memory.sqlite")
        let workspace = try Workspace(database: database, modelStorage: .init(override: root), runtime: NativeRuntime())
        removeFixture(root, afterClosing: workspace)
        var openedRecovery = false
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let menu = MemoryMenuController(workspace: workspace, updater: AppUpdater(),
                                        preferences: MemoryPreferences(defaults: defaults),
                                        readSystem: { MemoryFixture.system })
        menu.openWindow = { openedRecovery = $0 == "memory-recovery" }
        menu.start()
        defer { menu.stop() }
        let window = chatWindow(workspace, menu: menu)
        window.appearance = NSAppearance(named: .darkAqua)
        showWindow(window)
        defer { close(window) }
        try await capture(window, name: "memory-toolbar")
        try assertCompactMemoryButton(in: window)

        let items = try XCTUnwrap(window.toolbar?.visibleItems)
        XCTAssertTrue(items.contains { $0.label == "Models" })
        let popover = try await openMemoryPopover(window)
        try await capture(popover, name: "memory-status", afterDisclosure: true)
        XCTAssertTrue(popover === menu.panel)
        XCTAssertEqual(popover.frame.width, MemoryPanel.width, accuracy: 1)
        let trailing = window.frame.maxX - popover.frame.maxX
        window.setContentSize(NSSize(width: 820, height: 700))
        try await waitUntil { abs(window.frame.maxX - popover.frame.maxX - trailing) <= 1 }
        XCTAssertEqual(window.frame.maxX - popover.frame.maxX, trailing, accuracy: 1)
        let summaryHeight = popover.frame.height
        XCTAssertLessThan(summaryHeight, 300)
        XCTAssertFalse(menu.showingDetails)
        try toggleMemoryDetails(in: popover, expanded: false)
        try await capture(popover, name: "memory-details", afterDisclosure: true)
        XCTAssertGreaterThan(popover.frame.height, summaryHeight)
        XCTAssertTrue(menu.showingDetails)
        let button = try XCTUnwrap(window.toolbar?.visibleItems?.last?.view)
        try click(button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil), in: window)
        try await waitUntil { !popover.isVisible }
        XCTAssertNil(menu.panel)
        XCTAssertNil(popover.parent)
        let reopened = try await openMemoryPopover(window)
        try await capture(reopened, name: "memory-reopened", afterDisclosure: true)
        XCTAssertGreaterThan(reopened.frame.height, summaryHeight)
        XCTAssertTrue(menu.showingDetails)

        // Switching entry points should leave just one panel with the
        // same disclosure state, even if the old panel hasn't deallocated.
        let status = try XCTUnwrap(menu.item?.button)
        status.performClick(nil)
        let standalone = try XCTUnwrap(menu.panel)
        XCTAssertTrue(standalone.isVisible)
        XCTAssertNil(standalone.parent)
        XCTAssertFalse(reopened.isVisible)
        XCTAssertTrue(menu.showingDetails)
        let returned = try await openMemoryPopover(window)
        try await capture(returned, name: "memory-returned", afterDisclosure: true)
        XCTAssertFalse(standalone.isVisible)
        XCTAssertTrue(menu.showingDetails)
        try toggleMemoryDetails(in: returned, expanded: true)
        try await capture(returned, name: "memory-collapsed", afterDisclosure: true)
        XCTAssertEqual(returned.frame.height, summaryHeight, accuracy: 1)
        XCTAssertFalse(menu.showingDetails)
        try click(NSPoint(x: 203, y: 54), in: returned)
        try await waitUntil { openedRecovery && !returned.isVisible }
        XCTAssertTrue(openedRecovery)
        XCTAssertFalse(returned.isVisible)
        XCTAssertTrue(window.isVisible)
        await workspace.shutdown()
    }

    func testMemoryPopoverKeepsLoadBesideThePickerBeforeAndAfterSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let workspace = try Workspace(database: root.appending(path: "model.sqlite"),
                                      modelStorage: .init(override: root), runtime: NativeRuntime(),
                                      readPressure: { .normal })
        removeFixture(root, afterClosing: workspace)
        let file = root.appending(path: "Example.gguf")
        try TinyModel.write(to: file)
        workspace.openFile(file, for: nil)
        await workspace.task?.value
        XCTAssertTrue(workspace.installed.contains(file.path))

        let menu = MemoryMenuController(workspace: workspace, updater: AppUpdater(),
                                        preferences: MemoryPreferences(defaults: defaults),
                                        readSystem: { MemoryFixture.system })
        let window = chatWindow(workspace, menu: menu)
        window.appearance = NSAppearance(named: .darkAqua)
        showWindow(window)
        defer { close(window) }
        try await capture(window, name: "memory-before-selection")
        let popover = try await openMemoryPopover(window)
        try await capture(popover, name: "memory-load-disabled", afterDisclosure: true)
        let action = NSPoint(x: MemoryPanel.width - 40, y: 90)
        XCTAssertNil(menu.modelSelection)
        // The dropdown used to fill the empty selection's entire row.
        try click(action, in: popover)
        try await capture(popover, name: "memory-load-inactive", afterDisclosure: true)
        XCTAssertFalse(menu.pickingModel)
        XCTAssertNil(workspace.status)

        try click(NSPoint(x: 170, y: action.y), in: popover)
        try await capture(popover, name: "memory-model-picker", afterDisclosure: true)
        XCTAssertTrue(menu.pickingModel)
        try click(NSPoint(x: 170, y: popover.frame.height - 66), in: popover)
        try await capture(popover, name: "memory-load", afterDisclosure: true)
        XCTAssertEqual(menu.modelSelection, file.path)
        XCTAssertNil(workspace.status)
        let unloadedHeight = popover.frame.height
        try click(action, in: popover)
        try await waitUntil { workspace.busy || workspace.status != nil }
        await workspace.task?.value
        try await capture(popover, name: "memory-unload", afterDisclosure: true)
        XCTAssertEqual(workspace.status?.id, file.path)
        XCTAssertEqual(workspace.status?.phase, .loaded)
        try click(action, in: popover)
        try await waitUntil { workspace.status == nil && !workspace.busy }
        // Unloading removes the model readings and shrinks the popover. Let
        // the toolbar finish that transition before removing its host.
        try await capture(popover, name: "memory-reload", afterDisclosure: true)
        XCTAssertEqual(popover.frame.height, unloadedHeight, accuracy: 1)
        XCTAssertNil(workspace.status)
        XCTAssertFalse(workspace.busy)
        XCTAssertEqual(menu.modelSelection, file.path)
        XCTAssertNil(workspace.history.chat.model)
        popover.makeFirstResponder(nil)
        menu.stop()
        try await waitUntil { !popover.isVisible && popover.parent == nil }
        XCTAssertFalse(popover.isVisible)
        await workspace.shutdown()
    }

    func testMemoryPopoverRetainsARejectedFitThenShowsTheNextAllocation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = root.appending(path: "stats.sqlite")
        let workspace = try Workspace(database: database, modelStorage: .init(override: root),
                                      runtime: NativeRuntime(), readPressure: { .normal })
        removeFixture(root, afterClosing: workspace)
        let model = root.appending(path: "Muse Glimmer 1.5 30B (30B-UD-IQ3-XXS).gguf").path
        let rejected = try JSONDecoder().decode(ModelEvent.self, from: Data("""
            {"type":"error","message":"Insufficient unified memory","memoryFailure":{"reason":"system","fit":{
              "systemBytes":13366328320,"systemLimitBytes":11932139520,"metalBytes":12594124800,
              "metalLimitBytes":14301773824,"transferBytes":0,"contextTokens":4096,
              "minimumContextTokens":4096,"targetContextTokens":32768,
              "microbatchTokens":128,"quantized":true,"pageable":true,"expandedMetal":false}}}
            """.utf8))
        XCTAssertNil(workspace.beginInference(model, operation: "Send"))
        workspace.finishInference(try XCTUnwrap(rejected.error))
        workspace.dismissError()
        XCTAssertNil(workspace.status)
        XCTAssertEqual(workspace.memoryAttempt?.failure?.shortfallBytes, 1_434_188_800)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let preferences = MemoryPreferences(defaults: defaults)
        preferences.options.enabled = false
        let menu = MemoryMenuController(workspace: workspace, updater: AppUpdater(), preferences: preferences)
        let window = chatWindow(workspace, menu: menu)
        window.appearance = NSAppearance(named: .darkAqua)
        showWindow(window)
        defer { if window.contentViewController != nil { close(window) } }
        try await Task.sleep(for: .milliseconds(160))
        let popover = try await openMemoryPopover(window)
        try await capture(popover, name: "memory-shortfall", afterDisclosure: true)
        let shortfallHeight = popover.frame.height
        try toggleMemoryDetails(in: popover, expanded: false)
        try await capture(popover, name: "memory-shortfall-details", afterDisclosure: true)
        XCTAssertGreaterThan(popover.frame.height, shortfallHeight)
        try assertScrollableMemoryDetails(in: popover)
        try toggleMemoryDetails(in: popover, expanded: true)
        let failure = try XCTUnwrap(workspace.memoryAttempt?.failure)
        XCTAssertEqual(failure.reason, .system)
        XCTAssertEqual(failure.fit?.contextTokens, 4096)
        XCTAssertEqual(failure.fit?.targetContextTokens, 32_768)
        XCTAssertEqual(failure.fit?.microbatchTokens, 128)
        XCTAssertEqual(failure.fit?.quantized, true)

        // Replay a larger model's measured rejection. Both budgets were
        // exceeded by the same candidate, even though the banner reports one.
        let larger = root.appending(path: "Qwen 4 35B (3B-IQ3-XXS).gguf").path
        let overlap = try JSONDecoder().decode(ModelEvent.self, from: Data("""
            {"type":"error","message":"Insufficient unified memory","memoryFailure":{"reason":"system","fit":{
              "systemBytes":16168300608,"systemLimitBytes":11978522624,"metalBytes":15622354720,
              "metalLimitBytes":14301773824,"transferBytes":0,"contextTokens":4096,
              "microbatchTokens":128,"quantized":true,"pageable":true,"expandedMetal":false}}}
            """.utf8))
        XCTAssertNil(workspace.beginInference(larger, operation: "Send"))
        workspace.finishInference(try XCTUnwrap(overlap.error))
        XCTAssertEqual(workspace.memoryAttempt?.modelName, "Qwen 4 35B (3B-IQ3-XXS)")
        XCTAssertEqual(workspace.memoryAttempt?.failure?.shortfallBytes, 4_189_777_984)
        try await capture(popover, name: "memory-overlap", afterDisclosure: true)

        // While the popover is open, a new request must replace the failed
        // estimate with live allocation and use, including any transient warning.
        XCTAssertNil(workspace.beginInference(model, operation: "Load"))
        workspace.observeLoad(ModelEvent(type: .loading, fraction: 0.52), model: model)
        XCTAssertNil(workspace.memoryAttempt?.failure)
        try await capture(popover, name: "memory-loading")
        let progress = try XCTUnwrap(menu.board.rows.first { $0.id == .buffers })
        XCTAssertEqual(progress.fraction, 0.52)
        XCTAssertEqual(progress.compact, "52%")
        XCTAssertEqual(menu.board.chatStrip.groups.first { $0.symbol == "arrow.down.circle" }?.columns, [["52%"]])
        XCTAssertFalse(menu.board.chatStrip.groups.contains { $0.symbol == "square.stack.3d.up" })
        try await capture(window, name: "memory-toolbar-loading")
        workspace.observeLoad(ModelEvent(type: .loading, fraction: 1), model: model)
        try await waitUntil { menu.board.sample.model?.loadProgress == 1 }
        XCTAssertEqual(menu.board.rows.first { $0.id == .buffers }?.value, "Preparing context…")
        workspace.memoryPressureChanged(.warning)
        let loaded = try JSONDecoder().decode(ModelEvent.self, from: Data("""
            {"type":"loaded","modelMemory":{"weightBytes":13111281664,"contextBytes":141852672,
              "computeBytes":126393344,"mappedBytes":0,"contextTokens":4864,"allocatedTokens":4864,
              "batchTokens":512,"microbatchTokens":128,"quantized":true,"fit":{
              "systemBytes":13388447744,"systemLimitBytes":15933440000,"metalBytes":12615000000,
              "metalLimitBytes":14301773824,"transferBytes":0,"contextTokens":4664,
              "microbatchTokens":128,"quantized":true,"pageable":true,"expandedMetal":false}}}
            """.utf8))
        workspace.observeLoad(loaded, model: model)
        workspace.status?.lastUsage = LocalModelUsage(inputTokens: 2656, cachedInputTokens: 2614, outputTokens: 152)
        workspace.finishInference()
        try await capture(window, name: "memory-toolbar-loaded")
        XCTAssertNil(menu.item)
        XCTAssertEqual(menu.board.chatStrip.groups.map(\.symbol), ["memorychip", "cpu", "square.stack.3d.up"])
        let toolbar = try XCTUnwrap(window.toolbar?.visibleItems)
        XCTAssertTrue(toolbar.contains { $0.label == "Models" })
        let button = try XCTUnwrap(toolbar.last?.view)
        XCTAssertGreaterThan(button.bounds.width, 110)
        XCTAssertLessThan(button.bounds.width, 300)
        XCTAssertTrue(popover.isVisible)
        workspace.status?.phase = .running
        try await waitUntil { menu.board.sample.model?.phase == .running }
        XCTAssertTrue(menu.board.chatStrip.spoken.contains("Running"))
        try await capture(popover, name: "memory-context-summary", afterDisclosure: true)
        let contextHeight = popover.frame.height
        try toggleMemoryDetails(in: popover, expanded: false)
        try await capture(popover, name: "memory-context", afterDisclosure: true)
        XCTAssertGreaterThan(popover.frame.height, contextHeight)
        try assertScrollableMemoryDetails(in: popover)
        XCTAssertTrue(menu.showingDetails)
        workspace.status?.phase = .loaded
        XCTAssertEqual(workspace.memoryAttempt?.peakPressure, .warning)
        XCTAssertEqual(workspace.memoryAttempt?.outcome, "Loaded")
        XCTAssertEqual(workspace.status?.memory?.extraContextTokens, 200)
        XCTAssertEqual(workspace.status?.lastUsage?.cachedInputTokens, 2614)

        // Replay Muse's 32K fit with the reported free and cached memory.
        // A deliberate expansion and block padding must stay distinct.
        let expanded = try JSONDecoder().decode(ModelEvent.self, from: Data("""
            {"type":"loaded","modelMemory":{"weightBytes":13111281664,"contextBytes":931201024,
              "computeBytes":164279296,"mappedBytes":0,"contextTokens":32768,"allocatedTokens":32768,
              "batchTokens":512,"microbatchTokens":128,"quantized":true,"fit":{
              "systemBytes":14206761984,"systemLimitBytes":18253611008,"metalBytes":13419878400,
              "metalLimitBytes":19327352832,"transferBytes":0,"contextTokens":32768,
              "microbatchTokens":128,"quantized":true,"pageable":true,"expandedMetal":false,
              "minimumContextTokens":4096,"targetContextTokens":32768,"checkedAfterLoad":true,
              "contextSystemLimitBytes":2319282339,"contextMetalLimitBytes":6972538880}}}
            """.utf8))
        XCTAssertNil(workspace.beginInference(model, operation: "Load"))
        workspace.observeLoad(ModelEvent(type: .loading, fraction: 1), model: model)
        workspace.observeLoad(expanded, model: model)
        workspace.finishInference()
        try await capture(popover, name: "memory-expanded", afterDisclosure: true)
        XCTAssertEqual(workspace.status?.memory?.contextTokens, 32_768)
        XCTAssertEqual(workspace.status?.memory?.fit?.minimumContextTokens, 4096)
        XCTAssertEqual(workspace.status?.memory?.extraContextTokens, 0)
        XCTAssertNil(workspace.status?.lastUsage)
        XCTAssertEqual(workspace.contextFits[model]?.quantized, 32_768)

        let smaller = try JSONDecoder().decode(ModelEvent.self, from: Data("""
            {"type":"loaded","modelMemory":{"weightBytes":13111281664,"contextBytes":120127488,
              "computeBytes":134919168,"mappedBytes":0,"contextTokens":4096,"allocatedTokens":4096,
              "batchTokens":512,"microbatchTokens":128,"quantized":true,
              "previousContextTokens":32768,"previousBufferBytes":14206761984}}
            """.utf8))
        workspace.status?.memory = smaller.modelMemory
        try await capture(popover, name: "memory-idle-shrink", afterDisclosure: true)
        let grown = try JSONDecoder().decode(ModelEvent.self, from: Data("""
            {"type":"loaded","modelMemory":{"weightBytes":13111281664,"contextBytes":931201024,
              "computeBytes":164279296,"mappedBytes":0,"contextTokens":32768,"allocatedTokens":32768,
              "batchTokens":512,"microbatchTokens":128,"quantized":true,
              "previousContextTokens":4096,"previousBufferBytes":13366328320,"fit":{
              "systemBytes":1095480320,"systemLimitBytes":1178431651,"metalBytes":1065064448,
              "metalLimitBytes":6733228032,"transferBytes":67108864,"contextTokens":32768,
              "microbatchTokens":128,"quantized":true,"pageable":false,"expandedMetal":false,
              "minimumContextTokens":5120,"targetContextTokens":32768}}}
            """.utf8))
        workspace.status?.memory = grown.modelMemory
        try await capture(popover, name: "memory-idle-growth", afterDisclosure: true)
        workspace.status?.memory = expanded.modelMemory

        // Keep the cards scrollable while the context changes.
        try await capture(popover, name: "memory-system", afterDisclosure: true)
        try assertScrollableMemoryDetails(in: popover)
        XCTAssertEqual(menu.board.chatStrip.groups.last?.columns, [["32K"]])
        preferences.options.privacy = true
        try await waitUntil { menu.board.chatStrip.groups.isEmpty }
        XCTAssertEqual(menu.board.chatStrip.spoken, "Hancho")
        preferences.options.privacy = false
        workspace.memoryPressureChanged(.critical)
        await workspace.task?.value
        XCTAssertNil(workspace.status)
        XCTAssertEqual(workspace.memoryAttempt?.peakPressure, .critical)
        XCTAssertEqual(workspace.memoryAttempt?.outcome, "Released")
        XCTAssertNil(workspace.memoryAttempt?.failure)
        try await capture(popover, name: "memory-released", afterDisclosure: true)
        XCTAssertTrue(popover.isVisible)
        try assertCompactMemoryButton(in: window)
        XCTAssertNil(menu.board.sample.model)
        XCTAssertNil(menu.item)
        close(window)
        XCTAssertNil(menu.panel)
        XCTAssertNil(popover.parent)
        XCTAssertFalse(popover.isVisible)
        await workspace.shutdown()
    }

    private func assertCompactMemoryButton(in window: NSWindow, file: StaticString = #filePath, line: UInt = #line) throws {
        let status = try XCTUnwrap(window.toolbar?.visibleItems?.last?.view, file: file, line: line)
        // Allow room for three digits and toolbar padding, even with a long model name.
        XCTAssertLessThan(status.bounds.width, 110, file: file, line: line)
    }

    func assertScrollableMemoryDetails(in popover: NSWindow, file: StaticString = #filePath, line: UInt = #line) throws {
        let content = try XCTUnwrap(popover.contentView, file: file, line: line)
        let scroll = try XCTUnwrap(find(NSScrollView.self, in: content), file: file, line: line)
        let document = try XCTUnwrap(scroll.documentView, file: file, line: line)
        XCTAssertGreaterThan(scroll.contentView.bounds.height, 200, file: file, line: line)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height, file: file, line: line)
        XCTAssertLessThanOrEqual(popover.frame.height, MemoryPanel.maximumHeight, file: file, line: line)
    }

    private func toggleMemoryDetails(in popover: NSWindow, expanded: Bool) throws {
        let y = expanded ? popover.frame.height - 105 : 137
        try click(NSPoint(x: 76, y: y), in: popover)
    }

    private func openMemoryPopover(_ window: NSWindow) async throws -> NSWindow {
        let status = try XCTUnwrap(window.toolbar?.visibleItems?.last?.view)
        try click(status.convert(NSPoint(x: status.bounds.midX, y: status.bounds.midY), to: nil), in: window)
        let deadline = ContinuousClock.now + .seconds(2)
        while window.childWindows?.contains(where: \.isVisible) != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(window.childWindows?.first(where: \.isVisible))
    }

    // Mirror the Settings scene's hidden title bar when hosting fixture data.
    private func settingsWindow(_ host: NSHostingController<HanchoSettings>) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 500),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.center()
        return window
    }

    func testSettingsCommandPlacesWindowControlsOverTheNativeSidebar() async throws {
        // Exercise the app's actual Settings scene as well as the fixture windows.
        let menu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu)
        let index = try XCTUnwrap(menu.items.firstIndex {
            $0.keyEquivalent == "," && $0.keyEquivalentModifierMask.contains(.command)
        })
        menu.performActionForItem(at: index)
        func settingsSidebar() -> NSTableView? {
            for window in NSApp.windows where window.isVisible {
                guard let content = window.contentView, let split = find(NSSplitView.self, in: content),
                      let column = split.arrangedSubviews.first,
                      let table = find(NSTableView.self, in: column), table.numberOfRows == 6 else { continue }
                return table
            }
            return nil
        }
        try await waitUntil { settingsSidebar() != nil }
        let sidebar = try XCTUnwrap(settingsSidebar())
        let window = try XCTUnwrap(sidebar.window)
        let frame = window.frame
        let appearance = window.appearance
        defer {
            window.appearance = appearance
            window.setFrame(frame, display: false)
            window.close()
        }
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 640, height: 400))
        sidebar.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
        try await capture(window, name: "settings-command")
        XCTAssertEqual(sidebar.selectedRow, 4)
        XCTAssertTrue(window.styleMask.contains([.fullSizeContentView, .resizable]))
        XCTAssertEqual(window.titleVisibility, .hidden)
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let control = close.convert(close.bounds, to: nil)
        let split = try XCTUnwrap(find(NSSplitView.self, in: try XCTUnwrap(window.contentView)))
        let column = try XCTUnwrap(split.arrangedSubviews.first)
        XCTAssertTrue(column.convert(column.bounds, to: nil).contains(NSPoint(x: control.midX, y: control.midY)))
        XCTAssertLessThanOrEqual(sidebar.convert(sidebar.rect(ofRow: 0), to: nil).maxY, control.minY)
    }

    func testAppearanceOverrideUpdatesOpenWindowsAndReturnsToSystem() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "appearance")
        defer { defaults.set(previous, forKey: "appearance") }

        let settings = NSHostingController(rootView: HanchoSettings(updater: AppUpdater(), workspace: nil))
        let window = settingsWindow(settings)
        window.setContentSize(NSSize(width: 640, height: 400))
        window.makeKeyAndOrderFront(nil)
        defer { close(window) }

        for (choice, expected) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            defaults.set(choice, forKey: "appearance")
            try await waitUntil { NSApp.appearance?.name == expected }
            XCTAssertEqual(NSApp.appearance?.name, expected)
            XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), expected)
        }
        defaults.set("system", forKey: "appearance")
        try await waitUntil { NSApp.appearance == nil }
        XCTAssertNil(NSApp.appearance)
    }

    func testThemeFillsAreOpaqueInBothAppearances() {
        var environment = EnvironmentValues()
        for scheme in [ColorScheme.light, .dark] {
            environment.colorScheme = scheme
            let fills = HanchoTheme.allCases.map { $0.chatBackground(in: scheme).resolve(in: environment) }
            XCTAssertTrue(fills.allSatisfy { $0.opacity == 1 })
            XCTAssertEqual(Set(fills).count, HanchoTheme.allCases.count)
        }
    }

    func testNewChatArchivesTheDraftAndSettingsShowsTheArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = try Workspace(database: root.appending(path: "archive.sqlite"),
                                      modelStorage: .init(override: root), runtime: NativeRuntime())
        removeFixture(root, afterClosing: workspace)
        let window = chatWindow(workspace)
        window.appearance = NSAppearance(named: .aqua)
        window.makeKeyAndOrderFront(nil)
        defer { close(window) }
        try await capture(window, name: "onboarding")
        let content = try XCTUnwrap(window.contentView)
        try assertHiddenChatSidebar(in: content)
        XCTAssertEqual(window.title, "Hancho")
        let first = workspace.history.chat.id
        workspace.editDraft("What should I take on a short hike?", chat: first)
        let newChat = try XCTUnwrap(window.toolbar?.visibleItems?.first { $0.label == "New Chat" }?.view)
        try click(newChat.convert(NSPoint(x: newChat.bounds.midX, y: newChat.bounds.midY), to: nil), in: window)
        try await capture(window, name: "new-chat")
        XCTAssertNotEqual(workspace.history.chat.id, first)
        XCTAssertTrue(workspace.history.draft.isEmpty)
        XCTAssertEqual(workspace.history.archived.map(\.id), [first])

        workspace.editDraft("Help me plan a weekend in the mountains", chat: workspace.history.chat.id)
        workspace.newChat()
        let updater = AppUpdater()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let menu = MemoryMenuController(workspace: workspace, updater: updater,
                                        preferences: MemoryPreferences(defaults: defaults))
        let settings = NSHostingController(rootView: HanchoSettings(updater: updater, workspace: workspace, menu: menu))
        let panel = settingsWindow(settings)
        panel.setContentSize(NSSize(width: 720, height: 500))
        showWindow(panel)
        defer { close(panel) }
        try await capture(panel, name: "settings-general")
        let split = try XCTUnwrap(find(NSSplitView.self, in: settings.view))
        let sidebar = try XCTUnwrap(find(NSTableView.self, in: try XCTUnwrap(split.arrangedSubviews.first)))
        XCTAssertEqual(sidebar.numberOfRows, 6)
        XCTAssertEqual(sidebar.selectedRow, 0)
        sidebar.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try await capture(panel, name: "settings-models")
        XCTAssertEqual(sidebar.selectedRow, 1)
        sidebar.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        try await capture(panel, name: "settings-api-off")
        XCTAssertEqual(sidebar.selectedRow, 2)
        sidebar.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        try await capture(panel, name: "settings-archive")
        XCTAssertEqual(sidebar.selectedRow, 3)
        XCTAssertEqual(settings.view.bounds.width, 720, accuracy: 1)
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.setContentSize(NSSize(width: 640, height: 400))
        try await capture(panel, name: "settings-archive-dark")
        try assertMinimumSettingsLayout(settings.view)
        XCTAssertTrue(workspace.restoreChat(first))
        XCTAssertEqual(workspace.history.draft, "What should I take on a short hike?")
        workspace.deleteArchivedChat(try XCTUnwrap(workspace.history.archived.first?.id))
        try await capture(panel, name: "settings-archive-empty")
        sidebar.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
        try await capture(panel, name: "settings-menu-bar")
        XCTAssertEqual(sidebar.selectedRow, 4)
        try assertMinimumSettingsLayout(settings.view)
        XCTAssertEqual(menu.preferences.options.stripStyle, .stacked)
        // Click the previews at the minimum width and verify both choices persist.
        let top = try settingsFormTop(in: split)
        try click(NSPoint(x: 580, y: top - 200), in: panel)
        try await waitUntil { menu.preferences.options.stripStyle == .compact }
        XCTAssertEqual(MemoryPreferences(defaults: defaults).options.stripStyle, .compact)
        try click(NSPoint(x: 580, y: top - 242), in: panel)
        try await waitUntil { menu.preferences.options.stripStyle == .stacked }
        XCTAssertEqual(MemoryPreferences(defaults: defaults).options.stripStyle, .stacked)
        panel.appearance = NSAppearance(named: .aqua)
        panel.setContentSize(NSSize(width: 720, height: 500))
        try await capture(panel, name: "settings-menu-bar-light")
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.setContentSize(NSSize(width: 640, height: 400))
        sidebar.selectRowIndexes(IndexSet(integer: 5), byExtendingSelection: false)
        try await capture(panel, name: "settings-updates")
        XCTAssertEqual(sidebar.selectedRow, 5)
        await workspace.shutdown()
    }

    func testLocalAPISettingsShowTheResidentModelAndClientsAtBothWidths() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let codex = CodexSettings(directory: root.appending(path: "codex"), command: root.appending(path: "Hancho"))
        let api = LocalAPI(port: 0, codex: codex)
        let workspace = try Workspace(database: root.appending(path: "api.sqlite"),
                                      modelStorage: .init(override: root), runtime: NativeRuntime(api: api),
                                      readPressure: { .normal })
        removeFixture(root, afterClosing: workspace)
        let file = root.appending(path: "Test model.gguf")
        try TinyModel.write(to: file, contextLength: 4096, toolCalling: true)
        workspace.openFile(file, for: workspace.modelTarget)
        await workspace.task?.value
        workspace.toggle(file.path)
        await workspace.task?.value
        _ = try await api.createKey(label: "Local editor")
        await api.enable()
        XCTAssertTrue(api.running)
        XCTAssertNotNil(api.modelID)
        let settings = NSHostingController(rootView: HanchoSettings(updater: AppUpdater(), workspace: workspace))
        let panel = settingsWindow(settings)
        panel.appearance = NSAppearance(named: .aqua)
        panel.setContentSize(NSSize(width: 720, height: 560))
        showWindow(panel)
        defer { close(panel) }
        try await Task.sleep(for: .milliseconds(180))
        let split = try XCTUnwrap(find(NSSplitView.self, in: settings.view))
        let sidebar = try XCTUnwrap(find(NSTableView.self, in: try XCTUnwrap(split.arrangedSubviews.first)))
        sidebar.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        try await capture(panel, name: "settings-api")
        XCTAssertEqual(sidebar.selectedRow, 2)
        XCTAssertNil(api.codexClient)
        let connect = NSPoint(x: panel.frame.width - 96, y: try settingsFormTop(in: split) - 222)
        try click(connect, in: panel)
        let deadline = ContinuousClock.now + .seconds(3)
        while !api.codexConfigured, api.error == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(api.codexConfigured, api.error ?? "")
        try await capture(panel, name: "settings-api-codex")
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.setContentSize(NSSize(width: 640, height: 400))
        try await capture(panel, name: "settings-api-dark")
        try assertMinimumSettingsLayout(settings.view)
        let profile = codex.directory.appending(path: "hancho.config.toml")
        try FileManager.default.removeItem(at: profile)
        await api.refreshKeys()
        XCTAssertFalse(api.codexConfigured)
        try await capture(panel, name: "settings-api-repair")
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
        await api.repairCodex()
        await api.testCodex()
        XCTAssertEqual(api.codexCheck, "Connection verified.", api.error ?? "")
        await workspace.shutdown()
    }

    func testSingleConversationStaysVisibleAtMinimumWidth() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "example.sqlite")
        let db = try ChatDatabase(url: url)
        let chat = try db.history().chat
        try db.begin("What should I take on a short hike?", chat: chat.id)
        let turn = try XCTUnwrap(db.history().turns.first)
        try db.finish(turn.id, response: """
            ## What to pack for a short hike

            Pack **water**, a snack, a map and an extra layer. Check the forecast before leaving.
            """, outcome: .complete, error: nil)
        try db.begin("Any ideas for an easy trail lunch?", chat: chat.id)
        let followup = try XCTUnwrap(db.history().turns.last)
        try db.finish(followup.id, response: """
            Try a **hummus wrap** with a few crunchy extras.

            - Spread hummus over a tortilla.
            - Add cucumber, carrots and roasted peppers.
            - Roll it up and pack an apple on the side.
            """, outcome: .complete, error: nil)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = try Workspace(database: url, modelStorage: .init(defaults: defaults, defaultDirectory: root),
                                      runtime: NativeRuntime())
        let window = chatWindow(workspace, defaults: defaults)
        let host = try XCTUnwrap(window.contentView)
        window.appearance = NSAppearance(named: .aqua)
        showWindow(window)
        defer { close(window) }
        try assertHiddenChatSidebar(in: host, attemptToggle: true)
        let glimmer = try XCTUnwrap(workspace.models.first { $0.id == "gguf-918bf98a2073289d" })
        try TinyModel.write(to: glimmer.url(in: root))
        workspace.refreshModels()
        workspace.selectModel(glimmer.id)
        XCTAssertEqual(workspace.history.turns.count, 2)
        XCTAssertEqual(workspace.history.chat.model, glimmer.id)
        XCTAssertEqual(workspace.selectedModel?.displayName, "Muse Glimmer 1.5 30B")
        XCTAssertEqual(workspace.modelName(glimmer.id), "Muse Glimmer 1.5 30B (30B-UD-IQ3-XXS)")
        window.setContentSize(NSSize(width: 900, height: 620))
        try await capture(window, name: "conversation")
        XCTAssertEqual(window.title, "Hancho")
        XCTAssertTrue(try XCTUnwrap(window.toolbar).items.contains { $0.label == "Models" })

        defaults.set("ocean", forKey: "theme")
        try await capture(window, name: "conversation-ocean")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, name: "conversation-ocean-dark")
        defaults.removeObject(forKey: "theme")

        // Exercise truncation separately from the ordinary conversation.
        let model = try XCTUnwrap(workspace.models.max(by: { $0.displayName.count < $1.displayName.count }))
        try TinyModel.write(to: root.appending(path: model.file))
        workspace.refreshModels()
        workspace.selectModel(model.id)
        window.appearance = NSAppearance(named: .darkAqua)
        for width: CGFloat in [940, 900, 560] {
            window.setContentSize(NSSize(width: width, height: width == 940 ? 700 : 440))
            try await capture(window, name: "chat-\(Int(width))")
            try assertHiddenChatSidebar(in: host)
            let transcript = try XCTUnwrap(find(NSScrollView.self, in: host))
            let viewport = transcript.convert(transcript.bounds, to: nil)
            XCTAssertEqual(viewport.maxY, window.frame.height, accuracy: 1)
            XCTAssertEqual(viewport.maxX, width, accuracy: 1)
            XCTAssertEqual(viewport.minY, 0, accuracy: 1)
            XCTAssertEqual(viewport.minX, 0, accuracy: 1)
            if width != 940 {
                // Scroll a Markdown heading under the title at normal and minimum widths.
                let clip = transcript.contentView
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: 80))
                transcript.reflectScrolledClipView(clip)
                try await capture(window, name: width == 560 ? "chat-scrolled" : "chat-scrolled-wide")
                XCTAssertGreaterThan(clip.bounds.minY, 0)
                if width == 900 {
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: 60))
                    transcript.reflectScrolledClipView(clip)
                    try await capture(window, name: "chat-scroll-edge")
                    window.appearance = NSAppearance(named: .aqua)
                    try await capture(window, name: "chat-scrolled-light")
                    window.appearance = NSAppearance(named: .darkAqua)
                }
                XCTAssertEqual(window.titleVisibility, .visible)
                let items = try XCTUnwrap(window.toolbar?.visibleItems)
                XCTAssertTrue(items.contains { $0.label == "New Chat" })
                XCTAssertTrue(items.contains { $0.label == "Models" })
            }
        }
        window.appearance = NSAppearance(named: .aqua)
        window.styleMask.remove(.fullSizeContentView)
        // Local Models owns a separate window and installs a searchable toolbar.
        let models = NSHostingController(rootView: LocalModelsView(workspace: workspace))
        let modelsWindow = NSWindow(contentViewController: models)
        modelsWindow.isReleasedWhenClosed = false
        modelsWindow.animationBehavior = .none
        modelsWindow.title = "Local Models"
        modelsWindow.appearance = window.appearance
        modelsWindow.toolbarStyle = .unified
        modelsWindow.setContentSize(NSSize(width: 900, height: 620))
        modelsWindow.makeKeyAndOrderFront(nil)
        defer { close(modelsWindow) }
        try await capture(modelsWindow, name: "models-installed")
        XCTAssertLessThanOrEqual(models.view.fittingSize.width, 900)
        modelsWindow.orderOut(nil)
        window.contentViewController = nil
        window.toolbar = nil
        window.title = ""
        let picker = LocalModelPicker(workspace: workspace, selection: model.id,
                                      select: { _ in }, configure: {})
        window.contentViewController = NSHostingController(rootView: picker)
        window.setContentSize(NSSize(width: 440, height: 520))
        try await capture(window, name: "picker")
        let pin = try XCTUnwrap(workspace.models.first { !workspace.installed.contains($0.id) })
        let request = SetupRequest(model: pin, target: workspace.modelTarget)
        let dialog = NSHostingController(rootView: ModelSetup(workspace: workspace, request: request))
        window.contentViewController = dialog
        window.setContentSize(dialog.view.fittingSize)
        try await capture(window, name: "setup")
        let updater = AppUpdater()
        XCTAssertFalse(updater.isConfigured, "Local builds must stay off the production update feed")
        let settings = NSHostingController(rootView: HanchoSettings(updater: updater, workspace: workspace))
        window.orderOut(nil)
        let panel = settingsWindow(settings)
        panel.setContentSize(NSSize(width: 720, height: 500))
        panel.appearance = NSAppearance(named: .aqua)
        showWindow(panel)
        defer { close(panel) }
        try await capture(panel, name: "settings-light")
        panel.appearance = NSAppearance(named: .darkAqua)
        let custom = root.appending(path: "Local Models")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        try workspace.setModelsDirectory(custom)
        panel.setContentSize(NSSize(width: 640, height: 400))
        try await capture(panel, name: "settings-general-dark")
        try assertMinimumSettingsLayout(settings.view)
        let split = try XCTUnwrap(find(NSSplitView.self, in: settings.view))
        let sidebar = try XCTUnwrap(find(NSTableView.self, in: try XCTUnwrap(split.arrangedSubviews.first)))
        sidebar.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try await capture(panel, name: "settings-dark")
        try assertMinimumSettingsLayout(settings.view)
        await workspace.shutdown()
    }

    // Measure from the form itself so clicks don't depend on the title bar height.
    private func settingsFormTop(in split: NSSplitView) throws -> CGFloat {
        let detail = try XCTUnwrap(split.arrangedSubviews.last)
        let document = try XCTUnwrap(find(NSScrollView.self, in: detail)?.documentView)
        return document.convert(document.bounds, to: nil).maxY
    }

    // The hosting view's fitting size reflects the ideal 720-point window.
    // At the actual minimum width both panes must fit without clipping.
    private func assertMinimumSettingsLayout(_ view: NSView) throws {
        XCTAssertEqual(view.bounds.width, 640, accuracy: 1)
        let split = try XCTUnwrap(find(NSSplitView.self, in: view))
        let sidebar = try XCTUnwrap(split.arrangedSubviews.first)
        let detail = try XCTUnwrap(split.arrangedSubviews.last)
        XCTAssertGreaterThanOrEqual(sidebar.bounds.width, 174)
        XCTAssertGreaterThanOrEqual(detail.bounds.width, 440)
        XCTAssertEqual(detail.convert(detail.bounds, to: view).maxX, view.bounds.maxX, accuracy: 1)
    }

    func testRecommendedVariantSurvivesShowingAllAndRespectsMemory() async throws {
        let mac = LocalModelHardware(memoryGB: 32, appleSilicon: true, chip: "Apple M2 Pro",
                                     availableMemoryBytes: 20 << 30)
        let (workspace, window, defaults) = try modelsWindow(allVariants: false, hardware: mac) {
            GenerationSpeed($0, on: mac)
        }
        defer { close(window) }
        try await capture(window, name: "recommended")
        let list = try modelList(in: window)
        let files = workspace.models.filter { $0.repository == "unsloth/Qwen4-35B-A3B-GGUF" && !$0.isArchived }
        let names = Set(files.map(\.name))
        let pick = try XCTUnwrap(files.first { $0.quantization == "UD-IQ3_XXS" })
        XCTAssertEqual(try listings(in: list).flatMap { $0 }.filter(names.contains), [pick.name])
        let index = try reveal(pick.name, in: list)
        list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        try await capture(window, name: "recommended-qwen")
        defaults.set(true, forKey: "localModels.showAllVariants")
        try await capture(window, name: "recommended-all", afterDisclosure: true)
        XCTAssertTrue(try listings(in: list).contains { Set($0) == names })
        XCTAssertEqual(try modelName(at: list.selectedRow, in: list), pick.name)
        defaults.set(false, forKey: "localModels.showAllVariants")
        try await capture(window, name: "recommended-restored")
        XCTAssertEqual(try modelName(at: list.selectedRow, in: list), pick.name)
        XCTAssertEqual(list.level(forRow: list.selectedRow), 0)
        let search = try XCTUnwrap(window.toolbar?.items.compactMap { $0 as? NSSearchToolbarItem }.first?.searchField)
        search.stringValue = try XCTUnwrap(files.first { $0.quantization == "UD-Q8_K_XL" }).id
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: search)
        try await capture(window, name: "recommended-none")
        XCTAssertEqual(list.numberOfRows, 0)
        defaults.set(true, forKey: "localModels.showAllVariants")
        try await capture(window, name: "recommended-override")
        XCTAssertEqual(list.numberOfRows, 1)
        XCTAssertEqual(list.selectedRow, -1)
        XCTAssertNil(workspace.transferID)
        await workspace.shutdown()
    }

    func testGlimmerVariantsDiscloseOneRepositoryAndKeepFileSelection() async throws {
        let mac = LocalModelHardware(memoryGB: 32, appleSilicon: true, chip: "Apple M2 Pro")
        let (workspace, window, defaults) = try modelsWindow { GenerationSpeed($0, on: mac) }
        defer { close(window) }
        try await capture(window, name: "variants-list")
        let list = try modelList(in: window)
        let files = workspace.models.filter { $0.repository == "unsloth/Muse-Glimmer-1.5-30B-GGUF" && !$0.isArchived }
        let names = Set(files.map(\.name))
        XCTAssertGreaterThan(names.count, 1)
        let groups = try listings(in: list)
        let index = try XCTUnwrap(groups.firstIndex { Set($0) == names })
        let parent = try XCTUnwrap(list.item(atRow: index))
        XCTAssertFalse(list.isItemExpanded(parent))
        XCTAssertEqual(list.numberOfRows, groups.count)
        list.scrollRowToVisible(index)
        list.expandItem(parent)
        var region = list.rect(ofRow: index)
        region.size.height = list.visibleRect.height
        list.scrollToVisible(region)
        try await capture(window, name: "variants-glimmer", afterDisclosure: true)
        XCTAssertEqual(list.numberOfRows, groups.count + files.count)
        XCTAssertEqual(list.selectedRow, -1)
        let visible = try (1...files.count).map { try modelName(at: index + $0, in: list) }
        XCTAssertEqual(Set(visible), names)
        let target = try XCTUnwrap(files.first { $0.quantization == "UD-IQ3_XXS" })
        let row = try XCTUnwrap(visible.firstIndex(of: target.name)) + index + 1
        list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        try await capture(window, name: "variants-setup")
        XCTAssertEqual(list.numberOfRows, groups.count + files.count + 1)
        defaults.set("Families", forKey: "localModels.layout")
        try await capture(window, name: "variants-families")
        XCTAssertEqual(try modelName(at: list.selectedRow, in: list), target.name)
        XCTAssertEqual(list.level(forRow: list.selectedRow), 3)
        let group = try XCTUnwrap(list.parent(forItem: list.item(atRow: list.selectedRow)))
        list.collapseItem(group)
        try await capture(window, name: "variants-closed", afterDisclosure: true)
        XCTAssertEqual(list.selectedRow, -1)
        XCTAssertFalse(list.isItemExpanded(group))
        XCTAssertNil(workspace.transferID)
        await workspace.shutdown()
    }

    func testLocalModelsExpandInPlaceAndKeepTransfersWhenCollapsed() async throws {
        let (workspace, window, defaults) = try modelsWindow()
        defer { close(window) }
        try await capture(window, name: "models")
        var list = try modelList(in: window)
        let top = try XCTUnwrap(listings(in: list).first?.first)
        let row = try reveal(top, in: list)
        let count = list.numberOfRows
        func clickAction(in row: Int) throws {
            let rect = list.rect(ofRow: row)
            try click(list.convert(NSPoint(x: rect.maxX - 66, y: rect.maxY - 24), to: nil), in: window)
        }
        // Expanding a model inserts a detail row below it. After moving down,
        // the old detail disappears, so use the collapsed list's model index.
        let nextModelRow = try firstModelRow(in: list, startingAt: row + 1)
        let name = try modelName(at: row, in: list)
        let model = try XCTUnwrap(workspace.models.first { $0.name == name })
        let scores = workspace.models.filter { !$0.isArchived }.compactMap { $0.comparison.score?.points }
        XCTAssertEqual(model.comparison.score?.points, try XCTUnwrap(scores.max()))
        let initialHeight = list.rect(ofRow: row).height
        list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        try await capture(window, name: "catalog-expanded")
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(list.numberOfRows, count + 1)
        let idleHeight = list.rect(ofRow: row + 1).height
        XCTAssertGreaterThan(idleHeight, initialHeight)
        XCTAssertNil(workspace.transferID)
        XCTAssertNil(workspace.history.chat.model)

        let size = model.size
        // Give Stop Download a cancellable operation without any network traffic.
        let (events, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let operation = Task { for await _ in events {} }
        workspace.task = operation
        workspace.transferID = model.id
        workspace.transfers[model.id] = .checking
        try await capture(window, name: "catalog-preparing")
        XCTAssertTrue(try XCTUnwrap(find(NSProgressIndicator.self, in: list)).isIndeterminate)
        let downloadHeight = list.rect(ofRow: row + 1).height
        XCTAssertGreaterThan(downloadHeight, idleHeight)
        workspace.transfers[model.id] = .downloading(downloaded: size / 100, total: size)
        try await capture(window, name: "catalog-waiting-for-speed")
        XCTAssertEqual(list.rect(ofRow: row + 1).height, downloadHeight)
        workspace.transfers[model.id] = .downloading(downloaded: size * 39 / 100, total: size,
                                                     bytesPerSecond: 32_000_000)
        try await capture(window, name: "catalog-downloading")
        XCTAssertEqual(list.rect(ofRow: row + 1).height, downloadHeight)
        let expandedBar = try XCTUnwrap(find(NSProgressIndicator.self, in: list))
        XCTAssertEqual(expandedBar.doubleValue, 0.39, accuracy: 0.001)
        let fullWidth = expandedBar.frame.width
        workspace.transfers[model.id] = .downloading(downloaded: size * 40 / 100, total: size)
        try await capture(window, name: "catalog-speed-unavailable")
        XCTAssertEqual(list.rect(ofRow: row + 1).height, downloadHeight)

        func clickSummary() throws {
            let cell = list.frameOfCell(atColumn: 0, row: row)
            try click(list.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil), in: window)
        }
        try clickSummary()
        try await capture(window, name: "catalog-click-collapsed")
        XCTAssertEqual(list.selectedRow, -1)
        XCTAssertEqual(list.numberOfRows, count)
        XCTAssertEqual(workspace.transferID, model.id)
        XCTAssertFalse(operation.isCancelled)
        try clickSummary()
        try await capture(window, name: "catalog-click-reopened")
        XCTAssertEqual(list.selectedRow, row)
        XCTAssertEqual(list.rect(ofRow: row + 1).height, downloadHeight)

        // Keyboard traversal skips the detail row and leaves the transfer running.
        func press(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) throws {
            let key = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ))
            window.sendEvent(key)
        }
        XCTAssertTrue(window.makeFirstResponder(list))
        try press(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125, flags: [.numericPad, .function])
        try await capture(window, name: "catalog-next")
        XCTAssertEqual(list.selectedRow, nextModelRow)
        XCTAssertEqual(list.numberOfRows, count + 1)
        XCTAssertGreaterThan(list.rect(ofRow: nextModelRow + 1).height, initialHeight)
        XCTAssertEqual(workspace.transferID, model.id)
        try press("\u{1b}", code: 53)
        workspace.transfers[model.id] = .downloading(downloaded: size * 61 / 100, total: size,
                                                     bytesPerSecond: 35_000_000)
        try await capture(window, name: "catalog-collapsed")
        let compactBar = try XCTUnwrap(find(NSProgressIndicator.self, in: list))
        XCTAssertEqual(compactBar.doubleValue, 0.61, accuracy: 0.001)
        XCTAssertLessThan(compactBar.frame.width, fullWidth)
        XCTAssertEqual(list.selectedRow, -1)
        XCTAssertEqual(list.numberOfRows, count)
        XCTAssertEqual(list.rect(ofRow: row).height, initialHeight)
        XCTAssertEqual(workspace.transferID, model.id)

        window.setContentSize(NSSize(width: 860, height: 400))
        try await capture(window, name: "catalog-narrow")
        window.appearance = NSAppearance(named: .darkAqua)
        defaults.set("Families", forKey: "localModels.layout")
        try await capture(window, name: "catalog-families")
        list = try modelList(in: window)
        XCTAssertEqual(list.enclosingScrollView?.scrollerStyle, NSScroller.preferredScrollerStyle)
        XCTAssertLessThanOrEqual(try XCTUnwrap(window.contentView).fittingSize.width, 860)
        XCTAssertEqual(workspace.transferID, model.id)
        let first = try firstModelRow(in: list)
        list.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
        try await capture(window, name: "catalog-families-downloading")
        // A long benchmark list must leave the Stop Download button in view.
        XCTAssertLessThanOrEqual(list.rect(ofRow: first + 1).maxY, list.visibleRect.maxY + 1)
        XCTAssertEqual(try XCTUnwrap(find(NSProgressIndicator.self, in: list)).doubleValue, 0.61, accuracy: 0.001)
        let child = try XCTUnwrap(list.item(atRow: first))
        let parent = try XCTUnwrap(list.parent(forItem: child))
        let version = try XCTUnwrap(list.level(forItem: parent) == 2 ? list.parent(forItem: parent) : parent)
        list.collapseItem(version)
        try await capture(window, name: "catalog-version-collapsed")
        XCTAssertEqual(list.selectedRow, -1)
        XCTAssertFalse(list.isItemExpanded(version))
        XCTAssertEqual(list.row(forItem: child), -1)
        XCTAssertFalse(operation.isCancelled)
        XCTAssertEqual(workspace.transferID, model.id)
        list.expandItem(version)
        try await capture(window, name: "catalog-version-restored")
        XCTAssertEqual(list.selectedRow, -1)
        XCTAssertEqual(try modelName(at: first, in: list), name)
        list.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
        try await capture(window, name: "catalog-family-reselected")
        defaults.set("List", forKey: "localModels.layout")
        try await capture(window, name: "catalog-switched")
        list = try modelList(in: window)
        XCTAssertEqual(list.numberOfRows, count + 1)
        XCTAssertEqual(list.selectedRow, row)

        XCTAssertFalse(operation.isCancelled)
        try clickAction(in: row + 1)
        try await capture(window, name: "catalog-stopping")
        XCTAssertTrue(operation.isCancelled)
        workspace.endOperation()
        workspace.transferID = nil
        workspace.transfers[model.id] = .failed("The connection was interrupted. Retry to resume the download.")
        try await capture(window, name: "catalog-retry")
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(workspace.history.chat.model)
        workspace.transfers[model.id] = nil
        try FileManager.default.createDirectory(at: workspace.modelsDirectory, withIntermediateDirectories: true)
        try TinyModel.write(to: model.url(in: workspace.modelsDirectory))
        workspace.refreshModels()
        XCTAssertTrue(workspace.installed.contains(model.id))
        try await capture(window, name: "catalog-installed")
        XCTAssertNil(find(NSProgressIndicator.self, in: list))
        try clickAction(in: row + 1)
        try await capture(window, name: "catalog-used")
        XCTAssertEqual(workspace.history.chat.model, model.id)
        XCTAssertNil(workspace.memoryAttempt)
        XCTAssertEqual(list.selectedRow, -1)
        await workspace.shutdown()
    }

    func testCatalogStartsWithGGUFAndRevealsOnlyTheRequestedFormat() async throws {
        let (workspace, window, _) = try modelsWindow()
        defer { close(window) }
        try await capture(window, name: "format-default")
        let gguf = try listings(in: modelList(in: window)).flatMap { $0 }
        XCTAssertEqual(Set(gguf), Set(workspace.catalogModels(for: .gguf).filter { !$0.isArchived }.map(\.name)))
        for format in [ModelFormat.mlx, .safetensors] {
            let models = workspace.catalogModels(for: format)
            let model = try XCTUnwrap(models.first)
            workspace.catalogRequest = SetupRequest(model: model, target: workspace.modelTarget)
            try await capture(window, name: "format-" + format.rawValue, afterDisclosure: true)
            let list = try modelList(in: window)
            XCTAssertEqual(try modelName(at: XCTUnwrap(list.selectedRowIndexes.first), in: list), model.name)
            XCTAssertEqual(Set(try listings(in: list).flatMap { $0 }), Set(models.map(\.name)))
        }
        await workspace.shutdown()
    }

    func testPickerOpensExactCatalogVariantAndKeepsSavedFilters() async throws {
        let (workspace, window, defaults) = try modelsWindow()
        defer { close(window) }
        let model = try XCTUnwrap(workspace.models.first { $0.id == "qwen4-35b-a3b-iq3_xxs" })
        workspace.catalogRequest = SetupRequest(model: model, target: workspace.modelTarget)
        try await capture(window, name: "picker-catalog", afterDisclosure: true)
        let list = try modelList(in: window)
        let selected = try XCTUnwrap(list.selectedRowIndexes.first)
        XCTAssertEqual(try modelName(at: selected, in: list), model.name)
        XCTAssertTrue(list.visibleRect.intersects(list.rect(ofRow: selected + 1)))
        XCTAssertNil(workspace.history.chat.model)
        defaults.set("Downloaded", forKey: "localModels.downloadFilter")
        try await waitUntil { list.selectedRow == -1 }
        workspace.catalogRequest = SetupRequest(model: model, target: workspace.modelTarget)
        try await waitUntil { window.attachedSheet != nil }
        XCTAssertNotNil(window.attachedSheet)
        XCTAssertEqual(defaults.string(forKey: "localModels.downloadFilter"), "Downloaded")
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        await workspace.shutdown()
    }

    func testChatPickerLoadsAndUnloadsWithoutSending() async throws {
        let (workspace, window, _) = try modelsWindow()
        defer { close(window) }
        let file = workspace.modelsDirectory.appending(path: "Picker.gguf")
        try FileManager.default.createDirectory(at: workspace.modelsDirectory, withIntermediateDirectories: true)
        try TinyModel.write(to: file)
        workspace.openFile(file, for: nil)
        await workspace.task?.value
        let model = try XCTUnwrap(workspace.files.first)
        let picker = LocalModelPicker(workspace: workspace, selection: nil, select: { _ in
            XCTFail("Clicking the action should not also trigger the model row")
        }, configure: {})
        window.contentViewController = NSHostingController(rootView: picker)
        window.setContentSize(NSSize(width: 440, height: 380))
        try await capture(window, name: "picker-install")
        // Installed is the first section before any model has been selected.
        let action = NSPoint(x: 394, y: 286)
        try click(action, in: window)
        try await waitUntil { workspace.history.chat.model == model.id }
        await workspace.task?.value
        try await capture(window, name: "picker-resident")
        XCTAssertEqual(workspace.history.chat.model, model.id)
        XCTAssertEqual(workspace.status?.phase, .loaded)
        // The same model now appears twice. Exercise Unload on the second
        // copy to catch a blank Installed row when Recent has the same ID.
        try click(NSPoint(x: action.x, y: action.y - 67), in: window)
        try await waitUntil { workspace.status == nil }
        XCTAssertNil(workspace.status)
        XCTAssertEqual(workspace.history.chat.model, model.id)
        XCTAssertTrue(workspace.history.turns.isEmpty)
        await workspace.shutdown()
    }

    func testLocalModelsLoadButtonSelectsAndLoadsWithoutSending() async throws {
        let (workspace, window, _) = try modelsWindow()
        defer { close(window) }
        let file = workspace.modelsDirectory.appending(path: "Example.gguf")
        try FileManager.default.createDirectory(at: workspace.modelsDirectory, withIntermediateDirectories: true)
        try TinyModel.write(to: file)
        workspace.openFile(file, for: nil)
        await workspace.task?.value
        let model = try XCTUnwrap(workspace.files.first)
        try await capture(window, name: "catalog-file")
        let list = try modelList(in: window)
        let row = try reveal(model.name, in: list)
        list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        try await capture(window, name: "catalog-load-actions")
        XCTAssertNil(workspace.history.chat.model)
        // Load Model is immediately to the left of Use Model.
        let rect = list.rect(ofRow: row + 1)
        try click(list.convert(NSPoint(x: rect.maxX - 170, y: rect.maxY - 24), to: nil), in: window)
        // The queued mouse-up can trigger the action after click() returns.
        try await waitUntil { workspace.history.chat.model == model.id }
        await workspace.task?.value
        try await capture(window, name: "catalog-loaded")
        XCTAssertEqual(workspace.history.chat.model, model.id)
        XCTAssertEqual(workspace.status?.id, model.id)
        XCTAssertEqual(workspace.status?.phase, .loaded)
        XCTAssertTrue(workspace.history.turns.isEmpty)
        XCTAssertEqual(list.selectedRow, -1)
        await workspace.shutdown()
    }

    func testCompactWindowKeepsThroughputMeasurementsAvailable() async throws {
        let (workspace, window, _) = try modelsWindow()
        defer { close(window) }
        window.setContentSize(NSSize(width: 860, height: 400))
        try await capture(window, name: "compact-scores")
        let list = try modelList(in: window)
        let model = try XCTUnwrap(workspace.models.first { $0.id == "qwen4-35b-a3b-iq3_xxs" })
        let row = try XCTUnwrap((0..<list.numberOfRows).first { index in
            guard let item = list.item(atRow: index) else { return false }
            return list.delegate?.outlineView?(list, typeSelectStringFor: list.outlineTableColumn, item: item) == model.name
        })
        list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        list.scrollRowToVisible(row + 1)
        try await capture(window, name: "compact-qwen4")
        let previous = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
        let cell = list.frameOfCell(atColumn: 0, row: row + 1)
        // Throughput stays at the trailing edge even without a file score.
        try click(list.convert(NSPoint(x: cell.maxX - 42, y: cell.minY + 36), to: nil), in: window)
        func results() -> NSWindow? {
            NSApp.windows.first { $0.isVisible && !previous.contains($0.windowNumber) && $0.frame.width > 300 }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while results() == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let popover = try XCTUnwrap(results())
        try await capture(popover, name: "compact-benchmarks")
        XCTAssertEqual(list.selectedRow, row)
        XCTAssertNil(workspace.transferID)
        await workspace.shutdown()
    }

    func testReopeningAFamilyKeepsTheSelectionInAnotherGroup() async throws {
        let (workspace, window, defaults) = try modelsWindow()
        defer { close(window) }
        defaults.set("Families", forKey: "localModels.layout")
        try await capture(window, name: "selection-families")
        let list = try modelList(in: window)
        let first = try firstModelRow(in: list)
        let child = try XCTUnwrap(list.item(atRow: first))
        let version = try XCTUnwrap(list.parent(forItem: child))
        let family = try XCTUnwrap(list.parent(forItem: version))
        let initialCount = list.numberOfRows

        func toggleFamily() throws {
            let heading = list.row(forItem: family)
            list.scrollRowToVisible(heading)
            let rect = list.frameOfOutlineCell(atRow: heading)
            try click(list.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), in: window)
        }

        list.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
        try await capture(window, name: "selection-first")
        XCTAssertTrue(list.isItemExpanded(child))
        try toggleFamily()
        try await capture(window, name: "selection-collapsed", afterDisclosure: true)
        XCTAssertEqual(list.selectedRow, -1)
        XCTAssertFalse(list.isItemExpanded(family))
        let other = try firstModelRow(in: list)
        let name = try modelName(at: other, in: list)
        list.selectRowIndexes(IndexSet(integer: other), byExtendingSelection: false)
        try await capture(window, name: "selection-other")
        try toggleFamily()
        try await capture(window, name: "selection-preserved", afterDisclosure: true)
        XCTAssertTrue(list.isItemExpanded(family))
        XCTAssertFalse(list.isItemExpanded(child))
        XCTAssertEqual(list.numberOfRows, initialCount + 1)
        XCTAssertEqual(try modelName(at: list.selectedRow, in: list), name)
        XCTAssertNil(workspace.transferID)
        await workspace.shutdown()
    }

    func testShowOnlyOpensACollapsedFamilyWithoutChangingItsDisclosurePreference() async throws {
        let (workspace, window, defaults) = try modelsWindow()
        defer { close(window) }
        defaults.set("Families", forKey: "localModels.layout")
        try await capture(window, name: "families-by-score")
        let list = try modelList(in: window)
        let qwen = workspace.catalogModels(for: .gguf).filter { $0.family == "Qwen" && !$0.isArchived }
        let names = Set(qwen.map(\.name))
        let qwen4 = qwen.filter { $0.comparison.version?.split(separator: ".").first == "4" }
        let four = try XCTUnwrap(qwen4.first { $0.id == "qwen4-35b-a3b-iq3_xxs" })
        XCTAssertEqual(four.name, "Qwen 4 35B (3B-IQ3-XXS)")
        let first = try XCTUnwrap((0..<list.numberOfRows).first { index in
            guard let item = list.item(atRow: index) else { return false }
            return list.delegate?.outlineView?(list, typeSelectStringFor: list.outlineTableColumn, item: item) == four.name
        })
        let branch = try XCTUnwrap(list.parent(forItem: list.item(atRow: first)))
        let group = try XCTUnwrap(list.parent(forItem: branch))
        let heading = list.row(forItem: group)
        let versionRow = list.row(forItem: branch)
        let count = list.numberOfRows
        let versionCount = list.numberOfChildren(ofItem: group)
        XCTAssertGreaterThanOrEqual(versionCount, 2)
        XCTAssertEqual(list.level(forItem: group), 0)
        XCTAssertEqual(list.level(forRow: first), 2)
        XCTAssertFalse(list.usesAlternatingRowBackgroundColors)
        // AppKit section headers insert extra space around a family. These
        // three levels should be contiguous, with evenly stepped disclosures.
        for row in [heading, versionRow] {
            let gap = list.rect(ofRow: row + 1).minY - list.rect(ofRow: row).maxY
            XCTAssertLessThanOrEqual(gap, list.intercellSpacing.height + 1)
            let indent = list.frameOfOutlineCell(atRow: row + 1).midX - list.frameOfOutlineCell(atRow: row).midX
            XCTAssertEqual(indent, list.indentationPerLevel, accuracy: 1)
        }
        let builds = try listings(in: list, parent: branch)
        XCTAssertEqual(builds.flatMap { $0 }.sorted(), qwen4.map(\.name).sorted())
        let modelCount = try children(of: group, in: list).reduce(0) { $0 + list.numberOfChildren(ofItem: $1) }
        XCTAssertLessThan(modelCount, qwen.count)
        var tree = list.rect(ofRow: heading)
        tree.size.height = list.visibleRect.height
        list.scrollToVisible(tree)
        try await capture(window, name: "families-qwen-versions")
        list.collapseItem(branch)
        try await capture(window, name: "families-qwen4-collapsed", afterDisclosure: true)
        XCTAssertEqual(list.numberOfRows, count - builds.count)
        XCTAssertTrue(list.isItemExpanded(group))
        list.expandItem(branch)
        try await capture(window, name: "families-qwen4-restored", afterDisclosure: true)
        XCTAssertEqual(list.numberOfRows, count)
        list.scrollRowToVisible(heading)
        let disclosure = list.frameOfOutlineCell(atRow: heading)
        XCTAssertFalse(disclosure.isEmpty)
        try click(list.convert(NSPoint(x: disclosure.midX, y: disclosure.midY), to: nil), in: window)
        try await capture(window, name: "families-qwen-collapsed", afterDisclosure: true)
        XCTAssertFalse(list.isItemExpanded(group))
        XCTAssertEqual(list.numberOfRows, count - modelCount - versionCount)
        for index in 0..<list.numberOfRows {
            let item = try XCTUnwrap(list.item(atRow: index))
            if list.delegate?.outlineView?(list, shouldSelectItem: item) == true {
                XCTAssertFalse(names.contains(try modelName(at: index, in: list)))
            }
        }
        let key = "localModels.collapsedFamilies"
        let collapsed = try XCTUnwrap(defaults.data(forKey: key))
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: collapsed), ["qwen"])

        // The family filter icon has a 26-point target at the trailing edge.
        let cell = try XCTUnwrap(list.view(atColumn: 0, row: heading, makeIfNecessary: true))
        try click(cell.convert(NSPoint(x: cell.bounds.maxX - 13, y: cell.bounds.midY), to: nil), in: window)
        try await capture(window, name: "families-only-qwen")
        XCTAssertEqual(list.numberOfRows, modelCount)
        XCTAssertTrue(list.usesAlternatingRowBackgroundColors)
        let visible = try listings(in: list).flatMap { $0 }
        XCTAssertEqual(Set(visible), names)
        let iq3 = try XCTUnwrap(qwen.first { $0.id == "qwen4-35b-a3b-iq3_xxs" })
        let direct = try XCTUnwrap(qwen.first { $0.id == "qwen3.8-27b-ud-q4_k_m" })
        for (model, shot) in [(iq3, "qwen4-comparison"), (direct, "qwen-measured")] {
            let index = try reveal(model.name, in: list)
            let before = list.numberOfRows
            let item = try XCTUnwrap(list.item(atRow: index))
            list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            try await capture(window, name: shot)
            XCTAssertEqual(list.numberOfRows, before + 1)
            XCTAssertTrue(list.isItemExpanded(item))
            XCTAssertEqual(list.selectedRow, index)
            list.deselectAll(nil)
            try await capture(window, name: shot + "-closed")
            XCTAssertEqual(list.numberOfRows, before)
        }
        XCTAssertEqual(defaults.data(forKey: key), collapsed)
        XCTAssertNil(workspace.transferID)
        XCTAssertNil(workspace.history.chat.model)
        await workspace.shutdown()
    }

    func testCatalogSortMenuKeepsItsItemsDuringDownloadUpdates() async throws {
        // The CI VM has a virtual GPU. Exercise both estimates and unavailable rows.
        let mac = LocalModelHardware(memoryGB: 32, appleSilicon: true, chip: "Apple M2 Pro")
        let (workspace, window, defaults) = try modelsWindow { GenerationSpeed($0, on: mac) }
        defer { close(window) }
        try await capture(window, name: "sort-default")
        let content = try XCTUnwrap(window.contentView)
        func sortButton() throws -> NSPopUpButton {
            try XCTUnwrap(find(NSPopUpButton.self, in: content) { $0.menu?.item(withTitle: "For This Mac") != nil })
        }
        let menu = try XCTUnwrap(sortButton().menu)
        XCTAssertEqual(try sortButton().title, "Score")
        for column in ["Est. tokens/s", "Popularity", "Family", "Version", "Size", "Active", "Quant", "Variant"] {
            XCTAssertNotNil(menu.item(withTitle: column))
        }
        func choose(_ title: String) throws {
            let item = try XCTUnwrap(menu.item(withTitle: title))
            menu.performActionForItem(at: menu.index(of: item))
        }

        try choose("Released")
        try await capture(window, name: "sort-released")
        XCTAssertEqual(try sortButton().title, "Released")
        let newestFirst = try XCTUnwrap(defaults.data(forKey: "localModels.sortOrder"))

        // AppKit tracks a particular menu item while the pointer is over it.
        let target = try XCTUnwrap(menu.item(withTitle: "Released"))
        let model = try XCTUnwrap(workspace.pickerModels.first)
        workspace.transfers[model.id] = .downloading(downloaded: 40, total: 100, bytesPerSecond: 10)
        try await capture(window, name: "sort-downloading")
        XCTAssertTrue(try sortButton().menu?.item(withTitle: "Released") === target)
        XCTAssertEqual(defaults.data(forKey: "localModels.sortOrder"), newestFirst)

        try choose("Released")
        try await capture(window, name: "sort-reversed")
        XCTAssertEqual(try sortButton().title, "Released")
        XCTAssertNotEqual(try XCTUnwrap(defaults.data(forKey: "localModels.sortOrder")), newestFirst)
        try choose("For This Mac")
        try await capture(window, name: "sort-automatic")
        XCTAssertEqual(defaults.data(forKey: "localModels.sortOrder"), Data("[]".utf8))
        XCTAssertEqual(try sortButton().title, "For This Mac")

        try choose("Score")
        try await capture(window, name: "sort-score")
        XCTAssertEqual(try sortButton().title, "Score")
        let list = try modelList(in: window)
        let current = workspace.catalogModels(for: .gguf).filter { !$0.isArchived }
        let byName = Dictionary(uniqueKeysWithValues: current.map { ($0.name, $0.comparison) })
        func visibleModels() throws -> [LocalModelComparison] {
            try listings(in: list).flatMap { $0 }.map { try XCTUnwrap(byName[$0]) }
        }
        let scores = byName.values.compactMap { $0.score?.points }
        XCTAssertGreaterThan(Set(scores).count, 1)
        XCTAssertLessThan(scores.count, current.count)
        func checkScoreOrder(_ expected: [Double]) throws {
            let models = try visibleModels()
            XCTAssertEqual(models.prefix(expected.count).compactMap { $0.score?.points }, expected)
            XCTAssertTrue(models.dropFirst(expected.count).allSatisfy { $0.score == nil })
        }
        try checkScoreOrder(scores.sorted(by: >))
        try choose("Score")
        try await capture(window, name: "sort-score-reversed")
        try checkScoreOrder(scores.sorted())
        try choose("Size")
        try await capture(window, name: "sort-size")
        XCTAssertEqual(try visibleModels().compactMap(\.parametersB), byName.values.compactMap(\.parametersB).sorted())
        // Version remains a menu sort even though it has no separate column.
        let versions = byName.values.compactMap(\.version).sorted {
            $0.compare($1, options: [.numeric, .caseInsensitive]) == .orderedDescending
        }
        for (shot, expected) in [("sort-version", versions), ("sort-version-reversed", Array(versions.reversed()))] {
            try choose("Version")
            try await capture(window, name: shot)
            XCTAssertEqual(try sortButton().title, "Version")
            let sorted = try visibleModels()
            XCTAssertEqual(sorted.prefix(expected.count).compactMap(\.version), expected)
            XCTAssertTrue(sorted.dropFirst(expected.count).allSatisfy { $0.version == nil })
        }

        let speeds = Dictionary(uniqueKeysWithValues: current.compactMap { model -> (String, Int)? in
            guard let range = GenerationSpeed(model, on: mac)?.tokensPerSecond else { return nil }
            return (model.name, range.lowerBound + range.upperBound)
        })
        XCTAssertGreaterThan(Set(speeds.values).count, 1)
        XCTAssertLessThan(speeds.count, current.count)
        func checkOrder<Value: Comparable>(_ values: [String: Value], title: String, descending: Bool) throws {
            XCTAssertEqual(try sortButton().title, title)
            let groups = try listings(in: list)
            XCTAssertEqual(groups.flatMap { $0 }.sorted(), current.map(\.name).sorted())
            func check(_ values: [Value?]) {
                let known = values.compactMap { $0 }
                XCTAssertEqual(known, descending ? known.sorted(by: >) : known.sorted())
                XCTAssertTrue(values.dropFirst(known.count).allSatisfy { $0 == nil })
            }
            for files in groups { check(files.map { values[$0] }) }
            check(try groups.map { values[try XCTUnwrap($0.first)] })
        }
        try choose("Est. tokens/s")
        try await capture(window, name: "sort-speed")
        try checkOrder(speeds, title: "Est. tokens/s", descending: true)
        window.setContentSize(NSSize(width: 860, height: 400))
        try choose("Est. tokens/s")
        try await capture(window, name: "sort-speed-reversed-narrow")
        try checkOrder(speeds, title: "Est. tokens/s", descending: false)
        XCTAssertLessThanOrEqual(content.fittingSize.width, 860)
        window.setContentSize(NSSize(width: 1034, height: 520))

        // The idle list estimates standard cache plus resident weights, excluding disk-backed shards.
        let estimates = Dictionary(uniqueKeysWithValues: current.map {
            ($0.name, $0.residentWeightBytes + ($0.kvCacheEstimate?.standardBytes ?? 0))
        })
        try choose("Est. RAM")
        try await capture(window, name: "sort-ram")
        try checkOrder(estimates, title: "Est. RAM", descending: false)
        window.setContentSize(NSSize(width: 860, height: 400))
        try choose("Est. RAM")
        try await capture(window, name: "sort-ram-reversed-narrow")
        try checkOrder(estimates, title: "Est. RAM", descending: true)
        XCTAssertLessThanOrEqual(content.fittingSize.width, 860)
        window.setContentSize(NSSize(width: 1180, height: 620))

        let counts = try Dictionary(uniqueKeysWithValues: current.map {
            ($0.name, try XCTUnwrap($0.modelSpecs?.huggingFaceDownloads?.allTime))
        })
        func visibleCounts() throws -> [UInt64] {
            try listings(in: list).map { files in
                let totals = try Set(files.map { try XCTUnwrap(counts[$0]) })
                XCTAssertEqual(totals.count, 1)
                return try XCTUnwrap(totals.first)
            }
        }
        let totals = try Dictionary(grouping: current, by: \.repository).values.map {
            try XCTUnwrap($0.first?.modelSpecs?.huggingFaceDownloads?.allTime)
        }
        try choose("Popularity")
        try await capture(window, name: "sort-popularity")
        XCTAssertEqual(try sortButton().title, "Popularity")
        XCTAssertEqual(try visibleCounts(), totals.sorted(by: >))
        window.setContentSize(NSSize(width: 860, height: 400))
        try choose("Popularity")
        try await capture(window, name: "sort-popularity-reversed-narrow")
        XCTAssertEqual(try visibleCounts(), totals.sorted())
        XCTAssertLessThanOrEqual(content.fittingSize.width, 860)
        await workspace.shutdown()
    }

    func testCatalogFiltersShuffleAndLayoutChangesKeepTheRightRowVisible() async throws {
        let (workspace, window, defaults) = try modelsWindow()
        defer { close(window) }
        try await capture(window, name: "catalog-list")
        var list = try modelList(in: window)
        let count = list.numberOfRows
        let model = try XCTUnwrap(workspace.pickerModels.first)
        let row = try firstModelRow(in: list)
        // Hide this model while selected. Restoring it must leave all rows collapsed.
        list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        try await capture(window, name: "catalog-before-filter")
        defaults.set("Downloaded", forKey: "localModels.downloadFilter")
        try await capture(window, name: "catalog-filtered")
        XCTAssertEqual(list.selectedRow, -1)
        defaults.set("All Download States", forKey: "localModels.downloadFilter")
        try await capture(window, name: "catalog-reset")
        XCTAssertEqual(list.numberOfRows, count)
        XCTAssertEqual(list.selectedRow, -1)

        window.setContentSize(NSSize(width: 860, height: 400))
        window.appearance = NSAppearance(named: .darkAqua)
        func checkSelection() throws {
            let selected = try XCTUnwrap(list.selectedRowIndexes.first)
            XCTAssertTrue(list.visibleRect.contains(list.rect(ofRow: selected)))
            XCTAssertTrue(list.visibleRect.intersects(list.rect(ofRow: selected + 1)))
        }
        let lastName = try XCTUnwrap(listings(in: list).last?.last)
        let last = try reveal(lastName, in: list)
        list.selectRowIndexes(IndexSet(integer: last), byExtendingSelection: false)
        try await capture(window, name: "catalog-last")
        XCTAssertEqual(list.selectedRow, last)
        for layout in ["Families", "List"] {
            defaults.set(layout, forKey: "localModels.layout")
            try await capture(window, name: "catalog-last-\(layout)")
            list = try modelList(in: window)
            try checkSelection()
        }

        let shuffle = try XCTUnwrap(window.toolbar?.items.first { $0.label == "Pick a Random Model" }?.view)
        let center = NSPoint(x: shuffle.bounds.midX, y: shuffle.bounds.midY)
        try click(shuffle.convert(center, to: nil), in: window)
        try await capture(window, name: "catalog-shuffle")
        try checkSelection()
        XCTAssertNotEqual(try modelName(at: list.selectedRow, in: list), lastName)
        XCTAssertEqual(list.numberOfChildren(ofItem: nil), count)
        XCTAssertNil(workspace.transferID)
        XCTAssertNil(workspace.history.chat.model)
        XCTAssertNil(window.attachedSheet)

        let search = try XCTUnwrap(window.toolbar?.items.compactMap { $0 as? NSSearchToolbarItem }.first?.searchField)
        func searchModels(_ query: String) {
            search.stringValue = query
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: search)
        }
        searchModels("No such model for this test")
        try await capture(window, name: "catalog-empty")
        XCTAssertEqual(list.numberOfRows, 0)
        XCTAssertEqual(list.selectedRow, -1)
        searchModels(model.id)
        try await capture(window, name: "catalog-search")
        let onlyMatch = try firstModelRow(in: list)
        XCTAssertEqual(onlyMatch, list.numberOfRows - 1)
        let position = list.frameOfOutlineCell(atRow: onlyMatch)
        XCTAssertFalse(position.isEmpty)
        let triangle = list.convert(NSPoint(x: position.midX, y: position.midY), to: nil)
        try click(triangle, in: window)
        try await capture(window, name: "catalog-disclose", afterDisclosure: true)
        XCTAssertEqual(list.selectedRow, onlyMatch)
        let detailHeight = list.rect(ofRow: onlyMatch + 1).height
        XCTAssertGreaterThan(detailHeight, list.rect(ofRow: onlyMatch).height)
        try click(triangle, in: window)
        try await capture(window, name: "catalog-close", afterDisclosure: true)
        XCTAssertEqual(list.selectedRow, -1)
        try click(triangle, in: window)
        try await capture(window, name: "catalog-reopen", afterDisclosure: true)
        XCTAssertEqual(list.selectedRow, onlyMatch)
        XCTAssertEqual(list.rect(ofRow: onlyMatch + 1).height, detailHeight)
        await workspace.shutdown()
    }

    private func assertHiddenChatSidebar(in host: NSView, attemptToggle: Bool = false) throws {
        let split = try XCTUnwrap(find(NSSplitView.self, in: host))
        let controller = try XCTUnwrap(split.delegate as? NSSplitViewController)
        let sidebar = try XCTUnwrap(controller.splitViewItems.first)
        XCTAssertEqual(sidebar.behavior, .sidebar)
        XCTAssertFalse(sidebar.canCollapse)
        XCTAssertFalse(sidebar.canCollapseFromWindowResize)
        XCTAssertFalse(sidebar.isSpringLoaded)
        if attemptToggle { controller.toggleSidebar(nil) }
        XCTAssertTrue(sidebar.isCollapsed)
        let detail = try XCTUnwrap(controller.splitViewItems.last?.viewController.view)
        XCTAssertEqual(detail.bounds.width, host.bounds.width, accuracy: 1)
    }

    private func chatWindow(_ workspace: Workspace, defaults: UserDefaults = .standard,
                            menu: MemoryMenuController? = nil) -> NSWindow {
        let menu = menu ?? MemoryMenuController(workspace: workspace, updater: AppUpdater())
        let controller = NSHostingController(rootView: ChatWindow(workspace: workspace, memoryMenu: menu)
            .defaultAppStorage(defaults))
        controller.sizingOptions = []
        // Match the app scene so the transcript can scroll beneath the unified toolbar.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 700),
                              styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.animationBehavior = .none
        window.titleVisibility = .visible
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 940, height: 700))
        window.center()
        return window
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testRefreshFromEmptyResultsShowsFailureWithoutClearingSearch() async throws {
        let (workspace, window, _) = try modelsWindow()
        defer { close(window) }
        window.layoutIfNeeded()
        try await waitUntil { window.toolbar?.items.contains { $0 is NSSearchToolbarItem } == true }
        let search = try XCTUnwrap(window.toolbar?.items.compactMap { $0 as? NSSearchToolbarItem }.first?.searchField)
        let list = try modelList(in: window)
        let query = "Missing model for refresh test"
        search.stringValue = query
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: search)
        try await waitUntil { list.numberOfRows == 0 }
        XCTAssertEqual(list.numberOfRows, 0)

        // The isolated runtime has no update service. Manual errors must be
        // visible even though automatic checks leave the catalog usable.
        let refresh = try XCTUnwrap(window.toolbar?.items.first { $0.label == "Refresh Catalog" }?.view)
        let center = NSPoint(x: refresh.bounds.midX, y: refresh.bounds.midY)
        try click(refresh.convert(center, to: nil), in: window)
        try await waitUntil { window.attachedSheet?.defaultButtonCell != nil }
        let ok = try XCTUnwrap(window.attachedSheet?.defaultButtonCell)
        ok.performClick(nil)
        try await waitUntil { window.attachedSheet == nil }
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(search.stringValue, query)
        XCTAssertEqual(list.numberOfRows, 0)
        XCTAssertNil(workspace.transferID)
        await workspace.shutdown()
    }

    private func modelsWindow(
        allVariants: Bool = true, hardware: LocalModelHardware? = nil,
        estimateSpeed: @escaping (LocalModel) -> GenerationSpeed? = { GenerationSpeed($0) }
    ) throws -> (Workspace, NSPanel, UserDefaults) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = try Workspace(database: root.appending(path: "models.sqlite"),
                                      modelStorage: .init(override: root.appending(path: "Hancho/Models")),
                                      runtime: NativeRuntime())
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        removeFixture(root, afterClosing: workspace)
        addTeardownBlock {
            UserDefaults(suiteName: root.lastPathComponent)?.removePersistentDomain(forName: root.lastPathComponent)
        }
        // Tests of full-catalog sorting and disclosure need the entire inventory.
        if allVariants { defaults.set(true, forKey: "localModels.showAllVariants") }
        let view = LocalModelsView(workspace: workspace, hardwareSnapshot: { hardware ?? .current(replacing: $0) },
                                   estimateSpeed: estimateSpeed)
        let host = NSHostingController(rootView: view.defaultAppStorage(defaults))
        host.sizingOptions = []
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 620),
                             styleMask: [.titled, .resizable, .closable, .miniaturizable, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.animationBehavior = .none
        host.view.frame = NSRect(x: 0, y: 0, width: 1180, height: 620)
        window.contentViewController = host
        window.setContentSize(NSSize(width: 1180, height: 620))
        window.appearance = NSAppearance(named: .aqua)
        window.center()
        window.orderBack(nil)
        window.makeKey()
        return (workspace, window, defaults)
    }

    func removeFixture(_ root: URL, afterClosing workspace: Workspace) {
        addTeardownBlock { @MainActor [weak workspace] in
            // SwiftUI can retain a closing row for the end of its animation.
            // Wait for the workspace to release SQLite before removing the file.
            let deadline = ContinuousClock.now + .seconds(10)
            while workspace != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard workspace == nil else { return XCTFail("The closed window retained the workspace.") }
            try FileManager.default.removeItem(at: root)
        }
    }

    private func close(_ window: NSWindow) {
        window.makeFirstResponder(nil)
        window.toolbar = nil
        window.contentViewController = nil
        window.close()
    }

    private func modelList(in window: NSWindow) throws -> NSOutlineView {
        let view = try XCTUnwrap(window.contentView)
        return try XCTUnwrap(find(NSOutlineView.self, in: view))
    }

    private func children(of parent: Any?, in list: NSOutlineView) throws -> [Any] {
        try (0..<list.numberOfChildren(ofItem: parent)).map { try XCTUnwrap(list.child($0, ofItem: parent)) }
    }

    private func fileNames(in item: Any, list: NSOutlineView) throws -> [String] {
        func name(_ item: Any) -> String? {
            list.delegate?.outlineView?(list, typeSelectStringFor: list.outlineTableColumn, item: item)
        }
        if let name = name(item) { return [name] }
        return try children(of: item, in: list).map { try XCTUnwrap(name($0)) }
    }

    private func listings(in list: NSOutlineView, parent: Any? = nil) throws -> [[String]] {
        try children(of: parent, in: list).map { try fileNames(in: $0, list: list) }
    }

    private func reveal(_ name: String, in list: NSOutlineView) throws -> Int {
        let files = try listings(in: list)
        let index = try XCTUnwrap(files.firstIndex { $0.contains(name) })
        let item = try XCTUnwrap(list.child(index, ofItem: nil))
        if files[index].count == 1 { return list.row(forItem: item) }
        list.expandItem(item)
        let child = try XCTUnwrap(list.child(XCTUnwrap(files[index].firstIndex(of: name)), ofItem: item))
        return list.row(forItem: child)
    }

    private func modelName(at row: Int, in list: NSOutlineView) throws -> String {
        let item = try XCTUnwrap(list.item(atRow: row))
        return try XCTUnwrap(list.delegate?.outlineView?(list, typeSelectStringFor: list.outlineTableColumn, item: item))
    }

    private func firstModelRow(in list: NSOutlineView, startingAt start: Int = 0) throws -> Int {
        try XCTUnwrap((start..<list.numberOfRows).first { index in
            guard let item = list.item(atRow: index) else { return false }
            return list.delegate?.outlineView?(list, shouldSelectItem: item) == true
        })
    }

    func click(_ point: NSPoint, in window: NSWindow) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        // Both events stay inside the hosted test application.
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView, matching: (T) -> Bool = { _ in true }) -> T? {
        if let match = view as? T, matching(match) { return match }
        for child in view.subviews {
            if let match = find(type, in: child, matching: matching) { return match }
        }
        return nil
    }

    /// View-only bitmaps omit native glass and selection layers. Capture only
    /// this synthetic window in our process, excluding the desktop and other windows.
    func capture(_ window: NSWindow, name: String, afterDisclosure: Bool = false) async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        window.layoutIfNeeded()
        guard let path = ProcessInfo.processInfo.environment["HANCHO_SNAPSHOTS"] else { return }
        // ScreenCaptureKit can report zero pixels for a newly opened popover
        // or the previous size just after a resize. Wait only for that window.
        let deadline = ContinuousClock.now + .seconds(2)
        let filter: SCContentFilter
        let configuration = SCStreamConfiguration()
        while true {
            let content = try await SCShareableContent.currentProcess
            if let fixture = content.windows.first(where: {
                $0.windowID == CGWindowID(window.windowNumber) &&
                $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
            }), !fixture.frame.isEmpty,
               abs(fixture.frame.width - window.frame.width) <= 1,
               abs(fixture.frame.height - window.frame.height) <= 1 {
                let candidate = SCContentFilter(desktopIndependentWindow: fixture)
                if candidate.pointPixelScale > 0 {
                    filter = candidate
                    configuration.width = Int(fixture.frame.width * CGFloat(filter.pointPixelScale))
                    configuration.height = Int(fixture.frame.height * CGFloat(filter.pointPixelScale))
                    break
                }
            }
            guard ContinuousClock.now < deadline else { return XCTFail("Missing or stale window geometry in \(name)") }
            try await Task.sleep(for: .milliseconds(50))
        }
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.includeChildWindows = false
        func frame() async throws -> Data {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        }
        var png = try await frame()
        if afterDisclosure {
            // AppKit reports visible popovers and updated row counts before
            // the animations finish. Wait for matching frames.
            let deadline = ContinuousClock.now + .seconds(2)
            while true {
                try await Task.sleep(for: .milliseconds(50))
                let next = try await frame()
                if next == png { break }
                guard ContinuousClock.now < deadline else { return XCTFail("Unsettled disclosure in \(name)") }
                png = next
            }
        }
        let directory = URL(filePath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appending(path: "\(name).png"))
    }
}
