import Foundation
import FritzChatCore
import FritzChatUI

struct MemoryReading: Identifiable {
    enum Level: Int, Comparable {
        case regular, warning, critical
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let id: MemoryMetric
    var label: String
    var value: String
    var compact: String
    var help: String
    var fraction: Double?
    var peak: Double?
    var percent: String?
    var level = Level.regular
    var alerts = Set<MemoryAlert>()
    var isLimit = false

    init(_ id: MemoryMetric, _ value: String, _ compact: String? = nil, help: String = "") {
        self.id = id
        label = id.title
        self.value = value
        self.compact = compact ?? value
        self.help = help
    }

    var spoken: String {
        [label, percent, value].compactMap { $0 }.joined(separator: ", ")
    }

    func isPriority(_ options: MemoryOptions) -> Bool {
        !alerts.isDisjoint(with: options.priority)
    }

    static func bytes(_ bytes: UInt64, compact: Bool = false) -> String {
        let units: [(String, UInt64)] = [("TiB", 1 << 40), ("GiB", 1 << 30), ("MiB", 1 << 20), ("KiB", 1 << 10)]
        let unit = units.first { bytes >= $0.1 } ?? ("B", 1)
        let amount = Double(bytes) / Double(unit.1)
        let number = amount.formatted(.number.precision(.fractionLength(0...(compact ? 1 : 2))))
        return compact ? number + unit.0.prefix(1) : "\(number) \(unit.0)"
    }

    static func tokens(_ count: UInt64) -> String {
        if count < 1024 { return count.formatted() }
        return (Double(count) / 1024).formatted(.number.precision(.fractionLength(0...1))) + "K"
    }

    static func pressure(_ level: DispatchSource.MemoryPressureEvent?) -> String {
        switch level {
        case .normal: "Normal"
        case .warning: "Warning"
        case .critical: "Critical"
        default: "—"
        }
    }
}

struct MemoryDetail: Identifiable {
    var id: String
    var value: String

    init(_ label: String, _ value: String) {
        self.id = label
        self.value = value
    }
}

struct MemoryCard: Identifiable {
    var id: MemorySource
    var title: String
    var subtitle: String?
    var readings: [MemoryReading]
    var details: [MemoryDetail]

    func visibleReadings(expanded: Bool, pins: Set<MemoryMetric>, showsRAM: Bool) -> [MemoryReading] {
        let candidates = readings.filter { showsRAM || $0.id != .ram }
        let visible = candidates.filter { expanded || !$0.id.inDetails || pins.contains($0.id) }
        return visible.isEmpty ? candidates : visible
    }
}

struct MemoryBoard {
    let sample: MemorySample
    let options: MemoryOptions
    let layout: MemoryLayoutChoice
    private(set) var cards: [MemoryCard] = []

    init(sample: MemorySample, options: MemoryOptions, layout: MemoryLayoutChoice) {
        self.sample = sample
        self.options = options
        self.layout = layout
        let readings = makeReadings()
        var seen = Set<MemorySource>()
        for source in layout.sources {
            let group = options.group(source)
            guard seen.insert(group).inserted else { continue }
            let members = layout.sources.filter { options.group($0) == group }
            let rows = members.flatMap { layout.ordered($0) }
                .filter { !layout.hidden.contains($0) }.compactMap { readings[$0] }
            guard !rows.isEmpty else { continue }
            let details = members.flatMap { details(for: $0) }
            cards.append(MemoryCard(id: group, title: title(group), subtitle: subtitle(group), readings: rows, details: details))
        }
    }

    func title(_ source: MemorySource) -> String {
        if source == .model, let model = sample.model {
            return options.privacy ? "Local Model" : model.toolbarName
        }
        if source == .attempt, let attempt = sample.attempt {
            return attempt.outcome == nil ? attempt.operation : "Last \(attempt.operation.lowercased())"
        }
        return source.rawValue
    }

    func subtitle(_ source: MemorySource) -> String? {
        switch source {
        case .system: MemoryReading.bytes(sample.system.total)
        case .model: sample.model?.phase == .starting ? nil : sample.model?.title
        case .context: sample.model?.memory.map { $0.quantized ? "8-bit KV" : "16-bit KV" }
        case .metal: "Hancho"
        case .swap: sample.seconds.map { "Last \(Int($0.rounded()))s" }
        case .attempt: sample.attempt.map { timestamp($0.started) }
        }
    }

    func timestamp(_ date: Date) -> String {
        if options.time == .relative {
            let seconds = max(0, Int(sample.date.timeIntervalSince(date)))
            if seconds < 60 { return seconds < 2 ? "Just now" : "\(seconds)s ago" }
            if seconds < 3600 { return "\(seconds / 60)m ago" }
            if seconds < 86400 { return "\(seconds / 3600)h ago" }
            return "\(seconds / 86400)d ago"
        }
        let formatter = DateFormatter()
        switch options.clock {
        case .auto: formatter.timeStyle = .short
        case .twelve: formatter.dateFormat = "h:mm a"
        case .twentyFour: formatter.dateFormat = "HH:mm"
        }
        return formatter.string(from: date)
    }

    var rows: [MemoryReading] { cards.flatMap(\.readings) }

    /// Keep the displayed order for ties. A pin does not suppress an alert.
    var priority: [MemoryReading] {
        rows.filter { $0.isPriority(options) }.sorted {
            if $0.level != $1.level { return $0.level > $1.level }
            return ($0.fractionLeft(options) ?? 1) < ($1.fractionLeft(options) ?? 1)
        }
    }

    var pinned: [MemoryReading] {
        rows.filter { layout.pins.contains($0.id) && !isOnPriority($0) }
    }

    /// RAM and pressure already have a permanent place above the menu controls.
    var highlights: [MemoryReading] {
        var readings = priority
        if readings.contains(where: { $0.id == .outcome }) {
            readings += rows.filter { $0.id == .systemShortfall || $0.id == .metalShortfall }
        }
        return (readings + pinned).filter { $0.id != .ram && $0.id != .pressure }
    }

    /// Shortfalls accompany a failed attempt. They can be pinned independently
    /// without duplicating the diagnostic or sending a second notification.
    private func isOnPriority(_ row: MemoryReading) -> Bool {
        if row.id == .systemShortfall || row.id == .metalShortfall {
            return rows.contains { $0.id == .outcome && $0.isPriority(options) }
        }
        return row.isPriority(options)
    }

    var strip: [MemoryCard] {
        guard !options.privacy, options.maxSources > 0 else { return [] }
        return Array(cards.compactMap { card -> MemoryCard? in
            var result = card
            result.readings = card.readings.filter {
                layout.pins.contains($0.id) && (!options.priorityOnly || isOnPriority($0))
            }
            return result.readings.isEmpty ? nil : result
        }.prefix(options.maxSources))
    }

    private func makeReadings() -> [MemoryMetric: MemoryReading] {
        typealias Reading = MemoryReading
        var result: [MemoryMetric: Reading] = [:]
        func bytes(_ id: MemoryMetric, _ count: UInt64?, _ help: String) {
            guard let count else { return }
            result[id] = Reading(id, Reading.bytes(count), Reading.bytes(count, compact: true), help: help)
        }

        let system = sample.system
        for (metric, amount) in sample.capacities {
            let remaining = amount.total - min(amount.used, amount.total)
            let value = options.amount == .left ? remaining : amount.used
            let fraction = Double(value) / Double(amount.total)
            let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
            let text = metric == .usage ? "\(value.formatted()) tokens" : Reading.bytes(value)
            var reading = Reading(metric, text, percent)
            reading.fraction = fraction
            reading.percent = percent
            reading.peak = options.peakMarks ? sample.peaks[metric].map { options.amount == .left ? max(0, 1 - $0) : $0 } : nil
            reading.isLimit = true
            switch metric {
            case .ram:
                if options.amount == .used { reading.label = "RAM used" }
                reading.help = "\(Reading.bytes(remaining)) free and cached of \(Reading.bytes(amount.total)). Excludes pageable app memory."
                if sample.falling { reading.alerts.insert(.falling) }
            case .metal:
                reading.label = options.amount == .left ? "Metal margin" : "Allocated"
                if amount.used > amount.total, options.amount == .left {
                    let over = amount.used - amount.total
                    reading.label = "Over target"
                    reading.value = Reading.bytes(over)
                    reading.compact = "+" + Reading.bytes(over, compact: true)
                    reading.percent = nil
                }
                reading.help = "\(Reading.bytes(amount.used)) allocated by Hancho against Metal’s \(Reading.bytes(amount.total)) recommendation. Already part of unified memory."
            case .usage:
                reading.label = options.amount == .left ? "Room left" : "Last turn"
                reading.help = "\(amount.used.formatted()) input and output tokens in the last completed turn, compared with the current \(amount.total.formatted())-token window."
            default: break
            }
            if Double(remaining) * 100 <= Double(amount.total) * Double(options.critical) {
                reading.level = .critical
                reading.alerts.insert(.critical)
            } else if Double(remaining) * 100 <= Double(amount.total) * Double(options.warning) {
                reading.level = .warning
                reading.alerts.insert(.warning)
            }
            result[metric] = reading
        }
        if result[.ram] == nil { result[.ram] = Reading(.ram, "—", help: "Memory statistics unavailable.") }
        var pressure = Reading(.pressure, Reading.pressure(system.pressure), help: "Pressure reported by macOS, independent of your alert thresholds.")
        if system.pressure == .warning || system.pressure == .critical {
            pressure.level = system.pressure == .warning ? .warning : .critical
            pressure.alerts.insert(.pressure)
        }
        result[.pressure] = pressure
        bytes(.pageable, system.pageable, "Apps are using these pages. macOS can compress them or move them to disk.")
        if let free = system.freeAndCached, let pageable = system.pageable {
            bytes(.available, free + pageable, "Free and cached pages plus pageable app memory. Using all of it can cause swapping.")
        }
        bytes(.wired, system.wired, "Pages that must stay in physical memory.")
        bytes(.compressed, system.compressed, "Physical memory occupied by compressed pages.")
        bytes(.unused, system.unused, "Free pages excluding speculative file reads.")
        bytes(.host, system.hostEstimate, "The ordinary load budget before reserves.")
        bytes(.recommended, system.recommended, "Metal’s recommended working set, shared with the CPU.")
        bytes(.swap, system.swap, "System-wide space used on disk for virtual memory.")
        bytes(.swapIn, sample.swapInDelta, "Data read from swap since the previous memory sample.")
        bytes(.swapOut, sample.swapOutDelta, "Data written to swap since the previous memory sample.")
        if let model = sample.model {
            if let memory = model.memory {
                bytes(.buffers, memory.bufferBytes, "Allocated weights, KV cache, state and compute buffers. Excludes disk-backed weights.")
                if system.total > 0 {
                    let share = Double(memory.bufferBytes) / Double(system.total)
                    result[.buffers]?.fraction = share
                    result[.buffers]?.percent = share.formatted(.percent.precision(.fractionLength(0)))
                    result[.buffers]?.help += " Percentage of installed RAM."
                }
                bytes(.weights, memory.weightBytes, "Weights allocated in memory.")
                bytes(.cache, memory.contextBytes, "KV cache including any recurrent state.")
                bytes(.compute, memory.computeBytes, "Working space for processing the prompt and generating tokens.")
                if memory.mappedBytes > 0 { bytes(.mapped, memory.mappedBytes, "Read from disk on demand. Excluded from model buffers.") }
                let tokens = UInt64(memory.contextTokens)
                result[.window] = Reading(.window, "\(tokens.formatted()) tokens", Reading.tokens(tokens),
                                          help: "Usable context now. Hancho can resize it between turns.")
                if !layout.hidden.contains(.usage), let usage = result[.usage] {
                    result[.window]?.fraction = usage.fraction
                    result[.window]?.peak = usage.peak
                }
                if let usage = model.lastUsage {
                    let reused = usage.cachedInputTokens
                    var reading = Reading(.reused, "\(reused.formatted()) tokens", Reading.tokens(reused),
                                          help: "Reused input is already included in the prompt.")
                    if usage.inputTokens > 0 {
                        reading.fraction = Double(reused) / Double(usage.inputTokens)
                        reading.percent = reading.fraction?.formatted(.percent.precision(.fractionLength(0)))
                    }
                    result[.reused] = reading
                }
                if let micro = memory.microbatchTokens {
                    result[.microbatch] = Reading(.microbatch, "\(micro.formatted()) tokens", micro.formatted(),
                                                  help: "Physical batch size reported by the loaded context.")
                }
                result[.precision] = Reading(.precision, memory.quantized ? "8-bit · Q8_0" : "16-bit · F16", memory.quantized ? "Q8" : "F16")
                if let before = memory.previousContextTokens, before > 0 {
                    var resize = Reading(.resize, "\(before.formatted()) → \(tokens.formatted())", Reading.tokens(tokens),
                                         help: "Most recent change to the idle context window.")
                    if before > memory.contextTokens { resize.alerts.insert(.resize) }
                    result[.resize] = resize
                }
                if let transferred = memory.fit?.transferBytes, transferred > 0 {
                    bytes(.transfer, transferred, "State copied while resizing. The weights stayed loaded.")
                }
            } else if model.phase == .starting {
                var progress = Reading(.buffers, model.title, model.loadingPercentage ?? "…")
                progress.label = "Loading model"
                progress.fraction = model.loadProgress
                progress.help = model.title
                result[.buffers] = progress
            } else {
                result[.buffers] = Reading(.buffers, model.title, "—")
            }
        }
        if let attempt = sample.attempt {
            let outcome = attempt.outcome ?? "In progress"
            var reading = Reading(.outcome, outcome, attempt.outcome == nil ? "…" : "OK")
            if attempt.failure != nil || !["In progress", "Loaded", "Completed", "Stopped"].contains(outcome) {
                reading.compact = "!"
                reading.level = .critical
                reading.alerts.insert(.failure)
            }
            result[.outcome] = reading
            result[.peakPressure] = Reading(.peakPressure, Reading.pressure(attempt.peakPressure), help: "Highest macOS pressure observed during this attempt.")
            if let failure = attempt.failure, failure.reason != .pressure, let fit = failure.fit {
                let help = "Estimated additional space needed at the time of the attempt. RAM and Metal shortfalls overlap."
                if fit.systemBytes > fit.systemLimitBytes { bytes(.systemShortfall, fit.systemBytes - fit.systemLimitBytes, help) }
                if fit.metalBytes > fit.metalLimitBytes { bytes(.metalShortfall, fit.metalBytes - fit.metalLimitBytes, help) }
            }
        }
        // Never substitute a different metric for a saved pin. During a
        // load or before the first reply, maintain its place with a dash.
        // Unloading removes the whole model, including context readings.
        for id in layout.pins where result[id] == nil {
            switch id.source {
            case .model, .context: guard sample.model != nil else { continue }
            case .attempt: continue // A fit without a shortfall has nothing to report.
            case .system, .swap, .metal: break
            }
            result[id] = Reading(id, "—", help: "No current reading.")
        }
        return result
    }
}

private extension MemoryReading {
    func fractionLeft(_ options: MemoryOptions) -> Double? {
        guard isLimit, let fraction else { return nil }
        return options.amount == .left ? fraction : 1 - min(1, fraction)
    }
}

extension MemoryBoard {
    fileprivate func details(for source: MemorySource) -> [MemoryDetail] {
        var rows: [MemoryDetail] = []
        func row(_ key: String, _ value: String) { rows.append(MemoryDetail(key, value)) }
        func bytes(_ value: UInt64) -> String { MemoryReading.bytes(value) }
        func fitDetails(_ fit: LocalModelFit) {
            if let minimum = fit.minimumContextTokens, let target = fit.targetContextTokens, minimum > 0, minimum < target {
                row("Min / target", "\(minimum.formatted()) / \(target.formatted())")
            }
            row("RAM / budget", "\(bytes(fit.systemBytes)) / \(bytes(fit.systemLimitBytes))")
            row(fit.expandedMetal ? "Metal / raised" : "Metal / budget", "\(bytes(fit.metalBytes)) / \(bytes(fit.metalLimitBytes))")
            if fit.checkedAfterLoad == true, let ram = fit.contextSystemLimitBytes, let metal = fit.contextMetalLimitBytes {
                row("Context RAM / Metal", "\(bytes(ram)) / \(bytes(metal))")
            }
        }
        switch source {
        case .model:
            guard let model = sample.model else { return [] }
            if !options.privacy { row("Model", model.name) }
            if let memory = model.memory, let fit = memory.fit {
                let method: String
                if let old = memory.previousContextTokens, old > 0 { method = "Idle resize" }
                else if fit.transferBytes > 0 { method = "State transfer" }
                else if fit.pageable, fit.checkedAfterLoad == true, let min = fit.minimumContextTokens,
                        fit.contextTokens > min { method = "Expanded after load" }
                else { method = fit.pageable ? "Minimum window" : "Automatic" }
                row("Fit", method)
                fitDetails(fit)
            }
        case .context:
            guard let memory = sample.model?.memory else { return [] }
            if let batch = memory.batchTokens { row("Batch", "\(batch.formatted()) tokens") }
            if let allocated = memory.allocatedTokens, allocated != memory.contextTokens {
                row("Allocated", "\(allocated.formatted()) tokens")
            }
            if memory.extraContextTokens > 0 {
                row("Block rounding", "+\(memory.extraContextTokens.formatted()) tokens")
            }
            if let usage = sample.model?.lastUsage, !layout.hidden.contains(.usage) {
                row("Input / output", "\(usage.inputTokens.formatted()) / \(usage.outputTokens.formatted())")
            }
            if let before = memory.previousBufferBytes, !layout.hidden.contains(.resize) {
                if before > memory.bufferBytes { row("Buffers released", bytes(before - memory.bufferBytes)) }
                else { row("Buffers added", bytes(memory.bufferBytes - before)) }
                if (memory.previousContextTokens ?? 0) > memory.contextTokens { row("Cache at resize", "Cleared") }
            }
        case .attempt:
            guard let attempt = sample.attempt else { return [] }
            if !options.privacy { row("Model", attempt.modelName) }
            if let failure = attempt.failure, failure.reason != .pressure, let fit = failure.fit {
                row("Requested", "\(fit.contextTokens.formatted()) tokens")
                row("Microbatch / KV", "\(fit.microbatchTokens.formatted()) / \(fit.quantized ? "Q8_0" : "F16")")
                fitDetails(fit)
            }
        default: break
        }
        return rows
    }
}
