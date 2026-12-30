import FritzChatUI
import SettingsUI
import SwiftUI

struct AppearancePreferences: DynamicProperty {
    @AppStorage("appearance") var appearance = AppAppearance.system
    @AppStorage("theme") var theme = HanchoTheme.neutral
}

enum HanchoTheme: String, CaseIterable {
    case neutral, ocean, sage, plum

    var accent: Color? {
        switch self {
        case .neutral: nil
        case .ocean: .blue
        case .sage: Color(red: 0.29, green: 0.57, blue: 0.43)
        case .plum: .purple
        }
    }

    func chatBackground(in scheme: ColorScheme) -> Color {
        // Flatten the user bubble's tint against the transcript. A translucent
        // composer would show messages scrolling underneath the editor.
        let dark = scheme == .dark
        let tone = accent ?? (dark ? .white : .black)
        let amount = accent == nil ? (dark ? 0.11 : 0.055) : (dark ? 0.24 : 0.12)
        return FritzWindowStyle.workspaceBackground.mix(with: tone, by: amount, in: .device)
    }
}

struct GeneralSettings: View {
    @Environment(\.colorScheme) private var scheme
    private var preferences = AppearancePreferences()
    private let command = TerminalCommand(.hancho)
    @State private var status = TerminalCommand.Status.missing
    @State private var commandError: String?

    var body: some View {
        SettingsForm {
            Section {
                SettingsPicker("Appearance", selection: preferences.$appearance, style: .segmented) {
                    ForEach(AppAppearance.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                SettingsRow("Theme", layout: .stacked) {
                    HStack(spacing: 10) {
                        ForEach(HanchoTheme.allCases, id: \.self) { theme in
                            themeButton(theme)
                        }
                    }
                }
            } header: {
                Text("General")
            }
            Section {
                SettingsRow("hancho", subtitle: "~/.local/bin/hancho") {
                    switch status {
                    case .available, .installed:
                        Button(status == .installed ? "Uninstall" : "Install", action: toggleCommand)
                    case .occupied, .missing:
                        Text("Unavailable").foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Command Line")
            } footer: {
                if let commandError {
                    Text(commandError)
                } else {
                    switch status {
                    case .available:
                        Text("Search, download and run models in Terminal. Install creates a link for your account.")
                    case .installed:
                        Text("Run ~/.local/bin/hancho --help in Terminal. Add ~/.local/bin to your PATH to use hancho anywhere.")
                            .textSelection(.enabled)
                    case .occupied:
                        Text("Another file already uses ~/.local/bin/hancho.")
                    case .missing:
                        Text("The command is included in packaged builds of Hancho.")
                    }
                }
            }
            .onAppear { status = command.status }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                status = command.status
            }
        }
    }

    private func toggleCommand() {
        do {
            if status == .installed { try command.uninstall() }
            else { try command.install() }
            commandError = nil
        } catch { commandError = error.localizedDescription }
        status = command.status
    }

    private func themeButton(_ theme: HanchoTheme) -> some View {
        let selected = preferences.theme == theme
        let fill = theme.chatBackground(in: scheme)
        return Button {
            preferences.theme = theme
        } label: {
            VStack(spacing: 6) {
                VStack(alignment: .trailing, spacing: 8) {
                    Capsule().fill(fill).frame(width: 36, height: 10)
                    VStack(alignment: .leading, spacing: 4) {
                        Capsule().fill(.tertiary).frame(height: 3)
                        Capsule().fill(.tertiary).frame(width: 28, height: 3)
                    }
                    RoundedRectangle(cornerRadius: 6).fill(fill).frame(height: 16)
                        .overlay(alignment: .trailing) {
                            Circle().fill(theme.accent ?? .accentColor).frame(width: 8).padding(4)
                        }
                }
                .padding(9)
                .background(FritzWindowStyle.workspaceBackground, in: .rect(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(selected ? theme.accent ?? .accentColor : .primary.opacity(0.15),
                                      lineWidth: selected ? 2 : 1)
                }
                Text(theme.rawValue.capitalized).font(.callout)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
