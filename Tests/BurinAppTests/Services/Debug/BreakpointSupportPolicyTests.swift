import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class BreakpointSupportPolicyTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "BreakpointSupportPolicyTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)
    }

    override func tearDown() async throws {
        if let suiteName {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testMarkdownFilesAreBlocked() {
        let eligibility = BreakpointSupportPolicy.eligibility(
            forFilePath: "/tmp/notes.md",
            languageId: "markdown",
            displayName: "Markdown",
            defaults: defaults
        )

        XCTAssertEqual(
            eligibility,
            .blocked(reason: "Breakpoints aren't available in Markdown files because this file type is not executable.")
        )
    }

    func testTomlFilesAreBlocked() {
        let eligibility = BreakpointSupportPolicy.eligibility(
            forFilePath: "/tmp/config.toml",
            languageId: "toml",
            displayName: "TOML",
            defaults: defaults
        )

        XCTAssertFalse(eligibility.isAllowed)
    }

    func testBundledSourceLanguagesRemainAllowedWithoutAdapterCoverage() {
        let eligibility = BreakpointSupportPolicy.eligibility(
            forFilePath: "/tmp/Main.java",
            languageId: "java",
            displayName: "Java",
            defaults: defaults
        )

        XCTAssertEqual(eligibility, .allowed)
    }

    func testHarnFilesRemainAllowed() {
        let eligibility = BreakpointSupportPolicy.eligibility(
            forFilePath: "/tmp/pipeline.harn",
            languageId: "harn",
            displayName: "Harn",
            defaults: defaults
        )

        XCTAssertEqual(eligibility, .allowed)
    }

    func testOverrideAllowsBreakpointsInAnyFile() {
        defaults.set(true, forKey: BreakpointSupportPolicy.allowAnyFileDefaultsKey)

        let eligibility = BreakpointSupportPolicy.eligibility(
            forFilePath: "/tmp/notes.md",
            languageId: "markdown",
            displayName: "Markdown",
            defaults: defaults
        )

        XCTAssertEqual(eligibility, .allowed)
    }
}
