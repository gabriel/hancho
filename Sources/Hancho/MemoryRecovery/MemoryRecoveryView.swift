import SwiftUI

struct MemoryRecoveryView: View {
    @State var recovery = MemoryRecovery()
    @State private var expanded = Set<RecoveryGroup.ID>()
    @State private var search = ""

    private var visible: [RecoveryGroup] {
        guard !search.isEmpty else { return recovery.groups }
        return recovery.groups.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(spacing: 0) {
            RecoveryBar(usage: .init(system: recovery.system, appEstimate: recovery.appEstimate), compact: false)
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            Divider()
            HStack {
                Text("App or process")
                Spacer()
                columns("Memory", "Could free")
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background)
            Divider()
            footer
        }
        .frame(minWidth: 540, minHeight: 420)
        .searchable(text: $search, prompt: "Apps and processes")
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await recovery.refresh() } }
                .help("Refresh memory and clear the selection (⌘R)")
                .keyboardShortcut("r")
                .disabled(recovery.busy || recovery.review != nil)
        }
        .task { await recovery.refresh() }
        .sheet(item: $recovery.review) { plan in
            RecoveryConfirmation(plan: plan) {
                recovery.review = nil
            } confirm: {
                Task { await recovery.confirm() }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if recovery.busy {
            ProgressView("Checking memory…")
        } else if recovery.failed {
            ContentUnavailableView {
                Label("Couldn’t Check Processes", systemImage: "exclamationmark.triangle")
            } actions: {
                Button("Try Again") { Task { await recovery.refresh() } }
            }
        } else if !search.isEmpty && visible.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if recovery.groups.isEmpty {
            ContentUnavailableView("No Apps to Close", systemImage: "checkmark.circle",
                                   description: Text("Hancho and system services are excluded."))
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { group in
                        row(group)
                        if expanded.contains(group.id) {
                            ForEach(group.processes) { process in member(process, in: group) }
                        }
                        Divider().padding(.leading, 66)
                    }
                }
                .padding(.horizontal, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func row(_ group: RecoveryGroup) -> some View {
        let count = group.processes.count
        let open = expanded.contains(group.id)
        return HStack(spacing: 10) {
            Toggle(group.name, sources: group.targets.map { binding($0) }, isOn: \.self)
                .toggleStyle(.checkbox)
                .labelsHidden()
            Button {
                if open { expanded.remove(group.id) } else { expanded.insert(group.id) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    icon(group).frame(width: 30, height: 30).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(count == 1 ? "1 process" : "\(count) processes")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 2)
                    columns(MemoryReading.bytes(group.footprint), MemoryReading.bytes(group.estimate))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityHint("Show or hide processes")
        }
        .frame(minHeight: 52)
    }

    @ViewBuilder private func icon(_ group: RecoveryGroup) -> some View {
        switch group.id {
        case .app(let path):
            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable()
        case .command:
            Image(systemName: "terminal.fill").font(.system(size: 24)).foregroundStyle(.secondary)
        }
    }

    private func member(_ process: RecoveryProcess, in group: RecoveryGroup) -> some View {
        HStack(spacing: 8) {
            if case .command = group.id {
                Toggle("Select \(group.name) PID \(process.id.pid)", isOn: binding(process.id))
                    .toggleStyle(.checkbox).labelsHidden()
            }
            Text(process.name).lineLimit(1).truncationMode(.middle)
            Text("PID \(String(process.id.pid))").foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 2)
            columns(MemoryReading.bytes(process.footprint), MemoryReading.bytes(process.estimate))
        }
        .font(.callout)
        .padding(.leading, 46)
        .frame(minHeight: 30)
    }

    private func binding(_ id: RecoveryProcess.ID) -> Binding<Bool> {
        Binding(get: { recovery.selection.contains(id) }, set: { selected in
            if selected { recovery.selection.insert(id) } else { recovery.selection.remove(id) }
        })
    }

    private func columns(_ memory: String, _ estimate: String) -> some View {
        HStack(spacing: 12) {
            Text(memory).foregroundStyle(.secondary).frame(width: 98, alignment: .trailing)
            Text(estimate).frame(width: 98, alignment: .trailing)
        }
        .monospacedDigit().lineLimit(1)
    }

    private var footer: some View {
        let plan = recovery.plan
        return VStack(alignment: .leading, spacing: 8) {
            if let message = recovery.message {
                Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if plan.groups.isEmpty {
                    Text("Select apps or processes to see how much you could free.").foregroundStyle(.secondary)
                } else {
                    Text("Could free about \(MemoryReading.bytes(plan.estimate))").fontWeight(.semibold)
                    Button("Clear") { recovery.selection.removeAll() }.buttonStyle(.link)
                }
                Spacer()
                Button("Review & Close…") { recovery.review = plan }
                    .buttonStyle(.borderedProminent)
                    .disabled(plan.groups.isEmpty || recovery.busy)
            }
            Text("Estimates include helpers. Other recoverable memory may require compression or swap.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }
}

private struct RecoveryConfirmation: View {
    let plan: RecoveryPlan
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Close the selected items?").font(.headline)
            Text("You could free about \(MemoryReading.bytes(plan.estimate)). Save your work first.")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(plan.groups) { group in
                        switch group.id {
                        case .app:
                            Text("Quit \(group.name)").fontWeight(.medium)
                        case .command:
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Stop \(group.name) (\(group.targets.count))").fontWeight(.medium)
                                Text("PID " + group.targets.map { String($0.pid) }.joined(separator: ", "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            .scrollBounceBehavior(.basedOnSize)
            if plan.hasApps {
                Text("Apps can ask you to save changes. Some helpers may stay open.")
            }
            if plan.hasCommands {
                Text("Stopping processes can interrupt jobs and lose unsaved work. They may stop without asking.")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(plan.action, role: .destructive, action: confirm)
            }
        }
        .padding(22)
        .frame(width: 410)
    }
}
