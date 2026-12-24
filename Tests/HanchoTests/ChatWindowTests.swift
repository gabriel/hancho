import ScreenCaptureKit
import SwiftUI
import XCTest
@testable import Hancho

@MainActor final class ChatWindowTests: XCTestCase {
    func testProjectAndChatStayVisibleAtMinimumWidth() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "example.sqlite")
        let db = try ChatDatabase(url: url)
        try db.createProject("First Project")
        let firstProject = try XCTUnwrap(db.history().project)
        try db.createProject("Weekend plans")
        let draft = try XCTUnwrap(db.history().chat)
        try db.saveDraft("Draft for Saturday", chat: draft.id)
        try db.newChat(in: try XCTUnwrap(db.history().project?.id))
        let chat = try XCTUnwrap(db.history().chat)
        try db.begin("What should I take on a short hike?", chat: chat.id)
        let turn = try XCTUnwrap(db.history().turns.first)
        try db.finish(turn.id, response: "Pack **water**, a snack, a map and an extra layer. Check the forecast before leaving.",
                      outcome: .complete, error: nil)
        try db.selectProject(firstProject.id)
        let workspace = try Workspace(database: url, modelsDirectory: root, runtime: NativeRuntime())
        let controller = NSHostingController(rootView: ChatWindow(workspace: workspace))
        controller.sizingOptions = []
        let host = controller.view
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 700),
                              styleMask: [.titled, .resizable, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 940, height: 700))
        window.center()
        window.appearance = NSAppearance(named: .aqua)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await capture(window, name: "empty")
        let split = try XCTUnwrap(findSplit(in: host))
        let sidebar = try XCTUnwrap(split.arrangedSubviews.first)
        let detail = try XCTUnwrap(split.arrangedSubviews.last)
        workspace.selectProject(try XCTUnwrap(workspace.history.projects.last?.id))
        let model = try XCTUnwrap(workspace.models.max(by: { $0.name.count < $1.name.count }))
        try TinyModel.write(to: root.appending(path: model.file))
        workspace.refreshModels()
        workspace.selectModel(model.id)
        window.appearance = NSAppearance(named: .darkAqua)
        split.setPosition(316, ofDividerAt: 0)
        for width: CGFloat in [940, 560] {
            window.setContentSize(NSSize(width: width, height: width == 560 ? 440 : 700))
            try await capture(window, name: "chat-\(Int(width))")
            let left = sidebar.convert(sidebar.bounds, to: host)
            let right = detail.convert(detail.bounds, to: host)
            XCTAssertGreaterThan(left.width, 0)
            XCTAssertGreaterThanOrEqual(left.minX, 0)
            XCTAssertLessThanOrEqual(right.maxX, width)
            XCTAssertGreaterThanOrEqual(min(width, right.maxX) - max(left.maxX, right.minX), 320)
        }
        window.appearance = NSAppearance(named: .aqua)
        let models = NSHostingController(rootView: LocalModelsView(workspace: workspace))
        window.contentViewController = models
        window.setContentSize(NSSize(width: 900, height: 620))
        try await capture(window, name: "models")
        XCTAssertLessThanOrEqual(models.view.fittingSize.width, 900)
        let picker = LocalModelPicker(workspace: workspace, selection: model.id, showsRecents: true,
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
        let fresh = try Workspace(database: root.appending(path: "onboarding.sqlite"),
                                  modelsDirectory: root, runtime: NativeRuntime())
        window.contentViewController = NSHostingController(rootView: ChatWindow(workspace: fresh))
        window.setContentSize(NSSize(width: 960, height: 760))
        try await capture(window, name: "onboarding")
        fresh.editor?.choosingModel = true
        window.setContentSize(NSSize(width: 540, height: 440))
        try await capture(window, name: "project-model")
        await fresh.shutdown()
        await workspace.shutdown()
    }

    private func findSplit(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView { return split }
        for child in view.subviews {
            if let split = findSplit(in: child) { return split }
        }
        return nil
    }

    /// View-only bitmaps omit native glass and selection layers. Capture only
    /// this synthetic window in our process, excluding the desktop and other windows.
    private func capture(_ window: NSWindow, name: String) async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        window.layoutIfNeeded()
        guard let path = ProcessInfo.processInfo.environment["HANCHO_SNAPSHOTS"] else { return }
        let content = try await SCShareableContent.currentProcess
        let fixture = try XCTUnwrap(content.windows.first {
            $0.windowID == CGWindowID(window.windowNumber) &&
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
        })
        let filter = SCContentFilter(desktopIndependentWindow: fixture)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(fixture.frame.width * CGFloat(filter.pointPixelScale))
        configuration.height = Int(fixture.frame.height * CGFloat(filter.pointPixelScale))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.includeChildWindows = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let directory = URL(filePath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appending(path: "\(name).png"))
    }
}
