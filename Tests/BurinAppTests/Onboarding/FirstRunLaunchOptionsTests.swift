import XCTest
@testable import BurinApp

final class FirstRunLaunchOptionsTests: XCTestCase {
    func testDemoFlagIsDetected() {
        XCTAssertTrue(FirstRunLaunchOptions(arguments: ["burin", "--demo"]).demoRequested)
        XCTAssertFalse(FirstRunLaunchOptions(arguments: ["burin"]).demoRequested)
    }
}
