import FritzChatUI
import FritzUpdateUI
import FritzUpdates
import SettingsUI
import SwiftUI

enum UpdatePreferences {
    static let key = "updateChannel"
    static let channels: [AppUpdateChannel] = [.release, .beta]

    /// The download determines the initial choice only. Installing a later stable
    /// build must not unsubscribe a beta user, or vice versa.
    static func initialChannel(
        defaults: UserDefaults = .standard,
        distribution: String? = Bundle.main.object(forInfoDictionaryKey: "HanchoUpdateChannel") as? String
    ) -> AppUpdateChannel {
        if let saved = channels.first(where: { $0.rawValue == defaults.string(forKey: key) }) {
            return saved
        }
        // A local optimized build shares the distribution bundle ID. It must
        // not preselect Release for a user's first downloaded beta.
        guard let distribution else { return .release }
        let initial: AppUpdateChannel = distribution == "beta" ? .beta : .release
        defaults.set(initial.rawValue, forKey: key)
        return initial
    }
}

struct HanchoSettings: View {
    @ObservedObject var updater: AppUpdater
    @AppStorage(UpdatePreferences.key) private var channel = AppUpdateChannel.release.rawValue

    private var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return "\(version) (\(build))"
    }

    var body: some View {
        SettingsForm {
            Section {
                SettingsRow("Hancho", subtitle: "Version \(version)") {
                    Button("Check for Updates") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                }
                AppUpdateChannelPicker(selection: $channel, updater: updater, channels: UpdatePreferences.channels)
                    .disabled(!updater.isConfigured)
                AppUpdateChecksToggle(updater: updater)
            } header: {
                Text("Updates")
            } footer: {
                if !updater.isConfigured {
                    Text("Update checks are unavailable in this development build.")
                } else if updater.startupState == .failed {
                    Text("Couldn’t start the updater. Reopen Hancho or download the latest version from [hancho.app](https://hancho.app).")
                } else if channel == AppUpdateChannel.beta.rawValue {
                    Text("Beta includes early builds and stable releases.")
                } else {
                    Text("Release includes stable versions only.")
                }
            }
        }
        .font(.system(size: 14))
        .frame(minWidth: 440, minHeight: 240)
        .fritzWindowBackground(resizable: true)
    }
}
