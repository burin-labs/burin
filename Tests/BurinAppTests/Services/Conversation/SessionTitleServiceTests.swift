@testable import BurinApp
import XCTest
import BurinCore

final class SessionTitleServiceTests: XCTestCase {
    /// A session keyed only for a provider the naming ladder does not list
    /// (bc#9433) is named only if the IDE hands the pipeline its own route.
    func testTitleInputCarriesTheSessionsOwnProviderAndModel() throws {
        let session = HarnSessionEntry(
            kind: .agentLoop, label: "chat", projectRoot: "/tmp/project",
            model: "accounts/fireworks/models/kimi-k2-instruct", provider: "fireworks"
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
