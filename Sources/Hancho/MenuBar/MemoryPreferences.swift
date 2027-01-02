import Foundation
import Observation

enum MemorySource: String, CaseIterable, Codable {
    case system = "Unified Memory"
    case model = "Model"
    case context = "Context"
    case metal = "Metal"
    case swap = "Swap"
    case attempt = "Last Attempt"

    var symbol: String {
        switch self {
        case .system: "memorychip"
        case .model: "cpu"
        case .context: "square.stack.3d.up"
        case .metal: "display"
        case .swap: "arrow.left.arrow.right"
        case .attempt: "clock.arrow.circlepath"
        }
    }

    var metrics: [MemoryMetric] {
        switch self {
        case .system: [.ram, .pressure, .pageable, .available, .wired, .compressed, .unused, .host]
        case .model: [.buffers, .weights, .cache, .compute, .mapped]
        case .context: [.window, .usage, .reused, .microbatch, .precision, .resize, .transfer]
        case .metal: [.metal, .recommended]
        case .swap: [.swap, .swapIn, .swapOut]
        case .attempt: [.outcome, .peakPressure, .systemShortfall, .metalShortfall]
        }
    }
}

enum MemoryMetric: String, CaseIterable, Codable {
    case ram = "Free + cached"
    case pressure = "Pressure"
    case pageable = "Pageable apps"
    case available = "Incl. pageable"
    case wired = "Wired"
    case compressed = "Compressed"
    case unused = "Unused"
    case host = "Host estimate"
    case buffers = "Model buffers"
    case weights = "Weights"
    case cache = "KV cache & state"
    case compute = "Compute"
    case mapped = "Disk-backed"
    case window = "Window"
    case usage = "Last turn"
    case reused = "Prompt reused"
    case microbatch = "Microbatch"
    case precision = "KV precision"
    case resize = "Idle resize"
    case transfer = "State copied"
    case metal = "Working set"
    case recommended = "Recommended"
    case swap = "Swap used"
    case swapIn = "Swap in"
    case swapOut = "Swap out"
    case outcome = "Result"
    case peakPressure = "Peak pressure"
    case systemShortfall = "RAM shortfall"
    case metalShortfall = "Metal shortfall"

    // Keep the raw value stable for saved layouts and drag identifiers.
    var title: String { self == .ram ? "Free" : rawValue }

    var source: MemorySource {
        MemorySource.allCases.first { $0.metrics.contains(self) }!
    }

    var inDetails: Bool {
        switch self {
        case .wired, .compressed, .unused, .host: true
        default: false
        }
    }
}

enum MemoryAlert: String, CaseIterable, Codable {
    case warning = "Warning"
    case critical = "Critical"
    case pressure = "macOS pressure"
    case falling = "Falling fast"
    case resize = "Context reduced"
    case failure = "Load or send failed"

    var explanation: String {
        switch self {
        case .warning: "RAM, the recommended Metal working set or the last turn’s context reached your warning level."
        case .critical: "A reading reached your critical level. Each level alerts once until the reading recovers."
        case .pressure: "macOS reported warning or critical memory pressure, independently of the percentages above."
        case .falling: "Free and cached memory fell by ten percentage points over at least 15 seconds."
        case .resize: "Hancho shrank the context while idle to release memory."
        case .failure: "The most recent load or reply failed, was blocked or was interrupted for memory."
        }
    }

    var required: Bool { self == .warning || self == .critical }
}

struct MenuShortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt
    var label: String
}

struct MemoryOptions: Equatable, Codable {
    enum Tab: String, CaseIterable, Codable {
        // Keep the original values so saved menu preferences still decode.
        case overview = "Priority"
        case details = "All Usage"

        var title: String {
            switch self {
            case .overview: "Overview"
            case .details: "Details"
            }
        }
    }

    enum Theme: String, CaseIterable, Codable { case system = "System", light = "Light", dark = "Dark" }
    enum Clock: String, CaseIterable, Codable { case auto = "Auto", twelve = "12-hour", twentyFour = "24-hour" }
    enum Amount: String, CaseIterable, Codable { case left = "Left", used = "Used" }
    enum Time: String, CaseIterable, Codable { case relative = "Relative", exact = "Exact" }
    enum StripStyle: String, CaseIterable, Codable {
        case icon = "Icon Only", compact = "Compact", stacked = "Stacked"
        // Keep the original raw values for saved layouts.
        case pairs = "Pairs", labels = "Labels"

        var title: String {
            switch self {
            case .pairs: "Standard"
            case .labels: "Detailed"
            default: rawValue
            }
        }

        var showsSources: Bool { self == .pairs || self == .labels }
    }

    var enabled = true
    var initialTab = Tab.overview
    var theme = Theme.system
    var clock = Clock.auto
    var shortcut: MenuShortcut?
    var amount = Amount.left
    var time = Time.relative
    var peakMarks = false
    var maxSources = 3
    var stripStyle = StripStyle.stacked
    var priorityOnly = false
    var showName = false
    var combineModel = false
    var combineSystem = false
    var warning = 30
    var critical = 10
    var priority = Set(MemoryAlert.allCases)
    var notify = Set<MemoryAlert>()
    var privacy = false
    var maskScreenSharing = false
    var refreshSeconds = 2

    mutating func setWarning(_ value: Int) {
        warning = min(70, max(20, value))
        critical = min(critical, warning - 5)
    }

    mutating func setCritical(_ value: Int) {
        critical = min(25, max(5, value))
        warning = max(warning, critical + 5)
    }

    func group(_ source: MemorySource) -> MemorySource {
        switch source {
        case .context where combineModel: .model
        case .swap where combineSystem: .system
        default: source
        }
    }
}

struct MemoryLayoutChoice: Equatable, Codable {
    var sources = MemorySource.allCases
    var metrics = MemorySource.allCases.flatMap(\.metrics)
    var pins: Set<MemoryMetric> = [.ram, .buffers, .window]
    var hidden = Set<MemoryMetric>()

    func ordered(_ source: MemorySource) -> [MemoryMetric] {
        metrics.filter { source.metrics.contains($0) }
    }

    mutating func move(_ source: MemorySource, to destination: MemorySource, grouping options: MemoryOptions = .init()) {
        let from = options.group(source)
        let to = options.group(destination)
        guard from != to else { return }
        let group = sources.filter { options.group($0) == from }
        let others = sources.filter { options.group($0) != from }
        guard let first = sources.firstIndex(where: { options.group($0) == from }),
              let target = sources.firstIndex(where: { options.group($0) == to }),
              let start = others.firstIndex(where: { options.group($0) == to }),
              let end = others.lastIndex(where: { options.group($0) == to }) else { return }
        sources = others
        sources.insert(contentsOf: group, at: first < target ? end + 1 : start)
    }

    mutating func move(_ metric: MemoryMetric, to destination: MemoryMetric) {
        guard metric.source == destination.source, let from = metrics.firstIndex(of: metric),
              let to = metrics.firstIndex(of: destination) else { return }
        metrics.insert(metrics.remove(at: from), at: to)
    }
}

/// Layout is independent of display and alert preferences. Hiding a reading
/// keeps its pin and position. One drag or checkbox change makes one undo step.
@MainActor @Observable
final class MemoryPreferences {
    private static let optionsKey = "memoryMenu.options.v2"
    private static let layoutKey = "memoryMenu.layout.v1"
    private static let logKey = "memoryMenu.logLevel"
    private let defaults: UserDefaults
    var logLevel: MemoryEventLog.Level {
        didSet { defaults.set(logLevel.rawValue, forKey: Self.logKey) }
    }
    var options: MemoryOptions {
        didSet { if options != oldValue { defaults.set(try? JSONEncoder().encode(options), forKey: Self.optionsKey) } }
    }
    private(set) var layout: MemoryLayoutChoice {
        didSet { defaults.set(try? JSONEncoder().encode(layout), forKey: Self.layoutKey) }
    }
    private var undoStack: [MemoryLayoutChoice] = []
    var canUndo: Bool { !undoStack.isEmpty }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        logLevel = defaults.string(forKey: Self.logKey).flatMap(MemoryEventLog.Level.init(rawValue:)) ?? .info
        let saved = defaults.data(forKey: Self.optionsKey)
        let previous = defaults.data(forKey: "memoryMenu.options.v1")
        let initial = MemoryOptions()
        var options = (saved ?? previous)
            .flatMap { try? JSONDecoder().decode(MemoryOptions.self, from: $0) } ?? initial
        var layout = defaults.data(forKey: Self.layoutKey)
            .flatMap { try? JSONDecoder().decode(MemoryLayoutChoice.self, from: $0) } ?? MemoryLayoutChoice()
        if saved == nil {
            // Adopt the new style for the old default, including people who only
            // changed unrelated options such as alerts or the panel theme.
            if options.maxSources == 0 {
                options.stripStyle = .icon
                options.maxSources = initial.maxSources
            } else if options.stripStyle != .labels {
                let customized = layout != MemoryLayoutChoice() || options.maxSources != initial.maxSources ||
                    options.showName || options.priorityOnly || options.combineModel || options.combineSystem
                options.stripStyle = customized ? .pairs : initial.stripStyle
            }
        }
        options.setWarning(options.warning)
        options.setCritical(options.critical)
        options.priority.formUnion([.warning, .critical])
        if ![1, 2, 5, 10, 30].contains(options.refreshSeconds) { options.refreshSeconds = 2 }
        options.maxSources = max(1, min(MemorySource.allCases.count, options.maxSources))
        self.options = options
        if saved == nil { defaults.set(try? JSONEncoder().encode(options), forKey: Self.optionsKey) }

        var sources = Set<MemorySource>()
        var metrics = Set<MemoryMetric>()
        layout.sources = (layout.sources + MemorySource.allCases).filter { sources.insert($0).inserted }
        layout.metrics = (layout.metrics + MemoryMetric.allCases).filter { metrics.insert($0).inserted }
        self.layout = layout
    }

    func edit(_ change: (inout MemoryLayoutChoice) -> Void) {
        var next = layout
        change(&next)
        guard next != layout else { return }
        if undoStack.count == 50 { undoStack.removeFirst() }
        undoStack.append(layout)
        layout = next
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        layout = previous
    }

    func togglePin(_ metric: MemoryMetric) {
        edit { $0.pins.formSymmetricDifference([metric]) }
    }
}
