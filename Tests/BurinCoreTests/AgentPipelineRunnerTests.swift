//
//  AgentPipelineRunnerTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class AgentPipelineRunnerTests: XCTestCase {
    func testMakePipelineInputValueUsesBurinOwnedUserStateRoot() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "gpt-5.4-mini",
                selectedProvider: "openai"
            ),
            environment: environment,
            delegate: MockAgentDelegate()
        )

        let value = runner.makePipelineInputValue(environment: environment)

        XCTAssertEqual(
            value.asDict?["user_state_root"],
            .string(BurinPlatformPaths.userStateDirectory)
        )
    }

    func testMakePipelineInputValueIncludesTaskWhenProvided() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        let delegate = MockAgentDelegate()
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "gpt-5.4-mini",
                selectedProvider: "openai"
            ),
            environment: environment,
            delegate: delegate
        )

        let value = runner.makePipelineInputValue(task: "  fix the parser  ", environment: environment)

        XCTAssertEqual(value.asDict?["task"], .string("fix the parser"))
    }

    func testMakePipelineInputValueIncludesSelectedMode() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        environment.agentMode = .ask
        let delegate = MockAgentDelegate()
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "gpt-5.4-mini",
                selectedProvider: "openai"
            ),
            environment: environment,
            delegate: delegate
        )

        let value = runner.makePipelineInputValue(environment: environment)

        XCTAssertEqual(value.asDict?["selected_mode"], .string("ask"))
    }

    func testMakePipelineInputValueCarriesWebToolsSetting() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        let delegate = MockAgentDelegate()
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "gpt-5.4-mini",
                selectedProvider: "openai"
            ),
            environment: environment,
            delegate: delegate
        )

        environment.webToolsEnabled = false
        XCTAssertEqual(
            runner.makePipelineInputValue(environment: environment).asDict?["web_tools_enabled"],
            .bool(false)
        )

        environment.webToolsEnabled = true
        XCTAssertEqual(
            runner.makePipelineInputValue(environment: environment).asDict?["web_tools_enabled"],
            .bool(true)
        )
    }

    func testMakePipelineInputValueIncludesApprovalPolicy() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        let delegate = MockAgentDelegate()
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "gpt-5.4-mini",
                selectedProvider: "openai",
                approvalMode: .prompt
            ),
            environment: environment,
            delegate: delegate
        )

        let value = runner.makePipelineInputValue(environment: environment)
        let rules = value.asDict?["approval_policy"]?.asDict?["rules"]?.asList ?? []

        XCTAssertTrue(rules.contains { $0.asDict?["id"] == .string("mode-prompt-all") })
    }

    func testMakePipelineInputValueIncludesGuardModelForLocalMLSecurity() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        let delegate = MockAgentDelegate()
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "gpt-5.4-mini",
                selectedProvider: "openai",
                securityMode: .localMl,
                securityGuardModel: "llama-prompt-guard-2-86m"
            ),
            environment: environment,
            delegate: delegate
        )

        let securityPolicy = runner.makePipelineInputValue(environment: environment)
            .asDict?["security_policy"]?.asDict

        XCTAssertEqual(securityPolicy?["mode"], .string("local-ml"))
        XCTAssertEqual(securityPolicy?["guard_model"], .string("llama-prompt-guard-2-86m"))
    }

    func testMakePipelineInputValueOmitsGuardModelOutsideLocalMLSecurity() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        let delegate = MockAgentDelegate()
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "gpt-5.4-mini",
                selectedProvider: "openai",
                securityMode: .strict,
                securityGuardModel: "llama-prompt-guard-2-86m"
            ),
            environment: environment,
            delegate: delegate
        )

        let securityPolicy = runner.makePipelineInputValue(environment: environment)
            .asDict?["security_policy"]?.asDict

        XCTAssertEqual(securityPolicy?["mode"], .string("strict"))
        XCTAssertNil(securityPolicy?["guard_model"])
    }

    func testMakePipelineInputValueIncludesToolFormatAndReasoningPolicyHints() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        let delegate = MockAgentDelegate()
        // `cb-gpt-oss-120b` keeps a native alias pin on a Harn-native route.
        // Strict Harn routes such as Codestral/Devstral are intentionally not
        // valid positive cases: their product aliases must inherit the safer
        // Harn-selected format.
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "cb-gpt-oss-120b",
                selectedProvider: "cerebras",
                smartModelId: "opus47",
                smartProvider: "anthropic"
            ),
            environment: environment,
            delegate: delegate
        )

        let value = runner.makePipelineInputValue(environment: environment)

        XCTAssertEqual(
            value.asDict?["selected_tool_format"],
            .string("native"),
            "An alias with an explicit tool_format pin should plumb it through"
        )

        // Aliases that leave tool_format unset inherit the catalog model's
        // preferred format, matching Rust TUI/headless model resolution.
        let unsetRunner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "ollama-gemma4",
                selectedProvider: "ollama"
            ),
            environment: environment,
            delegate: delegate
        )
        XCTAssertEqual(
            unsetRunner.makePipelineInputValue(environment: environment)
                .asDict?["selected_tool_format"],
            .string("text")
        )

        XCTAssertEqual(value.asDict?["selected_reasoning_policy"], .string("auto"))
        XCTAssertEqual(value.asDict?["smart_reasoning_policy"], .string("auto"))
        XCTAssertNil(value.asDict?["selected_thinking"])
        XCTAssertNil(value.asDict?["smart_thinking"])
    }

    /// The assistant-prefill lever is now gated by Harn's per-model
    /// `supports_assistant_prefill` capability inside the Harn pipeline
    /// (`lib/runtime/prefill.harn`). The runner must not thread any
    /// `selected_model_prefer_prefill_done` shim — the capability matrix
    /// is the single source of truth.
    func testMakePipelineInputValueDoesNotPlumbLegacyPrefillFlag() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        let delegate = MockAgentDelegate()
        for modelID in ["local-gemma4-e4b", "claude-opus-4-6", "or-gemini-flash"] {
            let runner = AgentPipelineRunner(
                config: AgentPipelineConfig(
                    selectedModelId: modelID,
                    selectedProvider: "local"
                ),
                environment: environment,
                delegate: delegate
            )
            let value = runner.makePipelineInputValue(environment: environment)
            XCTAssertNil(
                value.asDict?["selected_model_prefer_prefill_done"],
                "pipeline input must not carry the legacy prefill shim for \(modelID); the Harn pipeline reads the supports_assistant_prefill capability directly"
            )
        }
    }

    func testMakePipelineInputValueIncludesHeadlessResumeOptions() {
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-runner-tests")
        let delegate = MockAgentDelegate()
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(
                selectedModelId: "gpt-5.4-mini",
                selectedProvider: "openai",
                resumeSessionId: "session-123",
                resumeStatePath: "/tmp/burin-agent-state.json"
            ),
            environment: environment,
            delegate: delegate
        )

        let value = runner.makePipelineInputValue(environment: environment)
        let input = value.asDict

        XCTAssertEqual(input?["transcript"]?.asDict?["session_id"], .string("session-123"))
        XCTAssertEqual(input?["resume_path"], .string("/tmp/burin-agent-state.json"))
        XCTAssertEqual(input?["persist_path"], .string("/tmp/burin-agent-state.json"))
    }

    func testEffectiveSelectedContextWindowUsesCatalogRuntimeWindowForLlamacpp() {
        let config = AgentPipelineConfig(
            selectedModelId: "local-qwen3.6",
            selectedProvider: "llamacpp"
        )

        XCTAssertEqual(
            config.effectiveSelectedContextWindow(environment: [:]),
            65_536,
            "llama.cpp should use the catalog runtime context when the IDE/user has not set an override"
        )
    }

    func testEffectiveSelectedContextWindowUsesIDEContextOverrideForLocalProviders() {
        let llamacppConfig = AgentPipelineConfig(
            selectedModelId: "local-qwen3.6",
            selectedProvider: "llamacpp",
            extraEnvironment: ["HARN_OLLAMA_NUM_CTX": "49152"]
        )
        let ollamaConfig = AgentPipelineConfig(
            selectedModelId: "ollama-gemma4",
            selectedProvider: "ollama",
            extraEnvironment: ["HARN_OLLAMA_NUM_CTX": "49152"]
        )

        XCTAssertEqual(llamacppConfig.effectiveSelectedContextWindow(environment: [:]), 49_152)
        XCTAssertEqual(ollamaConfig.effectiveSelectedContextWindow(environment: [:]), 49_152)
    }
}
