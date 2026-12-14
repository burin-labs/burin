import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class ConversationRuntimePayloadTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ConversationRuntimePayloadTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    func testRuntimePayloadCarriesWebToolsSetting() {
        defaults.set(false, forKey: SettingsRegistry.enableWebTools.key)
        let disabledManager = ConversationManager(defaults: defaults)
        XCTAssertEqual(
            disabledManager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)["web_tools_enabled"],
            .bool(false)
        )

        defaults.set(true, forKey: SettingsRegistry.enableWebTools.key)
        let enabledManager = ConversationManager(defaults: defaults)
        XCTAssertEqual(
            enabledManager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)["web_tools_enabled"],
            .bool(true)
        )
    }

    /// bc#9547. The IDE's real payload builder must deliver the agent settings
    /// the sandboxed pipeline cannot read. Without them the repository commit
    /// checks read undelivered on every IDE run, and the terminal wrap-up
    /// ignores the person's opt-out.
    func testRuntimePayloadDeliversTheAgentSettings() {
        let manager = ConversationManager(defaults: defaults)

        let payload = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)

        let expected = AgentSettings.load().pipelineInputFields
        XCTAssertEqual(
            Set(expected.keys),
            ["terminal_wrapup_enabled", "user_rules_include_other_agents"]
        )
        for (key, value) in expected {
            XCTAssertEqual(payload[key], .bool(value), key)
        }
    }

    /// The agent settings are the person's. A persona overlay that sets one
    /// cannot switch it: the builder applies the settings after every overlay,
    /// and the persona boundary drops the host-owned keys it was handed.
    func testNoPersonaOverlayCanSwitchTheAgentSettings() throws {
        let expected = AgentSettings.load().pipelineInputFields
        let flipped = expected.mapValues { HarnValue.bool(!$0) }
        let manager = ConversationManager(defaults: defaults)
        let invocation = PersonaInvocationBuilder.invocation(
            for: try ConversationManagerTests.makeMergeCaptainManifest(extraFixturePayload: flipped),
            githubToken: nil
        )
        XCTAssertTrue(
            Set(invocation.pipelineInput.keys).isDisjoint(with: AgentSettings.pipelineInputKeys),
            "the persona boundary must drop host-owned keys"
        )
        XCTAssertEqual(invocation.pipelineInput["mode"], .string("fixture"))

        // An overlay that still carries them, however it was built, loses to
        // the settings in the final payload.
        manager.pendingPersonaInvocation = AgentPersonaInvocation(
            manifestId: invocation.manifestId,
            displayName: invocation.displayName,
            pipelineName: invocation.pipelineName,
            harnPackage: invocation.harnPackage,
            pipelineInput: invocation.pipelineInput.merging(flipped) { _, new in new },
            extraEnvironment: invocation.extraEnvironment,
            launchPrompt: invocation.launchPrompt,
            scopeRoot: invocation.scopeRoot
        )
        let payload = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)

        for (key, value) in expected {
            XCTAssertEqual(payload[key], .bool(value), key)
        }
        XCTAssertEqual(payload["mode"], .string("fixture"), "the rest of the overlay still applies")
    }

    func testRuntimePayloadUsesBurinOwnedUserStateRoot() {
        let manager = ConversationManager(defaults: defaults)

        let payload = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)

        XCTAssertEqual(
            payload["user_state_root"],
            .string(BurinPlatformPaths.userStateDirectory)
        )
    }

    func testRuntimePayloadCanUseRunEnvironmentWebToolsSnapshot() {
        defaults.set(true, forKey: SettingsRegistry.enableWebTools.key)
        let manager = ConversationManager(defaults: defaults)

        let payload = manager.runtimePipelineInputPayload(
            model: ModelRegistry.shared.selectedModel,
            webToolsEnabled: false
        )

        XCTAssertEqual(payload["web_tools_enabled"], .bool(false))
    }

    func testRuntimePayloadUsesEffectiveManagedTransportWithoutChangingCatalogModelIdentity() {
        let manager = ConversationManager(defaults: defaults)
        let model = LLMModel(
            id: "accounts/fireworks/models/gpt-oss-120b",
            name: "GPT OSS",
            provider: .fireworks,
            capabilities: [.tools, .streaming]
        )

        let payload = manager.runtimePipelineInputPayload(
            model: model,
            runtimeProvider: "burin"
        )

        XCTAssertEqual(payload["selected_provider"], .string("burin"))
        XCTAssertEqual(payload["selected_model_provider"], .string("fireworks"))
        XCTAssertEqual(
            payload["selected_model"],
            .string("accounts/fireworks/models/gpt-oss-120b")
        )
    }
}
