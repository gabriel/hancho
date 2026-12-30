import Foundation
import Observation

/// The available pool is free + cached + pageable. App estimates partition
/// the pageable part of that pool, so the same pages can't extend the bar twice.
struct RecoveryBreakdown {
    let total: UInt64
    let current: UInt64?
    let free: UInt64?
    let cached: UInt64?
    let apps: UInt64?
    let other: UInt64?
    let potential: UInt64?

    init(system: SystemMemorySample, appEstimate: UInt64?) {
        let total = system.total
        self.total = total
        let current = total > 0 ? system.freeAndCached.map { min($0, total) } : nil
        self.current = current
        let free = current.flatMap { available in system.unused.map { min($0, available) } }
        self.free = free
        cached = current.flatMap { available in free.map { available - $0 } }
        let pageable = current.flatMap { available in system.pageable.map { min($0, total - available) } }
        let apps = pageable.flatMap { pages in appEstimate.map { min($0, pages) } }
        self.apps = apps
        other = pageable.flatMap { pages in apps.map { pages - $0 } }
        potential = current.flatMap { available in pageable.map { available + $0 } }
    }

    func percent(_ bytes: UInt64?) -> String {
        guard let bytes, total > 0 else { return "—" }
        return (Double(bytes) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
    }
}

struct RecoveryPlan: Identifiable {
    let id = UUID()
    let groups: [RecoveryGroup]
    let estimate: UInt64

    init(groups: [RecoveryGroup], selection: Set<RecoveryProcess.ID>, limit: UInt64?) {
        self.groups = groups.compactMap { $0.selected(in: selection) }
        estimate = min(limit ?? .max, self.groups.reduce(0) { $0 + $1.estimate })
    }

    var hasCommands: Bool { groups.contains { if case .command = $0.id { true } else { false } } }
    var hasApps: Bool { groups.contains { if case .app = $0.id { true } else { false } } }
    var action: String { hasCommands ? (hasApps ? "Quit & Stop" : "Stop Processes") : "Quit Apps" }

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

    var plan: RecoveryPlan {
        let breakdown = RecoveryBreakdown(system: system, appEstimate: appEstimate)
        return RecoveryPlan(groups: groups, selection: selection, limit: breakdown.apps)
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
            let skipped = review.groups.reduce(0) { $0 + $1.targets.count } - sent.count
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
