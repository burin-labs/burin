import SwiftUI
import XCTest
import AcceptanceSupport
@testable import BurinApp

final class BurinMotionTests: XCTestCase {
    /// Either switch alone must stop motion; losing one is invisible in ordinary use.
    func testEitherReduceMotionSettingRemovesEveryAnimation() throws {
        let defaults = try XCTUnwrap(TestUserDefaults.suite("BurinMotionTests-\(UUID().uuidString)"))
        func animation(_ speed: BurinMotion.Speed, system: Bool) -> Animation? {
            BurinMotion.animation(speed, reduced: AccessibilityPreferences.shouldReduceMotion(
                systemReducedMotion: system, defaults: defaults
            ))
        }

        for speed in BurinMotion.Speed.allCases {
            XCTAssertNotNil(animation(speed, system: false))
            XCTAssertNil(animation(speed, system: true))
        }
        defaults.set(true, forKey: BurinAccessibilityDefaultsKey.reduceMotion)
        for speed in BurinMotion.Speed.allCases {
            XCTAssertNil(animation(speed, system: false))
        }
    }
}
