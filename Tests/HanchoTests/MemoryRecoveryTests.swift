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
    static let vmService = "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/" +
        "com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"
    static let tartService = "Virtual Machine Service for Tart"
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
        let usage = RecoveryBreakdown(system: Fixture.system, appEstimate: .init(resident: 4 * gib))
        XCTAssertEqual(usage.total, 16 * gib)
        XCTAssertEqual(usage.current, 5 * gib)
        XCTAssertEqual(usage.free, gib)
        XCTAssertEqual(usage.cached, 4 * gib)
        XCTAssertEqual(usage.apps, 4 * gib)
        XCTAssertEqual(usage.other, 2 * gib)
        XCTAssertEqual(usage.potential, 11 * gib)
        XCTAssertEqual(usage.percent(usage.current), "31%")
        XCTAssertEqual(usage.percent(usage.potential), "69%")

        let overlap = RecoveryBreakdown(system: Fixture.system, appEstimate: .init(resident: .max))
        XCTAssertEqual(overlap.apps, 6 * gib)
        XCTAssertEqual(overlap.cappedEstimate(.init(resident: 7 * gib)), 6 * gib)
        XCTAssertEqual(overlap.other, 0)
        XCTAssertEqual(overlap.potential, usage.potential)
        let noApps = RecoveryBreakdown(system: Fixture.system, appEstimate: .init(resident: 0))
        XCTAssertEqual(noApps.apps, 0)
        XCTAssertEqual(noApps.other, 6 * gib)
        let unknown = RecoveryBreakdown(system: Fixture.system, appEstimate: nil)
        XCTAssertNil(unknown.apps)
        XCTAssertNil(unknown.other)
        XCTAssertEqual(unknown.potential, usage.potential)
        let stale = RecoveryBreakdown(system: .init(total: 100, freeAndCached: 70, pageable: .max, unused: 90),
                                      appEstimate: .init(resident: .max))
        XCTAssertEqual(stale.free, 70)
        XCTAssertEqual(stale.cached, 0)
        XCTAssertEqual(stale.apps, 30)
        XCTAssertEqual(stale.potential, 100)
        let missing = RecoveryBreakdown(system: .init(total: 0), appEstimate: .init(resident: 200))
        XCTAssertNil(missing.current)
        XCTAssertEqual(missing.percent(missing.potential), "—")
    }

    func testCompressionUsesPhysicalShareForGroupsAndSelections() throws {
        let mib = Fixture.mib
        var processes = [
            Fixture.process(10, Fixture.ruby, size: 1_000, resident: 300),
            Fixture.process(11, Fixture.ruby, size: 500, resident: 800),
            Fixture.process(12, Fixture.ruby, size: 500, resident: 350)
        ]
        // Only a quarter of the logical bytes currently occupy compressor RAM.
        RecoveryProcess.apportionCompression(&processes, occupied: 400 * mib, logical: 1_600 * mib) { pid in
            switch pid {
            case 10: 600 * mib
            case 11: 400 * mib
            default: nil
            }
        }
        XCTAssertEqual(processes[0].estimate.total, 450 * mib)
        XCTAssertEqual(processes[1].estimate.total, 200 * mib) // Shared mappings can't fill the compressed portion.
        XCTAssertEqual(processes[2].estimate.total, 350 * mib) // No task access.
        let groups = RecoveryGroup.groups(processes: processes, apps: [], ownPID: 88)
        let jobs = try XCTUnwrap(groups.first)
        XCTAssertEqual(jobs.targets.map(\.pid), [10, 12, 11])
        XCTAssertEqual(jobs.footprint, 2_000 * mib)
        XCTAssertEqual(jobs.estimate.total, 1_000 * mib)
        let usage = RecoveryBreakdown(system: Fixture.system, appEstimate: jobs.estimate)
        let plan = RecoveryPlan(groups: groups, selection: [processes[0].id], usage: usage)
        XCTAssertEqual(plan.estimate, 450 * mib)
    }

    func testCompressionBoundsStaleReadingsAndFallsBackWithoutCounters() {
        let mib = Fixture.mib
        var processes = [Fixture.process(10, Fixture.ruby), Fixture.process(11, Fixture.ruby)]
        RecoveryProcess.apportionCompression(&processes, occupied: 0, logical: 0) { _ in
            XCTFail("No compressor sample")
            return nil
        }
        XCTAssertEqual(processes[0].estimate.total, 100 * mib)
        RecoveryProcess.apportionCompression(&processes, occupied: 60 * mib, logical: 100 * mib) { _ in 100 * mib }
        XCTAssertEqual(processes.map { $0.estimate.total }, [30 * mib, 30 * mib])
        RecoveryProcess.apportionCompression(&processes, occupied: 500 * mib, logical: 400 * mib) { _ in 200 * mib }
        XCTAssertEqual(processes[0].estimate.total, processes[0].footprint)

        let gib: UInt64 = 1 << 30
        var large = [Fixture.process(12, Fixture.ruby, size: 8_192, resident: 0)]
        RecoveryProcess.apportionCompression(&large, occupied: 6 * gib, logical: 12 * gib) { _ in 8 * gib }
        XCTAssertEqual(large[0].estimate.total, 4 * gib)
        RecoveryProcess.apportionCompression(&large, occupied: 6 * gib, logical: 12 * gib) { _ in nil }
        XCTAssertEqual(large[0].estimate.total, 0)
    }

    func testOnlyAttributedCompressorRAMExtendsThePageablePool() {
        var system = SystemMemorySample(total: 100, freeAndCached: 30, pageable: 40, compressed: 20)
        let usage = RecoveryBreakdown(system: system, appEstimate: .init(resident: 10, compressed: 15))
        XCTAssertEqual(usage.apps, 25)
        XCTAssertEqual(usage.other, 30)
        XCTAssertEqual(usage.potential, 85)
        let capped = RecoveryBreakdown(system: system, appEstimate: .init(resident: 60, compressed: 25))
        XCTAssertEqual(capped.apps, 60)
        XCTAssertEqual(capped.other, 0)
        XCTAssertEqual(capped.potential, 90)
        XCTAssertEqual(capped.cappedEstimate(.init(resident: 50)), 40)
        XCTAssertEqual(capped.cappedEstimate(.init(compressed: 25)), 20)
        system.compressed = 50
        XCTAssertEqual(RecoveryBreakdown(system: system, appEstimate: .init(compressed: 50)).potential, 100)
    }

    func testGroupsNestedHelpersAndDescendantsButOnlyQuitsTheApp() throws {
        let groups = Fixture.groups
        XCTAssertEqual(groups.map(\.name), ["Safari", "ruby", "TextEdit"])
        let app = try XCTUnwrap(groups.first)
        XCTAssertEqual(Set(app.processes.map(\.id.pid)), [20, 21, 22])
        XCTAssertEqual(app.targets.map(\.pid), [20])
        XCTAssertEqual(app.footprint, 2_564 * Fixture.mib)
        XCTAssertEqual(app.estimate.total, 2_360 * Fixture.mib)
        let jobs = groups[1]
        XCTAssertEqual(jobs.targets.count, 10)
        XCTAssertEqual(jobs.estimate.total, 1_100 * Fixture.mib)
        XCTAssertEqual(Set(groups.flatMap(\.processes).map(\.id)).count, Fixture.processes.count)
        let usage = RecoveryBreakdown(system: Fixture.system, appEstimate: app.estimate + jobs.estimate)
        let plan = RecoveryPlan(groups: groups, selection: Set(app.targets + jobs.targets.prefix(2)), usage: usage)
        XCTAssertEqual(plan.estimate, 2_580 * Fixture.mib)
        XCTAssertEqual(plan.targetCount, 3)
        XCTAssertEqual(plan.action, "Quit & Stop")
        XCTAssertTrue(plan.hasApps && plan.hasCommands)
        let sent = plan.send(validating: groups) { _, _ in true }
        XCTAssertEqual(Set(sent.map(\.pid)), [20, 100, 101])
    }

    func testResponsibleAppIncludesVMAndGPUHelpersOnceWithoutAddingCloseTargets() throws {
        let bundle = "/Users/test/Applications/Tart.app"
        let tart = "\(bundle)/Contents/MacOS/tart"
        let launcher = Fixture.process(40, tart, size: 14)
        let processes = [
            launcher, Fixture.process(41, tart, size: 10),
            Fixture.process(42, Fixture.vmService, size: 8_192),
            Fixture.process(43, Fixture.vmService, size: 3_072),
            Fixture.process(44, "/System/Library/Frameworks/Graphics.framework/GPU", size: 200)
        ]
        let groups = RecoveryGroup.groups(
            processes: processes, apps: [RecoveryApp(pid: 40, name: "Tart", bundle: bundle)], ownPID: 88,
            responsiblePID: { [42: 40, 43: 41, 44: 41][$0] }
        )
        XCTAssertEqual(groups.count, 1)
        let tartGroup = try XCTUnwrap(groups.first)
        XCTAssertEqual(tartGroup.name, "Tart")
        XCTAssertEqual(tartGroup.processes.map(\.id.pid), [42, 43, 44, 40, 41])
        XCTAssertEqual(tartGroup.footprint, (11 << 30) + 224 * Fixture.mib)
        XCTAssertEqual(tartGroup.estimate.total, 24 * Fixture.mib)
        XCTAssertEqual(tartGroup.targets, [launcher.id])
        let plan = RecoveryPlan(groups: groups, selection: Set(processes.map(\.id)),
                                usage: .init(system: Fixture.system, appEstimate: tartGroup.estimate))
        XCTAssertEqual(plan.send(validating: groups) { _, _ in true }, [launcher.id])

        let headless = RecoveryGroup.groups(processes: processes, apps: [], ownPID: 88,
                                            responsiblePID: { _ in 41 })
        XCTAssertEqual(headless.map(\.name), ["Tart"])
        XCTAssertEqual(headless.first?.footprint, tartGroup.footprint)
        XCTAssertEqual(headless.first?.estimate.total, 0)
        XCTAssertTrue(headless.flatMap(\.targets).isEmpty)
    }

    func testDetachedServicesRespectOwnerIdentityAndFallBackToBackground() throws {
        let processes = [
            Fixture.process(20, "\(Fixture.browser)/Contents/MacOS/Safari", start: 20),
            Fixture.process(88, "/Applications/Hancho.app/Contents/MacOS/Hancho"),
            Fixture.process(50, "/usr/libexec/WebContent", start: 21),
            Fixture.process(51, "/usr/libexec/OlderThanApp", start: 19),
            Fixture.process(52, "/usr/libexec/OwnerExited"),
            Fixture.process(53, "/usr/libexec/HanchoHelper"),
            Fixture.process(54, "/usr/libexec/Self"),
            Fixture.process(55, "/usr/libexec/Unavailable")
        ]
        let owners: [pid_t: pid_t] = [50: 20, 51: 20, 52: 999, 53: 88, 54: 54, 55: -1]
        let groups = RecoveryGroup.groups(processes: processes, apps: Fixture.apps, ownPID: 88,
                                          responsiblePID: { owners[$0] })
        let app = try XCTUnwrap(groups.first { $0.id == .app(Fixture.browser) })
        XCTAssertEqual(app.processes.map(\.id.pid), [20, 50])
        let background = try XCTUnwrap(groups.first { $0.id == .background })
        XCTAssertEqual(background.processes.map(\.id.pid), [51, 52, 54, 55])
        XCTAssertNil(background.selected(in: Set(processes.map(\.id))))
        XCTAssertEqual(groups.flatMap(\.targets).map(\.pid), [20])
        XCTAssertEqual(groups.flatMap(\.processes).count, 6)
    }

    func testVirtualMachinesShowFullFootprintWithoutBecomingCloseTargets() throws {
        let bundle = "/Users/test/Applications/tart.app"
        let launcher = Fixture.process(40, "\(bundle)/Contents/MacOS/tart", size: 14)
        let processes = [
            launcher,
            Fixture.process(41, Fixture.vmService, size: 3_072),
            Fixture.process(42, Fixture.vmService, size: 8_192, resident: 100),
            Fixture.process(43, Fixture.vmService, size: 512)
        ]
        let groups = RecoveryGroup.groups(processes: processes, apps: [
            RecoveryApp(pid: 40, name: "Tart", bundle: bundle)
        ], ownPID: 88, vmServiceName: { pid in
            pid == 43 ? "Virtual Machine Service for Another App" : Fixture.tartService
        })
        XCTAssertEqual(groups.count, 3)
        let vms = try XCTUnwrap(groups.first)
        XCTAssertEqual(vms.name, Fixture.tartService)
        XCTAssertEqual(vms.footprint, 11 << 30)
        XCTAssertEqual(vms.processes.map(\.id.pid), [42, 41])
        XCTAssertTrue(vms.targets.isEmpty)
        XCTAssertEqual(vms.estimate.total, 0)
        let estimate = groups.reduce(RecoveryEstimate()) { $0 + $1.estimate }
        XCTAssertEqual(estimate.total, launcher.estimate.total)
        let usage = RecoveryBreakdown(system: Fixture.system, appEstimate: estimate)
        let plan = RecoveryPlan(groups: groups, selection: Set(processes.map(\.id)), usage: usage)
        XCTAssertEqual(plan.groups.map(\.id), [.app(bundle)])
        XCTAssertEqual(plan.estimate, launcher.estimate.total)
        XCTAssertEqual(plan.send(validating: groups) { _, _ in true }, [launcher.id])
    }

    func testAnonymousVMAndUnrelatedServicesStaySeparateWithoutAttribution() {
        let groups = RecoveryGroup.groups(processes: [
            Fixture.process(50, Fixture.vmService),
            Fixture.process(51, "/opt/tools" + Fixture.vmService),
            Fixture.process(52, Fixture.vmService + "Helper")
        ], apps: [], ownPID: 88)
        XCTAssertEqual(groups.map(\.name), ["Background Services", "Virtual Machine Service"])
        XCTAssertEqual(groups.first?.processes.map(\.id.pid), [51, 52])
        XCTAssertEqual(groups.last?.processes.map(\.id.pid), [50])
        XCTAssertTrue(groups.flatMap(\.targets).isEmpty)
    }

    func testTerminalJobsStayIndependentAndBackgroundServicesAreReadOnly() {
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
        let groups = RecoveryGroup.groups(processes: processes, apps: apps, ownPID: 90,
                                          responsiblePID: { [96, 97, 112].contains($0) ? 95 : nil })
        XCTAssertEqual(groups.map(\.name), ["Background Services", "ruby", "Terminal"])
        XCTAssertEqual(groups.first?.processes.map(\.id.pid), [93, 94, 98, 99])
        XCTAssertEqual(groups.first?.estimate.total, 0)
        XCTAssertEqual(groups.flatMap(\.targets).map(\.pid), [96, 97, 112, 95])
        XCTAssertEqual(groups.last?.processes.map(\.id.pid), [95, 111])
    }

    func testAppSelectionCoversOnlyReviewedInstancesAndNeverTheirHelpers() throws {
        let path = "\(Fixture.browser)/Contents/MacOS/Safari"
        let apps = Fixture.apps + [RecoveryApp(pid: 40, name: "Safari", bundle: Fixture.browser)]
        let processes = Fixture.processes + [Fixture.process(40, path)]
        let groups = RecoveryGroup.groups(processes: processes, apps: apps, ownPID: 88)
        let browser = try XCTUnwrap(groups.first { $0.id == .app(Fixture.browser) })
        XCTAssertEqual(Set(browser.targets.map(\.pid)), [20, 40])
        XCTAssertEqual(Set(browser.processes.map(\.id.pid)), [20, 21, 22, 40])
        let usage = RecoveryBreakdown(system: Fixture.system, appEstimate: browser.estimate)
        let plan = RecoveryPlan(groups: groups, selection: Set(browser.targets), usage: usage)
        XCTAssertEqual(plan.action, "Quit Apps")
        let live = RecoveryGroup.groups(
            processes: processes + [Fixture.process(50, path)],
            apps: apps + [RecoveryApp(pid: 50, name: "Safari", bundle: Fixture.browser)],
            ownPID: 88
        )
        let sent = plan.send(validating: live) { _, _ in true }
        XCTAssertEqual(Set(sent.map(\.pid)), [20, 40])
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

    func testConfirmationKeepsNewJobsOutAndRefreshesAfterRequests() async throws {
        let initial = Fixture.groups
        let jobs = try XCTUnwrap(initial.first { $0.id == .command("ruby") })
        let running = Fixture.processes + [Fixture.process(125, Fixture.ruby)]
        var requests: [pid_t] = []
        var scans = 0
        let model = MemoryRecovery(scan: {
            scans += 1
            if scans == 1 { return initial }
            let current = running.filter { !requests.contains($0.id.pid) }
            return RecoveryGroup.groups(processes: current, apps: Fixture.apps, ownPID: 88)
        }, readSystem: { Fixture.system }, request: { target, _ in
            requests.append(target.pid)
            return true
        })
        await model.refresh()
        model.selection = Set(jobs.targets)
        model.review = model.plan
        XCTAssertTrue(requests.isEmpty)
        await model.confirm()
        XCTAssertEqual(requests, Array(100...109))
        XCTAssertEqual(model.groups.first { $0.id == jobs.id }?.targets.map(\.pid), [125])
        XCTAssertTrue(model.message?.contains("10 requests sent") == true)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertNil(model.review)
        XCTAssertFalse(model.busy)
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
        XCTAssertNotNil(RecoveryProcesses.compressedBytes(getpid()))
        let own = try XCTUnwrap(RecoveryProcesses.read(getpid()))
        XCTAssertFalse(RecoveryProcesses.requestClose(own.id, in: .command(own.name)))
        XCTAssertNil(RecoveryProcesses.read(1))
    }
}

extension ChatWindowTests {
    func testMemoryRecoveryWindowAndConfirmationUseOnlyFixtureProcesses() async throws {
        let groups = RecoveryGroup.groups(
            processes: RecoveryFixture.processes + [
                RecoveryFixture.process(41, RecoveryFixture.vmService, size: 768),
                RecoveryFixture.process(42, "/usr/libexec/BackgroundHelper", size: 256)
            ],
            apps: RecoveryFixture.apps, ownPID: 88, vmServiceName: { _ in RecoveryFixture.tartService }
        )
        let model = MemoryRecovery(scan: { groups }, readSystem: { RecoveryFixture.system },
                                   request: { _, _ in XCTFail("Review must not close anything"); return false })
        let host = NSHostingController(rootView: MemoryRecoveryView(recovery: model, attributionAvailable: true))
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
        // Exercise the group checkbox, disclosure and first child in the
        // hosted fixture window. Even the confirmation uses a fake request.
        try click(NSPoint(x: 32, y: window.frame.height - 294), in: window)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 540, height: 420))
        try await capture(window, name: "memory-recovery-small")
        XCTAssertEqual(model.selection, Set(jobs.targets))
        XCTAssertEqual(model.plan.estimate, 1_100 * RecoveryFixture.mib)
        try click(NSPoint(x: 110, y: window.frame.height - 294), in: window)
        try await Task.sleep(for: .milliseconds(160))
        try click(NSPoint(x: 78, y: window.frame.height - 335), in: window)
        window.setContentSize(NSSize(width: 640, height: 580))
        try await capture(window, name: "memory-recovery-expanded")
        XCTAssertEqual(model.selection, Set(jobs.targets.dropFirst()))
        XCTAssertEqual(model.plan.estimate, 990 * RecoveryFixture.mib)
        try click(NSPoint(x: window.frame.width - 88, y: 47), in: window)
        let deadline = ContinuousClock.now + .seconds(2)
        while window.attachedSheet == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let confirmation = try XCTUnwrap(window.attachedSheet)
        try await capture(confirmation, name: "memory-recovery-confirm")
        XCTAssertEqual(model.review?.groups.first?.targets, Array(jobs.targets.dropFirst()))
        try click(NSPoint(x: 225, y: 34), in: confirmation)
        let dismissDeadline = ContinuousClock.now + .seconds(2)
        while window.attachedSheet != nil && ContinuousClock.now < dismissDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(model.review)
        XCTAssertEqual(model.selection, Set(jobs.targets.dropFirst()))

        host.rootView = MemoryRecoveryView(recovery: model, attributionAvailable: false)
        try await capture(window, name: "memory-recovery-attribution-unavailable")
    }
}
