import XCTest

@testable import BurinCore

final class LLMPipelineInputContractTests: XCTestCase {
    func testAgentPipelineRunnerInputMatchesLLMSchema() throws {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-llm-contract")
        environment.agentMode = .agent
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "ollama-gemma4",
                selectedProvider: "ollama",
                executorModelId: "qwen3:32b",
                executorProvider: "ollama",
                smartModelId: "opus47",
                smartProvider: "anthropic",
                maxDurationSeconds: 120,
                dryRun: true,
                enableReflection: true,
                planOnly: true,
                verifyCommand: "swift test",
                contextWindow: 32_768
            ),
            environment: environment,
            delegate: MockAgentDelegate()
        )

        let input = runner.makePipelineInputValue(environment: environment)

        try SchemaContractAssertions.assertEncodableValue(
            input.toACPValue(),
            matchesSchemaNamed: "llm_pipeline_input"
        )
        try SchemaContractAssertions.assertStringSet(
            Set(AgentMode.allCases.map { $0.rawValue.lowercased() }),
            equalsStringEnumAt: ["properties", "selected_mode", "enum"],
            inSchemaNamed: "llm_pipeline_input"
        )
    }
}
