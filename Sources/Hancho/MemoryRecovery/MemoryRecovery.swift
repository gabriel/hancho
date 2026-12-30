import Foundation
import Observation

/// The available pool is free + cached + pageable. App estimates partition
/// the pageable part of that pool, so the same pages can't extend the bar twice.
struct RecoveryBreakdown {
    let total: UInt64
    private(set) var current: UInt64?
    private(set) var free: UInt64?
    private(set) var cached: UInt64?
    private(set) var apps: UInt64?
    private(set) var other: UInt64?
    private(set) var potential: UInt64?

    init(system: SystemMemorySample, appEstimate: UInt64?) {
        total = system.total
        guard total > 0, let freeAndCached = system.freeAndCached else { return }
        let available = min(total, freeAndCached)
        current = available
        if let unused = system.unused {
            let unused = min(unused, available)
            free = unused
            cached = available - unused
        }
        guard let pageable = system.pageable else { return }
        let recoverable = min(pageable, total - available)
        potential = available + recoverable
        if let appEstimate {
            let closable = min(appEstimate, recoverable)
            apps = closable
            other = recoverable - closable
        }
    }

    func percent(_ bytes: UInt64?) -> String {
        guard let bytes, total > 0 else { return "—" }
        return (Double(bytes) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
    }

    func cappedEstimate(_ bytes: UInt64) -> UInt64 {
        min(apps ?? .max, bytes)
    }
}

struct RecoveryPlan: Identifiable {
    let id = UUID()
    let groups: [RecoveryGroup]
    let estimate: UInt64

    init(groups: [RecoveryGroup], selection: Set<RecoveryProcess.ID>, usage: RecoveryBreakdown) {
        self.groups = groups.compactMap { $0.selected(in: selection) }
        estimate = usage.cappedEstimate(self.groups.reduce(0) { $0 + $1.estimate })
    }

    var targetCount: Int { groups.reduce(0) { $0 + $1.targets.count } }
    var hasCommands: Bool { groups.contains { if case .command = $0.id { true } else { false } } }
    var hasApps: Bool { groups.contains { if case .app = $0.id { true } else { false } } }
    var action: String {
        if hasApps && hasCommands { return "Quit & Stop" }
        if hasApps { return targetCount == 1 ? "Quit App" : "Quit Apps" }
        return targetCount == 1 ? "Stop Process" : "Stop Processes"
    }

    // Resolve the exact reviewed targets again, including their role. Never
    // extend a request to new members of a group or a newly relaunched app.
    func send(validating live: [RecoveryGroup],
              request: (RecoveryProcess.ID, RecoveryGroup.ID) -> Bool) -> Set<RecoveryProcess.ID> {
        var sent = Set<RecoveryProcess.ID>()
        for group in groups {
            guard let fresh = live.first(where: { $0.id == group.id }) else { continue }
            let eligible = Set(fresh.targets)
            for target in group.targets where eligible.contains(target) && !sent.contains(target) {
                if request(target, group.id) { sent.insert(target) }
            }
        }
        return sent
    }
}

@MainActor @Observable
final class MemoryRecovery {
    private let scan: () async throws -> [RecoveryGroup]
    private let readSystem: () -> SystemMemorySample
    private let request: (RecoveryProcess.ID, RecoveryGroup.ID) -> Bool
    private(set) var groups: [RecoveryGroup] = []
    private(set) var system = SystemMemorySample(total: 0)
    private(set) var busy = false
    private(set) var failed = false
    private(set) var message: String?
    var selection = Set<RecoveryProcess.ID>()
    var review: RecoveryPlan?

    init(scan: @escaping () async throws -> [RecoveryGroup] = RecoveryProcesses.scan,
         readSystem: @escaping () -> SystemMemorySample = SystemMemorySample.read,
         request: @escaping (RecoveryProcess.ID, RecoveryGroup.ID) -> Bool = RecoveryProcesses.requestClose) {
        self.scan = scan
        self.readSystem = readSystem
        self.request = request
    }

    var appEstimate: UInt64? { failed ? nil : groups.reduce(0) { $0 + $1.estimate } }

    var breakdown: RecoveryBreakdown { .init(system: system, appEstimate: appEstimate) }

    var plan: RecoveryPlan {
        RecoveryPlan(groups: groups, selection: selection, usage: breakdown)
    }

    func refresh() async {
        guard !busy, review == nil else { return }
        busy = true
        defer { busy = false }
        message = nil
        await reload()
    }

    func confirm() async {
        guard let review, !busy else { return }
        self.review = nil
        busy = true
        defer { busy = false }
        message = nil
        do {
            let current = try await scan()
            try Task.checkCancellation()
            let sent = review.send(validating: current, request: request)
            let skipped = review.targetCount - sent.count
            if !sent.isEmpty { try await Task.sleep(for: .seconds(1)) }
            await reload()
            let remaining = sent.intersection(groups.flatMap(\.targets)).count
            var status = sent.count == 1 ? "1 request sent." : "\(sent.count) requests sent."
            if skipped > 0 { status += " \(skipped) changed, exited or couldn’t be closed." }
            if remaining > 0 { status += " \(remaining) still running. Check for save prompts or refresh." }
            message = status
        } catch is CancellationError {
            return
        } catch {
            message = "Couldn’t verify the running processes. Nothing was closed. Refresh to try again."
        }
    }

    private func reload() async {
        selection.removeAll()
        do {
            groups = try await scan()
            failed = false
        } catch {
            groups = []
            failed = true
        }
        system = readSystem()
    }
}
