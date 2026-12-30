import Darwin
import SwiftUI
import XCTest
@testable import Hancho

@MainActor private enum RecoveryFixture {
    static let mib: UInt64 = 1 << 20
    static let system = SystemMemorySample(total: 16 << 30, freeAndCached: 5 << 30, pressure: .normal,
                                           pageable: 6 << 30, unused: 1 << 30)
    static let browser = "/Applications/Safari.app"
    static let editor = "/System/Applications/TextEdit.app"
    static let ruby = "/opt/homebrew/bin/ruby"
    static let apps = [
        RecoveryApp(pid: 20, name: "Safari", bundle: browser),
        RecoveryApp(pid: 30, name: "TextEdit", bundle: editor)
    ]

    static func process(_ pid: pid_t, _ path: String, parent: pid_t = 1, start: UInt64 = 10,
                        size: UInt64 = 100, resident: UInt64? = nil, terminal: Bool = false) -> RecoveryProcess {
        RecoveryProcess(id: .init(pid: pid, start: start, executable: path), parent: parent,
                        footprint: size * mib, resident: (resident ?? size) * mib, hasTerminal: terminal)
    }

    static let processes = [
        process(20, "\(browser)/Contents/MacOS/Safari", size: 1_024, resident: 820),
        process(21, "\(browser)/Contents/Frameworks/Helper.app/Contents/MacOS/Helper", size: 640),
        process(22, "/usr/libexec/WebContent", parent: 21, size: 900),
        process(30, "\(editor)/Contents/MacOS/TextEdit", size: 70)
    ] + (0..<10).map { process(100 + $0, ruby, size: 128, resident: 110, terminal: true) }

    static var groups: [RecoveryGroup] {
        RecoveryGroup.groups(processes: processes, apps: apps, ownPID: 88)
    }
}

@MainActor final class MemoryRecoveryTests: XCTestCase {
    private typealias Fixture = RecoveryFixture

    func testPartitionsPhysicalMemoryWithoutCountingAppPagesTwice() {
        let gib: UInt64 = 1 << 30
        let usage = RecoveryBreakdown(system: Fixture.system, appEstimate: 4 * gib)
        XCTAssertEqual(usage.total, 16 * gib)
        XCTAssertEqual(usage.current, 5 * gib)
        XCTAssertEqual(usage.free, gib)
        XCTAssertEqual(usage.cached, 4 * gib)
        XCTAssertEqual(usage.apps, 4 * gib)
        XCTAssertEqual(usage.other, 2 * gib)
        XCTAssertEqual(usage.potential, 11 * gib)
        XCTAssertEqual(usage.percent(usage.current), "31%")
        XCTAssertEqual(usage.percent(usage.potential), "69%")

        let overlap = RecoveryBreakdown(system: Fixture.system, appEstimate: .max)
        XCTAssertEqual(overlap.apps, 6 * gib)
        XCTAssertEqual(overlap.other, 0)
        XCTAssertEqual(overlap.potential, usage.potential)
        let noApps = RecoveryBreakdown(system: Fixture.system, appEstimate: 0)
        XCTAssertEqual(noApps.apps, 0)
        XCTAssertEqual(noApps.other, 6 * gib)
        let unknown = RecoveryBreakdown(system: Fixture.system, appEstimate: nil)
        XCTAssertNil(unknown.apps)
        XCTAssertNil(unknown.other)
        XCTAssertEqual(unknown.potential, usage.potential)
        let stale = RecoveryBreakdown(system: .init(total: 100, freeAndCached: 70, pageable: .max, unused: 90),
                                      appEstimate: .max)
        XCTAssertEqual(stale.free, 70)
        XCTAssertEqual(stale.cached, 0)
        XCTAssertEqual(stale.apps, 30)
        XCTAssertEqual(stale.potential, 100)
        let missing = RecoveryBreakdown(system: .init(total: 0), appEstimate: 200)
        XCTAssertNil(missing.current)
        XCTAssertEqual(missing.percent(missing.potential), "—")
    }

    func testGroupsNestedHelpersAndDescendantsButOnlyQuitsTheApp() throws {
        let groups = Fixture.groups
        XCTAssertEqual(groups.map(\.name), ["Safari", "ruby", "TextEdit"])
        let app = try XCTUnwrap(groups.first)
        XCTAssertEqual(Set(app.processes.map(\.id.pid)), [20, 21, 22])
        XCTAssertEqual(app.targets.map(\.pid), [20])
        XCTAssertEqual(app.footprint, 2_564 * Fixture.mib)
        XCTAssertEqual(app.estimate, 2_360 * Fixture.mib)
        let jobs = groups[1]
        XCTAssertEqual(jobs.targets.count, 10)
        XCTAssertEqual(jobs.estimate, 1_100 * Fixture.mib)
        XCTAssertEqual(Set(groups.flatMap(\.processes).map(\.id)).count, Fixture.processes.count)
        let plan = RecoveryPlan(groups: groups, selection: Set(app.targets + jobs.targets.prefix(2)), limit: nil)
        XCTAssertEqual(plan.estimate, 2_580 * Fixture.mib)
        XCTAssertTrue(plan.hasApps && plan.hasCommands)
        let sent = plan.send(validating: groups) { _, _ in true }
        XCTAssertEqual(Set(sent.map(\.pid)), [20, 100, 101])
    }

    func testTerminalProcessesStayIndependentAndSystemServicesAndHanchoAreExcluded() {
        let shell = "/System/Applications/Utilities/Terminal.app"
        let processes = [
            Fixture.process(90, "/Applications/Hancho.app/Contents/MacOS/Hancho"),
            Fixture.process(91, "/Applications/Hancho.app/Contents/XPCServices/Helper"),
            Fixture.process(92, "/usr/local/bin/worker", parent: 90),
            Fixture.process(93, "/usr/libexec/loginwindow"),
            Fixture.process(94, "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"),
            Fixture.process(95, "\(shell)/Contents/MacOS/Terminal"),
            Fixture.process(96, "/usr/bin/ruby", parent: 95, terminal: true),
            Fixture.process(97, Fixture.ruby, parent: 95, terminal: true),
            Fixture.process(111, "/opt/homebrew/bin/zsh", parent: 95),
            Fixture.process(112, Fixture.ruby, parent: 111),
            Fixture.process(98, "/Applications/Safari.app.bak/Contents/Helper"),
            Fixture.process(99, "/usr/local/Agent.xpc/Contents/MacOS/Agent")
        ]
        let apps = [RecoveryApp(pid: 90, name: "Hancho", bundle: "/Applications/Hancho.app"),
                    RecoveryApp(pid: 95, name: "Terminal", bundle: shell)]
        let groups = RecoveryGroup.groups(processes: processes, apps: apps, ownPID: 90)
        XCTAssertEqual(groups.map(\.name), ["ruby", "Terminal"])
        XCTAssertEqual(groups.first?.targets.map(\.pid), [96, 97, 112])
        XCTAssertEqual(groups.last?.processes.map(\.id.pid), [95, 111])
    }

    func testRevalidatesIdentityAndGroupBeforeSendingAnyRequests() async throws {
        var processes = Fixture.processes
        var requests: [pid_t] = []
        let model = MemoryRecovery(scan: {
            RecoveryGroup.groups(processes: processes, apps: Fixture.apps, ownPID: 88)
        }, readSystem: { Fixture.system }, request: { target, _ in
            requests.append(target.pid)
            return false
        })
        await model.refresh()
        await model.confirm()
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(model.plan.groups.isEmpty)
        model.selection = Set(model.groups.flatMap(\.targets).filter { $0.pid < 104 })
        model.review = model.plan
        XCTAssertTrue(requests.isEmpty)
        // The browser exits. An interpreter is replaced, another PID is
        // recycled, a job exits, and one becomes an app-owned helper.
        processes.removeAll { [20, 100, 101, 102, 103].contains($0.id.pid) }
        processes += [
            Fixture.process(100, "/usr/bin/ruby"),
            Fixture.process(101, Fixture.ruby, start: 80),
            Fixture.process(103, Fixture.ruby, parent: 30),
            Fixture.process(110, Fixture.ruby)
        ]
        await model.confirm()
        XCTAssertEqual(requests, [30])
        XCTAssertNil(model.review)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertTrue(model.message?.contains("0 requests sent") == true)
    }

    func testScanFailureClosesNothingAndCanBeRetried() async {
        var shouldFail = false
        let model = MemoryRecovery(scan: {
            if shouldFail { throw RecoveryProcesses.ScanError.unavailable }
            return Fixture.groups
        }, readSystem: { Fixture.system }, request: { _, _ in XCTFail("Unexpected request"); return false })
        await model.refresh()
        model.selection = Set(model.groups.flatMap(\.targets))
        model.review = model.plan
        shouldFail = true
        await model.confirm()
        XCTAssertTrue(model.message?.contains("Nothing was closed") == true)
        await model.refresh()
        XCTAssertTrue(model.failed)
        XCTAssertTrue(model.groups.isEmpty)
        XCTAssertNil(model.appEstimate)
        shouldFail = false
        await model.refresh()
        XCTAssertFalse(model.failed)
        XCTAssertFalse(model.groups.isEmpty)
        XCTAssertTrue(model.selection.isEmpty)
    }

    func testCannotRequestTerminationOfTheTestHost() throws {
        let own = try XCTUnwrap(RecoveryProcesses.read(getpid()))
        XCTAssertFalse(RecoveryProcesses.requestClose(own.id, in: .command(own.name)))
        XCTAssertNil(RecoveryProcesses.read(1))
    }
}

extension ChatWindowTests {
    func testMemoryRecoveryWindowAndConfirmationUseOnlyFixtureProcesses() async throws {
        let model = MemoryRecovery(scan: { RecoveryFixture.groups }, readSystem: { RecoveryFixture.system },
                                   request: { _, _ in XCTFail("Review must not close anything"); return false })
        let host = NSHostingController(rootView: MemoryRecoveryView(recovery: model))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.title = "Memory Recovery"
        window.setContentSize(NSSize(width: 640, height: 580))
        window.appearance = NSAppearance(named: .aqua)
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentViewController = nil
            window.close()
        }
        try await capture(window, name: "memory-recovery")
        XCTAssertTrue(model.selection.isEmpty)
        let jobs = try XCTUnwrap(model.groups.first { $0.name == "ruby" })
        model.selection = Set(jobs.targets)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 540, height: 420))
        try await capture(window, name: "memory-recovery-small")
        XCTAssertEqual(model.plan.estimate, 1_100 * RecoveryFixture.mib)
        model.review = model.plan
        let deadline = ContinuousClock.now + .seconds(2)
        while window.attachedSheet == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let confirmation = try XCTUnwrap(window.attachedSheet)
        try await capture(confirmation, name: "memory-recovery-confirm")
        model.review = nil
        while window.attachedSheet != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(window.attachedSheet)
    }
}
