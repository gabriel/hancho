import AppKit
import Darwin

extension RecoveryApp {
    init?(_ app: NSRunningApplication) {
        guard !app.isTerminated, app.processIdentifier > 1,
              app.bundleIdentifier != "com.apple.finder",
              let url = app.bundleURL, url.pathExtension == "app",
              !url.path.contains(".app/"), !url.path.hasPrefix("/System/Library/"),
              app.activationPolicy == .regular ||
                (app.activationPolicy == .accessory && app.bundleIdentifier?.hasPrefix("com.apple.") == false)
        else { return nil }
        self.init(pid: app.processIdentifier, name: app.localizedName ?? url.deletingPathExtension().lastPathComponent,
                  bundle: url.path)
    }
}

enum RecoveryProcesses {
    enum ScanError: Error { case unavailable }

    // Optional, undocumented libSystem SPI. Probe it once on a known live PID.
    // An individual helper can disappear during a scan without disabling it.
    typealias ResponsibilityLookup = @convention(c) (pid_t) -> pid_t

    static let responsiblePID: ResponsibilityLookup? = {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let address = dlsym(defaultHandle, "responsibility_get_pid_responsible_for_pid") else { return nil }
        let lookup = unsafeBitCast(address, to: ResponsibilityLookup.self)
        return lookup(getpid()) > 0 ? lookup : nil
    }()

    /// Only called while a memory surface is open. No command-line arguments,
    /// environment variables or process output are needed to group executables.
    @concurrent static func scan() async throws -> [RecoveryGroup] {
        let user = getuid()
        let kind = UInt32(PROC_UID_ONLY)
        let size = proc_listpids(kind, user, nil, 0)
        guard user != 0, size > 0 else { throw ScanError.unavailable }
        // Leave room for launches between the two calls.
        let stride = MemoryLayout<pid_t>.stride
        var pids = [pid_t](repeating: 0, count: Int(size) / stride + 64)
        let count = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(kind, user, buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else { throw ScanError.unavailable }
        var processes = try pids.prefix(Int(count) / stride).compactMap { pid in
            try Task.checkCancellation()
            return read(pid)
        }
        guard !processes.isEmpty else { throw ScanError.unavailable }
        if let (vm, page) = SystemMemorySample.readVM() {
            try RecoveryProcess.apportionCompression(
                &processes, occupied: UInt64(vm.compressor_page_count) * page,
                logical: vm.total_uncompressed_pages_in_compressor * page
            ) { pid in
                try Task.checkCancellation()
                return compressedBytes(pid)
            }
        }
        let apps = NSWorkspace.shared.runningApplications.compactMap(RecoveryApp.init)
        return RecoveryGroup.groups(processes: processes, apps: apps, ownPID: getpid(),
                                    responsiblePID: { responsiblePID?($0) }) { pid in
            NSRunningApplication(processIdentifier: pid)?.localizedName
        }
    }

    static func compressedBytes(_ pid: pid_t) -> UInt64? {
        var port = mach_port_t()
        guard task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var vm = task_vm_info_data_t()
        let capacity = MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(port, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        // The original TASK_VM_INFO revision ends just before phys_footprint.
        guard status == KERN_SUCCESS, let required = MemoryLayout<task_vm_info_data_t>.offset(of: \.phys_footprint),
              Int(count) * MemoryLayout<integer_t>.stride >= required else { return nil }
        return vm.compressed
    }

    static func read(_ pid: pid_t) -> RecoveryProcess? {
        guard pid > 1 else { return nil }
        let user = getuid()
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard user != 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == pid, info.pbi_uid == user, info.pbi_ruid == user, info.pbi_svuid == user,
              info.pbi_flags & UInt32(PROC_FLAG_SYSTEM | PROC_FLAG_INEXIT | PROC_FLAG_PSUGID) == 0 else { return nil }

        var usage = rusage_info_v0()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        guard status == 0, usage.ri_proc_start_abstime > 0, usage.ri_proc_exit_abstime == 0 else { return nil }
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        guard length > 0, let executable = String(bytes: path.prefix(Int(length)), encoding: .utf8) else { return nil }
        return RecoveryProcess(
            id: .init(pid: pid, start: usage.ri_proc_start_abstime, executable: executable),
            parent: pid_t(info.pbi_ppid), footprint: usage.ri_phys_footprint, resident: usage.ri_resident_size,
            hasTerminal: info.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0
        )
    }

    static func requestClose(_ id: RecoveryProcess.ID, in group: RecoveryGroup.ID) -> Bool {
        guard id.pid > 1, id.pid != getpid() else { return false }
        switch group {
        case .virtualMachines, .background:
            return false
        case .app(let bundle):
            guard let app = NSRunningApplication(processIdentifier: id.pid),
                  RecoveryApp(app)?.bundle == bundle, read(id.pid)?.id == id else { return false }
            return app.terminate()
        case .command(let name):
            // Fetch the kernel token *before* the last identity check. A PID
            // recycled after that check can't receive the original job's signal.
            guard var token = auditToken(id.pid), let current = read(id.pid), current.id == id,
                  current.isUserCommand, current.name == name else { return false }
            return proc_signal_with_audittoken(&token, SIGTERM) == 0
        }
    }

    private static func auditToken(_ pid: pid_t) -> audit_token_t? {
        var port = mach_port_t()
        guard task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        let capacity = MemoryLayout.size(ofValue: token) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        return result == KERN_SUCCESS && count == capacity ? token : nil
    }
}
