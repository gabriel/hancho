import FritzUpdates
import XCTest
@testable import Hancho

final class UpdatePreferencesTests: XCTestCase {
    func testOnlyPublicChannelsAreAvailable() {
        XCTAssertEqual(UpdatePreferences.channels, [.release, .beta])
        XCTAssertTrue(AppUpdateChannel.release.allowedSparkleChannels.isEmpty)
        XCTAssertEqual(AppUpdateChannel.beta.allowedSparkleChannels, ["beta"])
    }

    func testFirstLaunchAndExplicitChoiceSurviveChangingDistributions() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func channel(_ distribution: String?) -> AppUpdateChannel {
            UpdatePreferences.initialChannel(defaults: defaults, distribution: distribution)
        }

        XCTAssertEqual(channel("beta"), .beta)
        XCTAssertEqual(channel("release"), .beta)
        defaults.set("release", forKey: UpdatePreferences.key)
        XCTAssertEqual(channel("beta"), .release)

        defaults.set("staging", forKey: UpdatePreferences.key)
        XCTAssertEqual(channel("staging"), .release)
        XCTAssertEqual(defaults.string(forKey: UpdatePreferences.key), "release")
        defaults.removeObject(forKey: UpdatePreferences.key)
        XCTAssertEqual(channel(nil), .release)
        XCTAssertNil(defaults.string(forKey: UpdatePreferences.key))
        XCTAssertEqual(channel("beta"), .beta)
    }
}
