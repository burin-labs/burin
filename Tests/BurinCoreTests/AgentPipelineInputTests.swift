import XCTest
@testable import BurinCore

final class AgentPipelineInputTests: XCTestCase {
    func testSurfaceOverlaysCannotOverrideAgentSettings() {
        let settings = AgentSettings()
        var overlay = settings.pipelineInputFields.mapValues { HarnValue.bool(!$0) }
        overlay["selected_provider"] = .string("managed")
        overlay["persona"] = .string("reviewer")
        overlay["execution"] = .dict(["cwd": .string("/fixture")])
        let input = AgentPipelineInput.build(
            task: "  inspect the parser  ", model: ("fixture", "mock"),
            mode: "agent", webToolsEnabled: false, dryRun: false,
            fields: overlay, settings: settings
        )
        XCTAssertEqual(input["task"], .string("inspect the parser"))
        XCTAssertEqual(input["selected_model"], .string("fixture"))
        XCTAssertEqual(input["selected_provider"], .string("managed"))
        XCTAssertEqual(input["persona"], .string("reviewer"))
        XCTAssertEqual(input["execution"], .dict(["cwd": .string("/fixture")]))
        for (key, value) in settings.pipelineInputFields {
            XCTAssertEqual(input[key], .bool(value), key)
        }
    }
}
