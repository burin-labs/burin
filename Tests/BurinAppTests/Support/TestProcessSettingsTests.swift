import SwiftUI
import XCTest

/// Each test process has saved settings of its own. Without that, a test reads
/// what other checkouts, earlier runs and its neighbours left behind.
final class TestProcessSettingsTests: XCTestCase {
    private let key = "burin_testProcessSettings"

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    func testASavedValueNeverReachesTheSettingsFile() {
        UserDefaults.standard.set("mine", forKey: key)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "mine")
        XCTAssertNil(CFPreferencesCopyAppValue(key as CFString, kCFPreferencesCurrentApplication))
    }

    func testLaunchArgumentsWinAndSystemSettingsStillShow() {
        UserDefaults.standard.set("saved", forKey: key)
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        UserDefaults.standard.setVolatileDomain(
            arguments.merging([key: "argument"]) { $1 }, forName: UserDefaults.argumentDomain)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "argument")
        XCTAssertNotNil(UserDefaults.standard.array(forKey: "AppleLanguages"))
    }

    /// The app's settings screens redraw because SwiftUI observes the stored key.
    @MainActor
    func testAStoredSettingStillUpdatesItsView() {
        struct Shown: View {
            @AppStorage("burin_testProcessSettings") var value = "none"
            let seen: (String) -> Void
            var body: some View {
                seen(value)
                return Text(value)
            }
        }
        var seen: [String] = []
        let hosting = NSHostingView(rootView: Shown { seen.append($0) })
        hosting.frame = CGRect(x: 0, y: 0, width: 100, height: 40)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(seen.last, "none")
        UserDefaults.standard.set("changed", forKey: key)
        let end = Date().addingTimeInterval(30)
        while seen.last != "changed", Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            hosting.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(seen.last, "changed")
    }
}
