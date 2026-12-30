import Foundation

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

    var name: String { (id.executable as NSString).lastPathComponent }

    // A footprint can include compressed or swapped pages. Resident size
    // alone includes mapped files and shared pages. Neither is a promise.
    var estimate: UInt64 { min(footprint, resident) }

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
    }

    let id: ID
    let name: String
    let processes: [RecoveryProcess]
    // Only an app's primary processes receive a quit request. Helpers
    // contribute to the estimate, never to the list of commands to stop.
    let targets: [RecoveryProcess.ID]

    var footprint: UInt64 { processes.reduce(0) { $0 + $1.footprint } }
    var estimate: UInt64 { processes.reduce(0) { $0 + $1.estimate } }

    func selected(in selection: Set<RecoveryProcess.ID>) -> Self? {
        switch id {
        case .app:
            return selection.isSuperset(of: targets) ? self : nil
        case .command:
            let selected = processes.filter { selection.contains($0.id) }
            guard !selected.isEmpty else { return nil }
            return Self(id: id, name: name, processes: selected, targets: selected.map(\.id))
        }
    }

    static func groups(processes: [RecoveryProcess], apps: [RecoveryApp], ownPID: pid_t) -> [Self] {
        let byPID = Dictionary(processes.map { ($0.id.pid, $0) }, uniquingKeysWith: { _, last in last })
        let ownBundle = byPID[ownPID]?.bundle
        let running = apps.filter { app in
            app.pid > 1 && app.pid != ownPID && app.bundle != ownBundle && byPID[app.pid] != nil
        }
        let byBundle = Dictionary(grouping: running, by: \.bundle)
        let byAppPID = Dictionary(running.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })

        func groupID(for process: RecoveryProcess) -> ID? {
            guard process.id.pid > 1 else { return nil }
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
            let sorted = entries.sorted {
                $0.estimate == $1.estimate ? $0.id.pid < $1.id.pid : $0.estimate > $1.estimate
            }
            switch id {
            case .app(let bundle):
                guard let roots = byBundle[bundle], let app = roots.first else { return nil }
                let targets = roots.compactMap { byPID[$0.pid]?.id }
                return Self(id: id, name: app.name, processes: sorted, targets: targets)
            case .command(let name):
                return Self(id: id, name: name, processes: sorted, targets: sorted.map(\.id))
            }
        }.sorted {
            if $0.estimate != $1.estimate { return $0.estimate > $1.estimate }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
