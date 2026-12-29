import AppKit
import Observation
import UserNotifications

struct MemoryNotice: Hashable {
    var metric: MemoryMetric
    var alert: MemoryAlert
    var message: String
}

/// A reading must recover by more than two points before another threshold
/// notification. Escalation to Critical and a new failed attempt still count.
struct MemoryAlertTracker {
    private var active: [MemoryMetric: Set<MemoryAlert>] = [:]
    private var pressure: MemoryReading.Level = .regular
    private var attempt: Date?

    mutating func changes(_ board: MemoryBoard) -> [MemoryNotice] {
        var notices: [MemoryNotice] = []
        var next: [MemoryMetric: Set<MemoryAlert>] = [:]
        let options = board.options
        let rows = board.rows
        let capacities = board.sample.capacities
        for row in rows {
            var prior = active[row.id] ?? []
            var current = row.alerts
            if let limit = capacities[row.id] {
                let left = 100 * Double(limit.total - min(limit.used, limit.total)) / Double(limit.total)
                if current.contains(.critical) { current.insert(.warning) }
                if left <= Double(options.warning + 2), prior.contains(.warning) { current.insert(.warning) }
                if left <= Double(options.critical + 2), prior.contains(.critical) { current.insert(.critical) }
            }
            if row.id == .pressure, row.level > pressure { prior.remove(.pressure) }
            if row.id == .outcome, attempt != board.sample.attempt?.started { prior.remove(.failure) }
            next[row.id] = current
            var new = current.subtracting(prior).intersection(options.notify)
            if new.contains(.critical) { new.remove(.warning) }
            for alert in MemoryAlert.allCases where new.contains(alert) {
                let text = row.isLimit && row.percent != nil ? "\(row.spoken) \(options.amount.rawValue.lowercased())" : row.spoken
                notices.append(MemoryNotice(metric: row.id, alert: alert, message: text))
            }
        }
        active = next
        pressure = rows.first { $0.id == .pressure }?.level ?? .regular
        attempt = board.sample.attempt?.started
        return notices
    }
}

@MainActor @Observable
final class MemoryNotifications: NSObject, UNUserNotificationCenterDelegate {
    private(set) var denied = false
    private(set) var error: String?
    var openUsage: (() -> Void)?

    func authorize() async -> Bool {
        let center = UNUserNotificationCenter.current()
        do {
            let allowed = try await center.requestAuthorization(options: [.alert, .sound])
            denied = !allowed
            error = nil
            return allowed
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func checkPermission() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        denied = status == .denied
    }

    func deliver(_ notices: [MemoryNotice]) {
        guard !notices.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = "Hancho · " + notices[0].alert.rawValue
        content.body = notices.map(\.message).joined(separator: "\n")
        content.sound = .default
        let request = UNNotificationRequest(identifier: "hancho.memory.\(notices[0].metric.rawValue)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let message = error?.localizedDescription {
                Task { @MainActor in self?.error = message }
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             didReceive response: UNNotificationResponse) async {
        await MainActor.run { openUsage?() }
    }
}
