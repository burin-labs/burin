@testable import BurinCore
import XCTest

final class AgentContextTests: XCTestCase {

    func testDryRunOverrideWithoutConfig() {
        let ctx = AgentContext(projectRoot: "/tmp", task: "test")
        XCTAssertFalse(ctx.isDryRun)
        ctx.isDryRun = true
        XCTAssertTrue(ctx.isDryRun)
    }

    func testConfigBackedProperties() {
        let config = AgentPipelineConfig(
            selectedModelId: "qwen3.5:35b-a3b-coding-nvfp4",
            selectedProvider: "ollama",
            executorModelId: "qwen3.5:35b-a3b-coding-nvfp4",
            executorProvider: "ollama",
            maxDurationSeconds: 42,
            dryRun: true
        )
        let ctx = AgentContext(projectRoot: "/tmp", task: "test", config: config)
        XCTAssertEqual(ctx.maxDurationSeconds, 42)
        XCTAssertTrue(ctx.isDryRun)
        XCTAssertEqual(config.selectedModelId, "qwen3.5:35b-a3b-coding-nvfp4")
        XCTAssertEqual(config.executorProvider, "ollama")
    }
}
