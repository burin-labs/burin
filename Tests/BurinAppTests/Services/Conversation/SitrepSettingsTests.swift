@testable import BurinApp
import XCTest
import AcceptanceSupport

final class SitrepSettingsTests: XCTestCase {
    private var suite: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "SitrepSettingsTests-\(UUID().uuidString)"
        suite = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() {
        suite.removePersistentDomain(forName: suiteName)
        suite = nil
        suiteName = nil
        super.tearDown()
    }

    func testEnabledDefaultsToTrueWhenUnset() {
        XCTAssertTrue(SitrepSettings.enabled(defaults: suite))
    }

    func testEnabledRespectsExplicitFalse() {
        suite.set(false, forKey: SitrepSettings.enabledDefaultsKey)
        XCTAssertFalse(SitrepSettings.enabled(defaults: suite))
    }

    func testAudienceDefaultsToIDE() {
        XCTAssertEqual(SitrepSettings.audience(defaults: suite), "ide")
    }

    func testAudienceTrimsWhitespaceAndFallsBack() {
        suite.set("   ", forKey: SitrepSettings.audienceDefaultsKey)
        XCTAssertEqual(SitrepSettings.audience(defaults: suite), "ide")
    }

    func testAudienceHonorsExplicitTui() {
        suite.set("tui", forKey: SitrepSettings.audienceDefaultsKey)
        XCTAssertEqual(SitrepSettings.audience(defaults: suite), "tui")
    }

    func testMaxTokensClampsForCompactAudience() {
        XCTAssertEqual(SitrepSettings.maxTokens(for: "tui"), 200)
        XCTAssertEqual(SitrepSettings.maxTokens(for: "compact"), 200)
        XCTAssertEqual(SitrepSettings.maxTokens(for: "ide"), 400)
        XCTAssertEqual(SitrepSettings.maxTokens(for: "something-else"), 400)
    }

    func testSitrepCardDecodesPopulatedEnvelope() throws {
        let jsonString = """
        {
            "summary": "STATE — A.\\nWORK — B.\\nNEXT — C.",
            "lines": ["STATE — A.", "WORK — B.", "NEXT — C."],
            "provider_used": "anthropic",
            "model_used": "claude-haiku-4-5-20251001",
            "skipped": false,
            "reason": null
        }
        """
        let json = Data(jsonString.utf8)
        let card = try JSONDecoder().decode(SitrepCard.self, from: json)
        XCTAssertTrue(card.hasResult)
        XCTAssertEqual(card.lines.count, 3)
        XCTAssertEqual(card.providerUsed, "anthropic")
        XCTAssertEqual(card.modelUsed, "claude-haiku-4-5-20251001")
        XCTAssertFalse(card.skipped)
    }

    func testSitrepCardDecodesSkippedEnvelope() throws {
        let jsonString = """
        {
            "summary": "",
            "lines": [],
            "provider_used": null,
            "model_used": null,
            "skipped": true,
            "reason": "no_available_provider"
        }
        """
        let json = Data(jsonString.utf8)
        let card = try JSONDecoder().decode(SitrepCard.self, from: json)
        XCTAssertFalse(card.hasResult)
        XCTAssertTrue(card.skipped)
        XCTAssertEqual(card.reason, "no_available_provider")
        XCTAssertEqual(
            card.unavailableMessage,
            "Sitrep unavailable — no LLM provider key configured."
        )
    }

    func testSitrepCardUnavailableMessagesCoverKnownReasons() {
        let cases: [(String, String)] = [
            ("no_available_provider", "Sitrep unavailable — no LLM provider key configured."),
            ("empty_transcript", "Sitrep unavailable — empty transcript."),
            ("no_transcript", "Sitrep unavailable — host did not pass a transcript."),
            ("something_unknown", "Sitrep unavailable.")
        ]
        for (reason, expected) in cases {
            let card = SitrepCard(
                summary: "",
                lines: [],
                providerUsed: nil,
                modelUsed: nil,
                skipped: true,
                reason: reason
            )
            XCTAssertEqual(card.unavailableMessage, expected, "reason=\(reason)")
        }
    }
}
