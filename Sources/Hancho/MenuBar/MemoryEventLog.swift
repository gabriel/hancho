import Foundation

/// A local troubleshooting buffer. Never log a filename, identifier, chat,
/// model name, raw runtime error or user-supplied string.
struct MemoryEventLog {
    enum Level: String, CaseIterable, Codable {
        case error = "Error", warning = "Warning", info = "Info", debug = "Debug"

        var rank: Int {
            switch self {
            case .error: 0
            case .warning: 1
            case .info: 2
            case .debug: 3
            }
        }
    }

    private(set) var lines: [String] = []

    mutating func record(_ board: MemoryBoard, after previous: MemoryBoard, level: Level) {
        guard !board.options.privacy else { return }
        let sample = board.sample
        let before = previous.sample
        func entry(_ severity: Level, _ value: @autoclosure () -> String) {
            guard severity.rank <= level.rank else { return }
            lines.append("\(sample.date.ISO8601Format()) [\(severity.rawValue)] \(value())")
        }
        func amount(_ bytes: UInt64?) -> String { bytes.map { MemoryReading.bytes($0) } ?? "unavailable" }

        if sample.system.pressure != before.system.pressure {
            let pressure = sample.system.pressure
            let severity: Level = pressure == .normal ? .info : pressure == .warning ? .warning : .error
            entry(severity, "macOS pressure \(MemoryReading.pressure(pressure))")
        }
        if let attempt = sample.attempt, attempt.outcome != nil,
           attempt.started != before.attempt?.started || attempt.outcome != before.attempt?.outcome {
            if let failure = attempt.failure {
                entry(.error, "Attempt failed · \(failure.reason.rawValue) · shortfall \(amount(failure.shortfallBytes))")
            } else if attempt.peakPressure == .critical {
                entry(.error, "Critical pressure during model operation")
            } else if attempt.outcome == "Failed" {
                entry(.error, "Model operation failed")
            }
        }
        if let memory = sample.model?.memory {
            if sample.model?.id != before.model?.id || memory != before.model?.memory {
                let smaller = memory.contextTokens < (memory.previousContextTokens ?? 0)
                entry(smaller ? .warning : .info, "Buffers \(amount(memory.bufferBytes)) · context \(memory.contextTokens) · KV \(memory.quantized ? "Q8" : "F16")")
            }
        } else if before.model?.memory != nil {
            entry(.info, "Model buffers released")
        }
        if sample.falling, !before.falling { entry(.warning, "Free and cached memory falling fast") }
        entry(.debug, "\(MemoryMetric.ram.title) \(amount(sample.system.freeAndCached)) · Metal \(amount(sample.system.metal)) · swap \(amount(sample.system.swap))")
        if lines.count > 100 { lines.removeFirst(lines.count - 100) }
    }
}
