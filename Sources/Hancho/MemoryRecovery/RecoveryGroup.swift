import Foundation

/// Keep the two pools separate until the recovery bar and selection apply their caps.
struct RecoveryEstimate: Sendable {
    var resident: UInt64 = 0
    var compressed: UInt64 = 0
    var total: UInt64 { resident + compressed }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(resident: lhs.resident + rhs.resident, compressed: lhs.compressed + rhs.compressed)
    }
}

struct RecoveryProcess: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let pid: pid_t
        let start: UInt64
        let executable: String
    }

    let id: ID
    let parent: pid_t
    let footprint: UInt64
    let resident: UInt64
    var hasTerminal = false
    // macOS can identify the app responsible for an independent service
    // without guaranteeing that quitting the app will release its memory.
    var attributedOnly = false
    private(set) var estimateWithCompression: RecoveryEstimate?

    var name: String { (id.executable as NSString).lastPathComponent }

    var isVirtualMachineService: Bool {
        let service = "com.apple.Virtualization.VirtualMachine"
        return id.executable.hasPrefix("/System/Library/Frameworks/Virtualization.framework/") &&
            id.executable.hasSuffix("/XPCServices/\(service).xpc/Contents/MacOS/\(service)")
    }

    var estimate: RecoveryEstimate {
        estimateWithCompression ?? RecoveryEstimate(resident: min(footprint, resident))
    }

    /// TASK_VM_INFO reports logical bytes, including pages backed by swap.
    /// Distribute only the RAM occupied by the compressor. Samples can race,
    /// so never divide by less than the total observed across the scan.
    static func apportionCompression(_ processes: inout [Self], occupied: UInt64, logical: UInt64,
                                     read: (pid_t) throws -> UInt64?) rethrows {
        for index in processes.indices { processes[index].estimateWithCompression = nil }
        guard logical > 0 else { return }
        let sizes = try processes.map { process in
            min(process.footprint, try read(process.id.pid) ?? 0)
        }
        let denominator = max(logical, sizes.reduce(0, +))
        let numerator = min(occupied, logical)
        for (index, bytes) in sizes.enumerated() where bytes > 0 {
            let process = processes[index]
            // Shared mappings can make resident size exceed the uncompressed footprint.
            let resident = min(process.resident, process.footprint - bytes)
            // Even a few GiB times a few GiB can overflow a 64-bit product.
            let product = bytes.multipliedFullWidth(by: numerator)
            processes[index].estimateWithCompression = RecoveryEstimate(
                resident: resident, compressed: denominator.dividingFullWidth(product).quotient
            )
        }
    }

    var bundle: String? {
        guard let end = id.executable.range(of: ".app/", options: .caseInsensitive) else { return nil }
        return String(id.executable[..<end.upperBound].dropLast())
    }

    var isShell: Bool {
        ["sh", "bash", "dash", "zsh", "ksh", "csh", "tcsh", "fish", "nu"].contains(name)
    }

    var isUserCommand: Bool {
        let path = id.executable
        guard bundle == nil, !isShell, !path.contains(".xpc/"), !path.contains(".appex/") else { return false }
        // Include user-installed tools and jobs in a terminal, never offer
        // background macOS services or login shells as standalone targets.
        if path.hasPrefix("/usr/bin/") || path.hasPrefix("/System/Library/Frameworks/") {
            return ["ruby", "python", "python3", "perl", "swift", "java"].contains(name)
        }
        return ["/Users/", "/opt/", "/usr/local/", "/Volumes/", "/nix/"].contains(where: path.hasPrefix)
    }
}

struct RecoveryApp: Sendable {
    let pid: pid_t
    let name: String
    let bundle: String
}

struct RecoveryGroup: Identifiable, Sendable {
    enum ID: Hashable, Sendable {
        case app(String)
        case command(String)
        case virtualMachines(String)
        case background
    }

    let id: ID
    let name: String
    let processes: [RecoveryProcess]
    // Only eligible app roots and independent commands receive close requests.
    let targets: [RecoveryProcess.ID]

    var isReadOnly: Bool { targets.isEmpty }
    var footprint: UInt64 { processes.reduce(0) { $0 + $1.footprint } }
    var estimate: RecoveryEstimate {
        guard !isReadOnly else { return RecoveryEstimate() }
        return processes.reduce(RecoveryEstimate()) { $1.attributedOnly ? $0 : $0 + $1.estimate }
    }

    private var sortBytes: UInt64 {
        isReadOnly || processes.contains(where: \.attributedOnly) ? footprint : estimate.total
    }

    private static func sorted(_ entries: [RecoveryProcess], byFootprint: Bool) -> [RecoveryProcess] {
        entries.sorted {
            let lhs = byFootprint ? $0.footprint : $0.estimate.total
            let rhs = byFootprint ? $1.footprint : $1.estimate.total
            return lhs == rhs ? $0.id.pid < $1.id.pid : lhs > rhs
        }
    }

    func selected(in selection: Set<RecoveryProcess.ID>) -> Self? {
        guard !isReadOnly else { return nil }
        switch id {
        case .virtualMachines, .background:
            return nil
        case .app:
            return selection.isSuperset(of: targets) ? self : nil
        case .command:
            let selected = processes.filter { selection.contains($0.id) }
            guard !selected.isEmpty else { return nil }
            return Self(id: id, name: name, processes: selected, targets: selected.map(\.id))
        }
    }

    static func groups(processes: [RecoveryProcess], apps: [RecoveryApp], ownPID: pid_t,
                       responsiblePID: (pid_t) -> pid_t? = { _ in nil },
                       vmServiceName: (pid_t) -> String? = { _ in nil }) -> [Self] {
        let byPID = Dictionary(processes.map { ($0.id.pid, $0) }, uniquingKeysWith: { _, last in last })
        let ownBundle = byPID[ownPID]?.bundle
        let running = apps.filter { app in
            app.pid > 1 && app.pid != ownPID && app.bundle != ownBundle && byPID[app.pid] != nil
        }
        let byBundle = Dictionary(grouping: running, by: \.bundle)
        let byAppPID = Dictionary(running.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })

        func groupID(for process: inout RecoveryProcess) -> ID? {
            guard process.id.pid > 1, process.id.pid != ownPID else { return nil }
            var node = process
            var visited = Set<pid_t>()
            var independent = false
            while visited.insert(node.id.pid).inserted {
                if node.id.pid == ownPID { return nil }
                if let app = byAppPID[node.id.pid] { return .app(app.bundle) }
                if let bundle = node.bundle {
                    if bundle == ownBundle { return nil }
                    if byBundle[bundle] != nil { return .app(bundle) }
                }
                // A terminal or shell may be responsible for many independent jobs.
                let parent = byPID[node.parent]
                if node.hasTerminal || parent?.isShell == true {
                    independent = true
                    break
                }
                guard let parent, parent.id.start <= node.id.start else { break }
                node = parent
            }

            // XPC services often have launchd as their parent. Only trust an
            // owner present in this user's snapshot and older than the helper.
            if !independent, let pid = responsiblePID(process.id.pid), pid > 1, pid != process.id.pid,
               let owner = byPID[pid], owner.id.start <= process.id.start {
                if pid == ownPID { return nil }
                if let bundle = byAppPID[pid]?.bundle ?? owner.bundle {
                    if bundle == ownBundle { return nil }
                    if byBundle[bundle] != nil || !bundle.hasPrefix("/System/") {
                        process.attributedOnly = true
                        return .app(bundle)
                    }
                }
            }
            if process.isVirtualMachineService {
                return .virtualMachines(vmServiceName(process.id.pid) ?? "Virtual Machine Service")
            }
            if process.isUserCommand { return .command(process.name) }
            // Headless launchers have a bundle but no eligible running app.
            if let bundle = process.bundle, !bundle.hasPrefix("/System/") { return .app(bundle) }
            return .background
        }

        var members: [ID: [RecoveryProcess]] = [:]
        for var process in byPID.values {
            if let id = groupID(for: &process) { members[id, default: []].append(process) }
        }
        return members.map { id, entries -> Self in
            switch id {
            case .virtualMachines(let service):
                return Self(id: id, name: service, processes: sorted(entries, byFootprint: true), targets: [])
            case .background:
                return Self(id: id, name: "Background Services", processes: sorted(entries, byFootprint: true), targets: [])
            case .app(let bundle):
                let roots = byBundle[bundle] ?? []
                let name = roots.first?.name ?? URL(fileURLWithPath: bundle).deletingPathExtension().lastPathComponent
                let targets = roots.compactMap { byPID[$0.pid]?.id }
                let byFootprint = targets.isEmpty || entries.contains(where: \.attributedOnly)
                return Self(id: id, name: name, processes: sorted(entries, byFootprint: byFootprint), targets: targets)
            case .command(let command):
                let jobs = sorted(entries, byFootprint: false)
                return Self(id: id, name: command, processes: jobs, targets: jobs.map(\.id))
            }
        }.sorted {
            if $0.sortBytes != $1.sortBytes { return $0.sortBytes > $1.sortBytes }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
