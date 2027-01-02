import FritzChatUI
import FritzUpdates
import ServiceManagement
import SwiftUI

struct MemorySettingsView: View {
    let menu: MemoryMenuController
    let page: MemorySettingsPage
    @Bindable var preferences: MemoryPreferences
    @ObservedObject var updater: AppUpdater
    @State private var login = SMAppService.Status.notRegistered
    @State private var loginError: String?
    @State private var requesting = false
    @State private var managingReadings = false
    @State private var commandStatus = TerminalCommand.Status.missing
    @State private var commandError: String?
    @State private var copiedLog = false
    @AppStorage(UpdatePreferences.key) private var channel = AppUpdateChannel.release.rawValue

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Text("Settings").font(.system(size: 14, weight: .semibold))
                HStack {
                    Button { menu.back() } label: {
                        Image(systemName: "chevron.left").font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.blue).frame(width: 30, height: 26)
                    }
                    .help("Back (Esc)").accessibilityLabel("Back")
                    Spacer()
                }
            }
            .padding(.horizontal, 10)
            HStack(spacing: 3) {
                ForEach(MemorySettingsPage.allCases, id: \.self) { tab in
                    let selected = tab == page
                    Button {
                        menu.recording = false
                        menu.settings = tab
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: tab.symbol).font(.system(size: 17)).frame(height: 19)
                            Text(tab.rawValue).font(.system(size: 11.5, weight: .medium))
                        }
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(.primary.opacity(selected ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(selected ? Color.blue : .secondary)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch page {
                    case .general: general
                    case .display: display
                    case .alerts: alerts
                    case .advanced: advanced
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .padding(.bottom, 12)
            }
            .id(page)
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(.top, 14)
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(.blue)
        .onAppear { login = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login = SMAppService.mainApp.status
            if page == .advanced { commandStatus = TerminalCommand(.memory).status }
            if page == .alerts { Task { await menu.notifications.checkPermission() } }
        }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13.5, weight: .semibold)).padding(.horizontal, 10)
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.horizontal, 10)
                .padding(.vertical, 2)
                .memoryUsageCard()
        }
    }

    private func row<Control: View>(_ title: String, _ hint: String? = nil,
                                    @ViewBuilder _ control: () -> Control) -> some View {
        HStack(spacing: 5) {
            Text(title)
            if let hint { Image(systemName: "info.circle").foregroundStyle(.secondary).help(hint) }
            Spacer(minLength: 4)
            control().labelsHidden().fixedSize().accessibilityLabel(title)
        }
        .frame(minHeight: 37)
    }

    private func pick<T: RawRepresentable & Hashable & CaseIterable>(_ title: String, _ selection: Binding<T>) -> some View
        where T.RawValue == String {
        row(title) { choices(title, selection, Array(T.allCases), label: { $0.rawValue }) }
    }

    private func choices<T: Hashable>(_ title: String, _ selection: Binding<T>, _ values: [T],
                                      label: @escaping (T) -> String) -> some View {
        Menu {
            Picker(title, selection: selection) {
                ForEach(values, id: \.self) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 9) {
                Text(label(selection.wrappedValue)).font(.system(size: 13))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .medium))
                    .frame(width: 20, height: 20)
                    .background(.primary.opacity(0.07), in: Circle())
            }
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityValue(label(selection.wrappedValue))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.vertical, 6)
    }

    @ViewBuilder private var general: some View {
        group("General") {
            row("Launch at Login", "Open Hancho when you sign in to your Mac.") {
                Toggle("Launch at Login", isOn: Binding(get: {
                    login == .enabled || login == .requiresApproval
                }, set: setLogin))
            }
            if login == .requiresApproval {
                Button("Approve in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    .foregroundStyle(.blue).padding(.bottom, 8)
            }
            if let loginError { note(loginError) }
            Divider()
            row("Show Details by Default") {
                Toggle("Show Details by Default", isOn: Binding(
                    get: { preferences.options.initialTab == .details },
                    set: { preferences.options.initialTab = $0 ? .details : .overview }))
            }
            Divider()
            row("Global Shortcut", "Open or close the panel from any app. Press Esc to cancel or Delete to clear.") {
                HStack(spacing: 6) {
                    Button {
                        menu.shortcutError = nil
                        menu.recording.toggle()
                    } label: {
                        Text(menu.recording ? "Press keys…" : preferences.options.shortcut?.label ?? "Record Shortcut")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(menu.recording ? Color.blue : .primary)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                    if preferences.options.shortcut != nil {
                        Button(action: menu.clearShortcut) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .accessibilityLabel("Clear shortcut")
                    }
                }
            }
            if let error = menu.shortcutError { note(error) }
        }
        group("Appearance") {
            pick("Theme", $preferences.options.theme)
            Divider()
            pick("Time Format", $preferences.options.clock)
        }
        group("Keyboard") {
            row("Settings") { Text("⌘,").foregroundStyle(.secondary) }
            Divider()
            row("Refresh") { Text("⌘R").foregroundStyle(.secondary) }
            Divider()
            row("Undo Layout Change") { Text("⌘Z").foregroundStyle(.secondary) }
            Divider()
            row("Back or Close") { Text("Esc").foregroundStyle(.secondary) }
        }
    }

    private func setLogin(_ enabled: Bool) {
        Task {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
                loginError = nil
            } catch { loginError = error.localizedDescription }
            login = SMAppService.mainApp.status
        }
    }

    @ViewBuilder private var display: some View {
        group("Menu Bar") {
            row("Style") {
                choices("Style", $preferences.options.stripStyle, MemoryOptions.StripStyle.allCases) { $0.title }
            }
            Divider()
            HStack {
                Text("Preview").foregroundStyle(.secondary)
                Spacer()
                MemoryStripView(strip: MemoryStrip(menu.board, width: 240, update: menu.visibleUpdate != nil))
            }
            .frame(minHeight: 36)
            note(preferences.options.stripStyle.explanation)
            if preferences.options.stripStyle.showsSources || preferences.options.stripStyle == .stacked {
                Divider()
                row("Max Sources Shown", "Each group counts once. The first readings that fit stay visible.") {
                    choices("Max Sources Shown", $preferences.options.maxSources, Array(1...MemorySource.allCases.count)) {
                        $0 == MemorySource.allCases.count ? "All" : "\($0)"
                    }
                }
            }
            if preferences.options.stripStyle != .icon {
                Divider()
                row("Show Alerts Only", "Show pinned readings only while they need attention.") {
                    Toggle("Show Alerts Only", isOn: $preferences.options.priorityOnly)
                }
            }
            if preferences.options.stripStyle.showsSources {
                Divider()
                row("Show Model Name", "Include the name beside the model readings when there’s room.") {
                    Toggle("Show Model Name", isOn: $preferences.options.showName)
                }
            }
        }
        group("Usage") {
            pick("Show Usage As", $preferences.options.amount)
            Divider()
            pick("Attempt Times", $preferences.options.time)
            Divider()
            row("Peak Marks", "Mark the highest recorded usage on bars and rings since monitoring began.") {
                Toggle("Peak Marks", isOn: $preferences.options.peakMarks)
            }
        }
        group("Combine Readings") {
            row("Model and Context") { Toggle("Model and Context", isOn: $preferences.options.combineModel) }
            Divider()
            row("Memory and Swap") { Toggle("Memory and Swap", isOn: $preferences.options.combineSystem) }
        }
        group("Readings") {
            Button {
                managingReadings.toggle()
            } label: {
                row("Manage Readings") {
                    Text("\(preferences.layout.hidden.count) hidden").foregroundStyle(.secondary)
                    Image(systemName: managingReadings ? "chevron.down" : "chevron.right").foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }
            if managingReadings {
                note("The eye controls visibility everywhere. Pins select visible readings for the menu bar.")
                ForEach(preferences.layout.sources, id: \.self) { source in
                    Text(source.rawValue).font(.headline).padding(.top, 6)
                    ForEach(preferences.layout.ordered(source), id: \.self) { id in
                        let hidden = preferences.layout.hidden.contains(id)
                        let selected = preferences.layout.pins.contains(id)
                        row(id.title) {
                            HStack(spacing: 12) {
                                Button { preferences.togglePin(id) } label: {
                                    Image(systemName: selected ? "pin.fill" : "pin")
                                }
                                .foregroundStyle(selected ? Color.blue : .secondary)
                                .accessibilityLabel("\(selected ? "Unpin" : "Pin") \(id.title)")
                                .disabled(hidden)
                                Button { preferences.edit { $0.hidden.formSymmetricDifference([id]) } } label: {
                                    Image(systemName: hidden ? "eye.slash" : "eye").frame(width: 18)
                                }
                                .accessibilityLabel("\(hidden ? "Show" : "Hide") \(id.title)")
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                Button("Reset Layout") { preferences.edit { $0 = MemoryLayoutChoice() } }
                Spacer()
                Button("Undo Change", action: preferences.undo).disabled(!preferences.canUndo)
            }.foregroundStyle(.blue).frame(minHeight: 37)
        }
    }

    @ViewBuilder private var alerts: some View {
        group("Thresholds") {
            row("Warning") {
                threshold(preferences.options.warning, 20...70, .orange) { preferences.options.setWarning($0) }
            }
            Divider()
            row("Critical") {
                threshold(preferences.options.critical, 5...25, .red) { preferences.options.setCritical($0) }
            }
            note("Based on space left in RAM, Metal’s recommended working set and the context window. These alerts don’t change macOS pressure or how Hancho fits models.")
        }
        group("Alerts") {
            HStack(spacing: 8) {
                Spacer()
                Text(MemoryOptions.Tab.overview.title).frame(width: 52)
                Text("Notify").frame(width: 52)
            }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).padding(.top, 8)
            ForEach(MemoryAlert.allCases, id: \.self) { alert in
                if alert != .warning { Divider() }
                HStack(spacing: 8) {
                    Text(alert.rawValue)
                    Image(systemName: "info.circle").foregroundStyle(.secondary).help(alert.explanation)
                    Spacer(minLength: 2)
                    Toggle("\(alert.rawValue) in Overview", isOn: Binding(
                        get: { preferences.options.priority.contains(alert) },
                        set: { enabled in
                            if enabled { preferences.options.priority.insert(alert) }
                            else { preferences.options.priority.remove(alert) }
                        }))
                        .disabled(alert.required)
                        .labelsHidden().frame(width: 52)
                    Toggle("Notify for \(alert.rawValue)", isOn: Binding(
                        get: { preferences.options.notify.contains(alert) },
                        set: { setAlert(alert, enabled: $0) }))
                        .disabled(requesting)
                        .labelsHidden().frame(width: 52)
                }
                .frame(minHeight: 37)
            }
            if menu.notifications.denied {
                note("Hancho can’t send notifications until you allow them in System Settings.")
                Button("Open Notification Settings…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                }.foregroundStyle(.blue).padding(.bottom, 8)
            }
            if let error = menu.notifications.error { note(error) }
        }
        .task { await menu.notifications.checkPermission() }
    }

    private func threshold(_ value: Int, _ range: ClosedRange<Int>, _ color: Color,
                           set: @escaping @MainActor @Sendable (Int) -> Void) -> some View {
        HStack {
            Text("\(value)% left").foregroundStyle(color).monospacedDigit()
            Stepper("Threshold", value: Binding(get: { value }, set: set), in: range, step: 5)
        }
    }

    private func setAlert(_ alert: MemoryAlert, enabled: Bool) {
        if !enabled { preferences.options.notify.remove(alert); return }
        requesting = true
        Task {
            if await menu.notifications.authorize() { preferences.options.notify.insert(alert) }
            requesting = false
        }
    }

    @ViewBuilder private var advanced: some View {
        group("Privacy") {
            row("Privacy Mode") { Toggle("Privacy Mode", isOn: $preferences.options.privacy) }
            Divider()
            row("Mask During Screen Sharing") {
                Toggle("Mask During Screen Sharing", isOn: $preferences.options.maskScreenSharing)
            }
            note("Privacy Mode hides model names, shows only the icon and silences alerts. Automatic masking follows macOS Screen Sharing. Turn on Privacy Mode for other recordings.")
        }
        group("Monitoring") {
            row("Menu Bar Refresh", "The open panel updates every second. Model changes update immediately.") {
                choices("Refresh", $preferences.options.refreshSeconds, [1, 2, 5, 10, 30]) { "\($0)s" }
            }
            Divider()
            Button("Reset Peak Marks") { menu.resetHistory() }.frame(minHeight: 36).foregroundStyle(.blue)
        }
        group("Command Line") {
            row("Terminal Helper") {
                switch commandStatus {
                case .installed, .available:
                    Button(commandStatus == .installed ? "Uninstall" : "Install", action: toggleCommand)
                        .foregroundStyle(.blue)
                case .occupied, .missing:
                    Text("Unavailable").foregroundStyle(.secondary)
                }
            }
            if let commandError { note(commandError) }
            else if commandStatus == .occupied { note("Another file already uses ~/.local/bin/hancho-memory.") }
            else if commandStatus == .missing { note("The helper is included in packaged builds of Hancho.") }
            else { note("Read system memory with ~/.local/bin/hancho-memory. Add --json for byte counts.") }
        }
        .onAppear { commandStatus = TerminalCommand(.memory).status }
        group("Diagnostics") {
            pick("Log Level", $preferences.logLevel)
            Divider()
            HStack {
                Button(copiedLog ? "Log Copied" : "Copy Log") {
                    let contents = menu.eventLog.lines.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    copiedLog = NSPasteboard.general.setString(contents, forType: .string)
                }
                Spacer()
                Button("Clear") { menu.eventLog = MemoryEventLog(); copiedLog = false }
            }
            .frame(minHeight: 36).foregroundStyle(.blue)
            .disabled(menu.eventLog.lines.isEmpty)
            .task(id: copiedLog) {
                guard copiedLog else { return }
                try? await Task.sleep(for: .seconds(2))
                copiedLog = false
            }
            note("Keeps up to 100 recent events in memory. Debug includes sample totals. Privacy Mode pauses logging.")
        }
        group("Updates") {
            row("Check Automatically") {
                Toggle("Check Automatically", isOn: Binding(get: { updater.automaticallyChecksForUpdates },
                                                          set: updater.setAutomaticallyChecksForUpdates))
                    .disabled(!updater.canConfigureAutomaticChecks)
            }
            Divider()
            row("Beta Updates") {
                Toggle("Beta Updates", isOn: Binding(get: { channel == AppUpdateChannel.beta.rawValue }, set: { enabled in
                    let selected: AppUpdateChannel = enabled ? .beta : .release
                    channel = selected.rawValue
                    updater.setUpdateChannel(selected)
                })).disabled(!updater.isConfigured)
            }
            Divider()
            Button("Check for Updates…", action: menu.checkUpdates)
                .disabled(!updater.canCheckForUpdates).foregroundStyle(.blue).frame(minHeight: 36)
            if !updater.isConfigured { note("Update checks are unavailable in this development build.") }
        }
    }

    private func toggleCommand() {
        let command = TerminalCommand(.memory)
        do {
            if commandStatus == .installed { try command.uninstall() }
            else { try command.install() }
            commandError = nil
        } catch { commandError = error.localizedDescription }
        commandStatus = command.status
    }
}
