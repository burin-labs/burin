import XCTest
@testable import BurinCore

final class LaunchOriginTests: XCTestCase {
    func testAPackagedAppIsInstalled() {
        XCTAssertFalse(LaunchOrigin.isFromSource(bundlePath: "/Applications/Burin.app"))
        XCTAssertFalse(
            LaunchOrigin.isFromSource(bundlePath: "/Applications/Burin.app/Contents/MacOS")
        )
        XCTAssertFalse(
            LaunchOrigin.isFromSource(bundlePath: "/Applications/Burin Code.app/Contents/MacOS")
        )
    }

    func testAHostToolAppIsNotAnInstalledProduct() {
        XCTAssertTrue(
            LaunchOrigin.isFromSource(
                bundlePath: "/Applications/Xcode.app/Contents/Developer/usr/bin/xctest"
            )
        )
    }

    func testACheckoutBinaryIsFromSource() {
        XCTAssertTrue(LaunchOrigin.isFromSource(bundlePath: "/Users/dev/burin-code/.build/debug"))
        XCTAssertTrue(LaunchOrigin.isFromSource(bundlePath: "/tmp/burinPackageTests.xctest"))
    }

    func testInstalledCopyNamesReinstallInsteadOfMakeSetup() {
        XCTAssertEqual(
            HarnPromptFailureNotice.runtimeSetupRemedy(isFromSource: false),
            "Reinstall Burin, then reopen it."
        )
        XCTAssertTrue(
            HarnPromptFailureNotice.runtimeSetupRemedy(isFromSource: true).contains("make setup")
        )
    }
}
