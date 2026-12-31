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

        var isReadOnly: Bool {
            if case .virtualMachines = self { return true }
            return false
        }
    }

    let id: ID
    let name: String
    let processes: [RecoveryProcess]
    // Only an app's primary processes receive a quit request. Helpers
    // contribute to the estimate, never to the list of commands to stop.
    let targets: [RecoveryProcess.ID]

    var footprint: UInt64 { processes.reduce(0) { $0 + $1.footprint } }
    var estimate: RecoveryEstimate {
        guard !id.isReadOnly else { return RecoveryEstimate() }
        return processes.reduce(RecoveryEstimate()) { $0 + $1.estimate }
    }

    private var sortBytes: UInt64 { id.isReadOnly ? footprint : estimate.total }

    func selected(in selection: Set<RecoveryProcess.ID>) -> Self? {
        switch id {
        case .virtualMachines:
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
                       vmServiceName: (pid_t) -> String? = { _ in nil }) -> [Self] {
        let byPID = Dictionary(processes.map { ($0.id.pid, $0) }, uniquingKeysWith: { _, last in last })
        let ownBundle = byPID[ownPID]?.bundle
        let running = apps.filter { app in
            app.pid > 1 && app.pid != ownPID && app.bundle != ownBundle && byPID[app.pid] != nil
        }
        let byBundle = Dictionary(grouping: running, by: \.bundle)
        let byAppPID = Dictionary(running.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })

        func groupID(for process: RecoveryProcess) -> ID? {
            guard process.id.pid > 1, process.id.pid != ownPID else { return nil }
            // launchd hosts these XPC services independently of the VM launcher.
            // The system's display name identifies the host, but isn't a quit target.
            if process.isVirtualMachineService {
                return .virtualMachines(vmServiceName(process.id.pid) ?? "Virtual Machine Service")
            }
            var node = process
            var visited = Set<pid_t>()
            while visited.insert(node.id.pid).inserted {
                if node.id.pid == ownPID { return nil }
                if let app = byAppPID[node.id.pid] { return .app(app.bundle) }
                // Embedded helpers and XPC services can be reparented to launchd.
                if let bundle = node.bundle {
                    if bundle == ownBundle { return nil }
                    if byBundle[bundle] != nil { return .app(bundle) }
                }
                // Editors and launchers can run independent shell jobs with
                // no controlling terminal. Stop attribution at either boundary.
                guard !node.hasTerminal, let parent = byPID[node.parent], !parent.isShell,
                      parent.id.start <= node.id.start else { break }
                node = parent
            }
            return process.isUserCommand ? .command(process.name) : nil
        }

        var members: [ID: [RecoveryProcess]] = [:]
        for process in byPID.values {
            if let id = groupID(for: process) { members[id, default: []].append(process) }
        }
        return members.compactMap { id, entries -> Self? in
            func sortBytes(_ process: RecoveryProcess) -> UInt64 {
                id.isReadOnly ? process.footprint : process.estimate.total
            }
            let sorted = entries.sorted {
                sortBytes($0) == sortBytes($1) ? $0.id.pid < $1.id.pid : sortBytes($0) > sortBytes($1)
            }
            switch id {
            case .virtualMachines(let name):
                return Self(id: id, name: name, processes: sorted, targets: [])
            case .app(let bundle):
                guard let roots = byBundle[bundle], let app = roots.first else { return nil }
                let targets = roots.compactMap { byPID[$0.pid]?.id }
                return Self(id: id, name: app.name, processes: sorted, targets: targets)
            case .command(let name):
                return Self(id: id, name: name, processes: sorted, targets: sorted.map(\.id))
            }
        }.sorted {
            if $0.sortBytes != $1.sortBytes { return $0.sortBytes > $1.sortBytes }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
