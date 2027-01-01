import XCTest
@testable import BurinApp

final class DateTimeAgoTests: XCTestCase {
    func testLastMinuteAndFutureReadNow() {
        let english = Locale(identifier: "en_US")
        XCTAssertEqual(Date(timeIntervalSinceNow: -20).timeAgo(locale: english), "now")
        XCTAssertEqual(Date(timeIntervalSinceNow: 3600).timeAgo(locale: english), "now")
    }

    func testFollowsTheLanguage() {
        let fiveMinutesAgo = Date(timeIntervalSinceNow: -300)
        XCTAssertEqual(fiveMinutesAgo.timeAgo(locale: Locale(identifier: "en_US")), "5 min. ago")
        XCTAssertEqual(fiveMinutesAgo.timeAgo(locale: Locale(identifier: "de_DE")), "vor 5 Min.")
    }
}
