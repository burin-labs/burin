import XCTest
@testable import BurinCore

final class AgentPipelineRunnerEntrySelectionTests: XCTestCase {
    func testDefaultRequestsUseTheCanonicalEntry() {
        for requested in ["", "  ", "mode/auto", "  mode/auto  "] {
            XCTAssertEqual(
                AgentPipelineRunner.resolvedEntryPipelineName(requested: requested),
                AgentPipelineRunner.defaultEntryPipelineName
            )
        }
    }

    func testExplicitRequestsKeepTheirEntry() {
        XCTAssertEqual(
            AgentPipelineRunner.resolvedEntryPipelineName(requested: "  workspace/setup  "),
            "workspace/setup"
        )
    }
}
