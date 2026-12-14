@testable import BurinApp
import XCTest
import BurinCore

final class SessionTitleServiceTests: XCTestCase {
    /// A session keyed only for a provider the naming ladder does not list
    /// (bc#9433) is named only if the IDE hands the pipeline its own route.
    func testTitleInputCarriesTheSessionsOwnProviderAndModel() throws {
        let session = LLMModel(
            id: "accounts/fireworks/models/kimi-k2-instruct",
            name: "Kimi K2 (Fireworks)",
            displayName: "Kimi K2",
            provider: .fireworks,
            capabilities: Set(),
            contextWindow: 131_072
        )

        let input = try XCTUnwrap(SessionTitleService.Request(
            projectRoot: "/tmp/project",
            firstPrompt: "Fix the parser",
            recon: nil,
            siblingTitles: [],
            model: "auto",
            sessionRoute: SessionTitleService.SessionRoute(session)
        ).pipelineInput)

        XCTAssertEqual(input["session_provider"]?.asString, "fireworks")
        XCTAssertEqual(input["session_model"]?.asString, "accounts/fireworks/models/kimi-k2-instruct")
    }
}
