import Combine
import XCTest
@testable import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class ConversationManagerTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ConversationManagerTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    func testInitialState() {
        let manager = ConversationManager(defaults: defaults)
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertFalse(manager.isProcessing)
        XCTAssertFalse(manager.isConfigured)
    }

    func testRestoringAChatPublishesOneCompletePath() {
        let manager = ConversationManager(defaults: defaults)
        let tree = manager.tree
        let discarded = ChatEntry(kind: .assistantText, text: "Old", isStreaming: true)
        tree.append(entry: discarded, parentId: nil)
        _ = tree.activePath()
        let entries = (0..<500).map { index in
            ChatEntry(kind: .assistantText, text: "Reply \(index)", isStreaming: index == 499)
        }
        var changes = 0
        let observation = tree.structureWillChange.sink { changes += 1 }
        defer { observation.cancel() }

        manager.entries = entries

        XCTAssertEqual(changes, 1)
        XCTAssertEqual(tree.nodes.count, entries.count)
        XCTAssertEqual(tree.rootId, entries.first?.id)
        let path = tree.activePath()
        XCTAssertEqual(path.map(\.id), entries.map(\.id))
        for (index, node) in path.enumerated() {
            XCTAssertEqual(node.parentId, index == 0 ? nil : entries[index - 1].id)
            XCTAssertEqual(node.children, index + 1 == entries.count ? [] : [entries[index + 1].id])
        }
        XCTAssertNil(tree.streamingMessage(for: discarded.id))
        XCTAssertEqual(tree.streamingMessage(for: entries[499].id)?.text, "Reply 499")

        manager.entries = []
        XCTAssertNil(tree.rootId)
        XCTAssertTrue(tree.activePath().isEmpty)
        XCTAssertNil(tree.streamingMessage(for: entries[499].id))
    }

    func testClearConversation() {
        let manager = ConversationManager(defaults: defaults)
        manager.entries.append(ChatEntry(kind: .userMessage, text: "test"))
        manager.entries.append(ChatEntry(kind: .assistantText, text: "response"))
        manager.loadedSkillNames = ["explore-only"]
        manager.loadedSkillPrompts = ["## Loaded skill `explore-only`\n\nInspect only."]
        XCTAssertEqual(manager.entries.count, 2)

        manager.clearConversation()
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertTrue(manager.loadedSkillNames.isEmpty)
        XCTAssertTrue(manager.loadedSkillPrompts.isEmpty)
    }

    /// `/clear` and every conversation switch run `clearConversation()`, so the
    /// first turn after it must announce the resolved guidance again.
    func testClearConversationReannouncesGuidance() {
        let manager = ConversationManager(defaults: defaults)
        XCTAssertTrue(manager.guidanceNoticeTracker.claim())
        XCTAssertFalse(manager.guidanceNoticeTracker.claim())

        manager.clearConversation()
        XCTAssertTrue(manager.guidanceNoticeTracker.claim())
    }

    func testClearCommandAliases() {
        // `/clear` is canonical; `/new` and `/reset` are "start fresh" aliases,
        // matching the cross-surface command catalog.
        XCTAssertTrue(ConversationManager.isClearCommand("/clear"))
        XCTAssertTrue(ConversationManager.isClearCommand("/new"))
        XCTAssertTrue(ConversationManager.isClearCommand("/reset"))
        // Not aliases: arguments, near-misses, and unrelated commands.
        XCTAssertFalse(ConversationManager.isClearCommand("/clear all"))
        XCTAssertFalse(ConversationManager.isClearCommand("/news"))
        XCTAssertFalse(ConversationManager.isClearCommand("/compact"))
        XCTAssertEqual(ConversationManager.clearCommandAliases, ["/clear", "/new", "/reset"])
    }

    func testGeneratedIDESlashCommandsHaveChatHandlers() {
        let advertised = Set(SlashCommandRegistry().commands().map(\.name))
        let missing = advertised.subtracting(ConversationManager.builtInSlashCommandNames)
        XCTAssertTrue(missing.isEmpty, "Generated IDE slash commands without chat handlers: \(missing.sorted())")
    }

    func testSkillSlashListAndShowUseResolvedCatalog() throws {
        let root = try makeTemporaryDirectory("skill-slash")
        try writeProjectSkill(
            root: root,
            name: "ship-it",
            description: "Ship changes without losing context",
            body: "Always inspect zsh array and word-splitting behavior before writing shell loops."
        )

        let manager = ConversationManager(
            defaults: defaults,
            workspaceTrustResolver: ConversationManagerTrustTestSupport.resolver(trustedRoots: [root])
        )
        manager.projectRoot = root

        manager.handleSkillCommand("/skill list")
        let list = try XCTUnwrap(manager.entries.last?.text)
        XCTAssertTrue(list.contains("ship-it"))
        XCTAssertTrue(list.contains("/skill load <id-or-name>"))

        manager.handleSkillCommand("/skill show ship-it")
        let shown = try XCTUnwrap(manager.entries.last?.text)
        XCTAssertTrue(shown.contains("Skill: ship-it"))
        XCTAssertTrue(shown.contains("Always inspect zsh array"))
    }

    func testSkillsToggleGatesAutomaticHostCatalogEntries() throws {
        let root = try makeTemporaryDirectory("skills-toggle")
        try writeProjectSkill(
            root: root,
            name: "zsh-scripting",
            description: "Write zsh-safe shell snippets",
            body: "Prefer arrays and explicit expansion semantics."
        )

        let manager = ConversationManager(
            defaults: defaults,
            workspaceTrustResolver: ConversationManagerTrustTestSupport.resolver(trustedRoots: [root])
        )
        manager.projectRoot = root

        XCTAssertFalse(manager.automaticSkillCatalogEntries(for: root).isEmpty)

        manager.handleSkillsCommand("/skills off")
        XCTAssertFalse(manager.projectSkillsEnabled)
        XCTAssertTrue(manager.entries.last?.text.contains("OFF") == true)
        XCTAssertTrue(manager.automaticSkillCatalogEntries(for: root).isEmpty)

        manager.handleSkillsCommand("/skills on")
        XCTAssertTrue(manager.projectSkillsEnabled)
        XCTAssertFalse(manager.automaticSkillCatalogEntries(for: root).isEmpty)
    }

    func testUserRulesPersistence() {
        let manager = ConversationManager(defaults: defaults)
        manager.userRules = "Always use async/await"
        XCTAssertEqual(defaults.string(forKey: "burin_userRules"), "Always use async/await")

        let manager2 = ConversationManager(defaults: defaults)
        XCTAssertEqual(manager2.userRules, "Always use async/await")
    }

    func testSendMessageWithoutConfiguration() {
        let manager = ConversationManager(defaults: defaults)
        manager.sendMessage("hello")
        // Should not crash, just not do anything since no provider configured
        XCTAssertEqual(manager.entries.count, 0) // No provider = no entries added
    }

    func testChatEntryKinds() {
        let userEntry = ChatEntry(kind: .userMessage, text: "hello")
        XCTAssertEqual(userEntry.text, "hello")
        XCTAssertFalse(userEntry.isStreaming)

        let toolEntry = ChatEntry(kind: .toolCall, text: "", toolName: "read_file",
                                  toolInput: "test.swift", toolResult: "content")
        XCTAssertEqual(toolEntry.toolName, "read_file")
        XCTAssertFalse(toolEntry.isToolError)
    }

    func testMergeCaptainInvocationCarriesScopedPipelineInputAndGrants() throws {
        let manifest = try Self.makeMergeCaptainManifest()
        let invocation = PersonaInvocationBuilder.invocation(
            for: manifest,
            githubToken: "token-123"
        )

        XCTAssertEqual(invocation.manifestId, "merge_captain")
        XCTAssertEqual(invocation.pipelineName, "harn-persona://merge_captain")
        XCTAssertEqual(invocation.harnPackage?.persona, "merge_captain")
        XCTAssertEqual(invocation.harnPackage?.manifest, "personas/merge_captain/harn.toml")
        XCTAssertEqual(invocation.extraEnvironment["GITHUB_TOKEN"], "token-123")

        XCTAssertEqual(invocation.pipelineInput["mode"], .string("fixture"))
        XCTAssertEqual(invocation.pipelineInput["dry_run"], .bool(true))
        XCTAssertEqual(
            invocation.pipelineInput["fixture_path"],
            .string("personas/merge_captain/fixtures/github_snapshot.json")
        )
    }

    func testResolvedPipelineAndRuntimePayloadPreferPendingPersonaInvocation() throws {
        let manager = ConversationManager(defaults: defaults)
        manager.projectRoot = "/tmp/repo"
        manager.chatMode = .ask
        manager.loadedSkillNames = ["merge-captain"]
        let manifest = try Self.makeMergeCaptainManifest()
        manager.pendingPersonaInvocation = PersonaInvocationBuilder.invocation(
            for: manifest,
            githubToken: nil
        )

        XCTAssertEqual(manager.resolvedPipelineName(), "harn-persona://merge_captain")

        let payload = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        XCTAssertEqual(payload["selected_mode"], .string("ask"))
        XCTAssertEqual(payload["chat_mode"], .string("ask"))
        XCTAssertEqual(payload["loaded_skills"], .list([.string("merge-captain")]))

        XCTAssertEqual(payload["mode"], .string("fixture"))
        XCTAssertEqual(payload["dry_run"], .bool(true))
    }

    func testRepoAgentInvocationCarriesScopeRootAndCompleteModelMetadata() throws {
        try assertRepoAgentInvocationMetadata()
    }

    func testRepoAgentInvocationUsesRefreshedCatalogWithoutBundledAlias() throws {
        let registry = ProviderRegistry.shared
        defer { registry.resetToBundledCatalog() }
        let bundled = try ProviderRegistry.bundledCatalogLoad().get()
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: bundled) as? [String: Any])
        var models = try XCTUnwrap(catalog["models"] as? [[String: Any]])
        for index in models.indices {
            let aliases = models[index]["aliases"] as? [String] ?? []
            models[index]["aliases"] = aliases.filter { $0 != "gemma4-e4b" }
        }
        let aliases = try XCTUnwrap(catalog["aliases"] as? [[String: Any]])
        catalog["aliases"] = aliases.filter { $0["name"] as? String != "gemma4-e4b" }
        catalog["models"] = models
        try registry.refresh(catalogJSON: JSONSerialization.data(withJSONObject: catalog))
        XCTAssertFalse(registry.modelCatalog().isEmpty)
        XCTAssertNil(registry.resolve(modelID: "gemma4-e4b"))

        try assertRepoAgentInvocationMetadata()
    }

    private func assertRepoAgentInvocationMetadata() throws {
        let manager = ConversationManager(defaults: defaults)
        manager.projectRoot = "/tmp/repo"
        let modelID = try XCTUnwrap(ProviderRegistry.shared.modelCatalog().first).id
        let repoAgent = RepoAgentDefinition(
            id: "repo-agent-packages-auth-auth",
            name: "Auth Agent",
            description: "Work on auth.",
            model: modelID,
            tools: ["look", "search"],
            tier: .edit,
            memory: nil,
            isolation: .subdirectory,
            maxTurns: 8,
            body: "Stay inside auth.",
            path: "/tmp/repo/packages/auth/.burin/agents/auth.md",
            scopeRoot: "/tmp/repo/packages/auth",
            source: .burin
        )
        manager.pendingPersonaInvocation = PersonaInvocationBuilder.invocation(
            for: repoAgent.asPersonaManifest(),
            githubToken: nil
        )

        XCTAssertEqual(manager.pendingPersonaInvocation?.scopeRoot, "/tmp/repo/packages/auth")

        // The payload must use Harn's catalog values even if the host's
        // caller-held UI descriptor is stale after a catalog refresh.
        let payload = manager.runtimePipelineInputPayload(model: staleCatalogModel(id: modelID))
        try assertCatalogSelectionMetadata(payload, modelID: modelID)
        XCTAssertEqual(payload["dry_run"], HarnValue.bool(false))
        XCTAssertEqual(payload["selected_reasoning_policy"], HarnValue.string("auto"))
        XCTAssertNil(payload["selected_reasoning_effort"])
        XCTAssertNil(payload["selected_thinking"])
        XCTAssertNil(
            payload["selected_model_prefer_prefill_done"],
            "the legacy prefill plumbing has been replaced by the per-model supports_assistant_prefill capability gate inside the Harn pipeline"
        )
    }

    func testCompactCommandQueuesTypedCompactionPolicyForPipelineInput() {
        let manager = ConversationManager(defaults: defaults)

        manager.handleCompactCommand("/compact Preserve failing test output.")

        let payload = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        XCTAssertEqual(payload["request_model_compaction"], .bool(true))
        guard case .dict(let policy)? = payload["compaction_policy"] else {
            return XCTFail("expected compaction_policy dict")
        }
        XCTAssertEqual(policy["instructions"], .string("Preserve failing test output."))
        XCTAssertEqual(policy["author"], .string("ide"))
        XCTAssertEqual(policy["extend_default_instructions"], .bool(true))
        XCTAssertNil(manager.pendingManualCompactionPolicy)
    }

    func testRuntimePayloadCarriesWorkspaceAnchor() throws {
        let manager = ConversationManager(defaults: defaults)
        let primary = try makeTemporaryDirectory("primary")
        let readonly = try makeTemporaryDirectory("readonly")
        let sandboxed = try makeTemporaryDirectory("sandboxed")
        manager.workspace = Workspace(
            primaryPath: primary,
            additionalRoots: [
                MountedRoot(path: readonly, mountMode: .readOnly),
                MountedRoot(path: sandboxed, mountMode: .sandboxed)
            ]
        )
        manager.projectRoot = primary

        let payload = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        let anchor = try XCTUnwrap(payload["workspace_anchor"]?.asDict)
        XCTAssertEqual(anchor["primary"], .string(primary))
        let roots = try XCTUnwrap(anchor["additional_roots"]?.asList)
        XCTAssertEqual(roots.count, 2)
        XCTAssertEqual(roots[0].asDict?["path"], .string(readonly))
        XCTAssertEqual(roots[0].asDict?["mount_mode"], .string("read_only"))
        XCTAssertEqual(roots[1].asDict?["path"], .string(sandboxed))
        XCTAssertEqual(roots[1].asDict?["mount_mode"], .string("sandboxed"))
    }

    func testWorkspaceAnchorChangeReanchorsManagerEnvironmentAndExecutor() throws {
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        let initial = try makeTemporaryDirectory("initial")
        let next = try makeTemporaryDirectory("next")
        let readonly = try makeTemporaryDirectory("readonly")
        let sandboxed = try makeTemporaryDirectory("sandboxed")
        manager.applyWorkspace(Workspace(primaryPath: initial), recreateToolExecutor: true)
        let executor = try XCTUnwrap(manager.toolExecutor)
        let env = IDEAgentEnvironment(projectRoot: initial, toolExecutor: executor)

        manager.applyWorkspaceAnchorChange(
            HarnWorkspaceAnchorChange(
                sessionId: "session-1",
                previous: HarnWorkspaceAnchor(primary: initial),
                current: HarnWorkspaceAnchor(
                    primary: next,
                    additionalRoots: [
                        HarnWorkspaceMountedRoot(path: readonly, mountMode: "read_only"),
                        HarnWorkspaceMountedRoot(path: sandboxed, mountMode: "sandboxed")
                    ]
                ),
                carryTranscript: true,
                reason: "test"
            ),
            environment: env
        )

        XCTAssertEqual(manager.projectRoot, next)
        XCTAssertEqual(manager.workspace?.primary.path, next)
        XCTAssertEqual(manager.toolExecutor?.projectRoot, next)
        XCTAssertEqual(env.projectRoot, next)
        XCTAssertEqual(manager.toolExecutor?.additionalRoots, [sandboxed])
        XCTAssertEqual(manager.toolExecutor?.readOnlyAdditionalRoots, [readonly])
        XCTAssertNil(manager.toolExecutor?.validatePathInProject((next as NSString).appendingPathComponent("file.txt")))
        XCTAssertNil(manager.toolExecutor?.validatePathInProject((sandboxed as NSString).appendingPathComponent("file.txt")))
        XCTAssertNil(manager.toolExecutor?.validatePathForRead((readonly as NSString).appendingPathComponent("file.txt")))
        XCTAssertNotNil(manager.toolExecutor?.validatePathInProject((readonly as NSString).appendingPathComponent("file.txt")))
        XCTAssertEqual(
            manager.toolExecutor?.resolvePath("relative.txt"),
            (next as NSString).appendingPathComponent("relative.txt")
        )
    }

    func testMountWorkspaceRootUpdatesManagerExecutorAndPipelineAnchor() throws {
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        let primary = try makeTemporaryDirectory("primary")
        let readonly = try makeTemporaryDirectory("readonly")
        manager.applyWorkspace(Workspace(primaryPath: primary), recreateToolExecutor: true)

        let change = manager.mountWorkspaceRoot(path: readonly, mountMode: .readOnly)

        XCTAssertEqual(change, .added)
        XCTAssertEqual(manager.workspace?.additionalRoots.map(\.path), [readonly])
        XCTAssertEqual(manager.toolExecutor?.readOnlyAdditionalRoots, [readonly])
        XCTAssertTrue(manager.toolExecutor?.additionalRoots.isEmpty ?? false)
        XCTAssertNil(manager.toolExecutor?.validatePathForRead((readonly as NSString).appendingPathComponent("file.txt")))
        XCTAssertNotNil(manager.toolExecutor?.validatePathInProject((readonly as NSString).appendingPathComponent("file.txt")))

        let anchor = try XCTUnwrap(manager.workspaceAnchorPipelineValue()?.asDict)
        let roots = try XCTUnwrap(anchor["additional_roots"]?.asList)
        XCTAssertEqual(roots.first?.asDict?["path"], .string(readonly))
        XCTAssertEqual(roots.first?.asDict?["mount_mode"], .string("read_only"))
    }

    func testReanchorWorkspaceUpdatesManagerExecutorAndPipelineAnchor() throws {
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        let primary = try makeTemporaryDirectory("primary")
        let next = try makeTemporaryDirectory("next")
        let readonly = try makeTemporaryDirectory("readonly")
        manager.applyWorkspace(
            Workspace(
                primaryPath: primary,
                additionalRoots: [MountedRoot(path: readonly, mountMode: .readOnly)]
            ),
            recreateToolExecutor: true
        )

        let change = manager.reanchorWorkspace(
            path: next,
            carryConversation: true,
            compactTranscript: false
        )

        XCTAssertEqual(change, .reanchored)
        XCTAssertEqual(manager.projectRoot, next)
        XCTAssertEqual(manager.workspace?.primary.path, next)
        XCTAssertTrue(manager.workspace?.additionalRoots.isEmpty ?? false)
        XCTAssertEqual(manager.toolExecutor?.projectRoot, next)
        XCTAssertTrue(manager.toolExecutor?.additionalRoots.isEmpty ?? false)
        XCTAssertTrue(manager.toolExecutor?.readOnlyAdditionalRoots.isEmpty ?? false)
        XCTAssertNil(manager.toolExecutor?.validatePathInProject((next as NSString).appendingPathComponent("file.txt")))
        XCTAssertNotNil(manager.toolExecutor?.validatePathForRead((readonly as NSString).appendingPathComponent("file.txt")))

        let anchor = try XCTUnwrap(manager.workspaceAnchorPipelineValue()?.asDict)
        XCTAssertEqual(anchor["primary"], .string(next))
        XCTAssertEqual(anchor["additional_roots"], .list([]))
    }

    func testReanchorWorkspaceWithoutCarryClearsConversationState() throws {
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        let primary = try makeTemporaryDirectory("primary")
        let next = try makeTemporaryDirectory("next")
        manager.applyWorkspace(Workspace(primaryPath: primary), recreateToolExecutor: true)
        manager.entries.append(ChatEntry(kind: .userMessage, text: "hello"))
        manager.restoreMessageHistory([["role": "user", "content": "hello"]])
        manager.loadedSkillNames = ["demo"]
        manager.loadedSkillPrompts = ["loaded"]
        manager.currentRunRecordPath = "/tmp/nonexistent-run-record.json"

        let change = manager.reanchorWorkspace(
            path: next,
            carryConversation: false,
            compactTranscript: false
        )

        XCTAssertEqual(change, .reanchored)
        XCTAssertEqual(manager.projectRoot, next)
        XCTAssertEqual(manager.workspace?.primary.path, next)
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertTrue(manager.getMessageHistory().isEmpty)
        XCTAssertTrue(manager.loadedSkillNames.isEmpty)
        XCTAssertNil(manager.currentRunRecordPath)
    }

    func testReanchorWorkspaceReloadsTargetPermissionPolicy() throws {
        let primary = try makeTemporaryDirectory("primary")
        let next = try makeTemporaryDirectory("next")
        let manager = ConversationManager(
            defaults: defaults,
            workspaceSideEffectsEnabled: false,
            workspaceTrustResolver: ConversationManagerTrustTestSupport.resolver(trustedRoots: [primary, next])
        )
        try writeWorkspacePolicy(root: primary, id: "old-policy")
        try writeWorkspacePolicy(root: next, id: "target-policy")
        manager.applyWorkspace(Workspace(primaryPath: primary), recreateToolExecutor: true)

        _ = manager.reanchorWorkspace(
            path: next,
            carryConversation: true,
            compactTranscript: false
        )

        let payload = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        let policy = try XCTUnwrap(payload["approval_policy"]?.asDict)
        let rules = policy["rules"]?.asList ?? []
        let ruleIDs = Set(rules.compactMap { $0.asDict?["id"]?.asString })
        XCTAssertTrue(ruleIDs.contains("target-policy"))
        XCTAssertFalse(ruleIDs.contains("old-policy"))
    }

    func testRepoAgentPathClassifierIsSafeOffMainActor() async {
        let matches = await Task.detached {
            [
                ConversationManager.isRepoAgentPath("/tmp/project/.burin/agents/reviewer.md"),
                ConversationManager.isRepoAgentPath("/tmp/project/.claude/agents/reviewer.md"),
                ConversationManager.isRepoAgentPath("/tmp/project/.github/agents/reviewer.md"),
                ConversationManager.isRepoAgentPath("/tmp/project/Sources/App.swift")
            ]
        }.value

        XCTAssertEqual(matches, [true, true, true, false])
    }

    func testAppendMessageToHistoryBuildsInitialPromptContentForVisionImages() throws {
        try withSelectedModel(matching: { $0.supportsVision }, run: {
            let manager = ConversationManager(defaults: defaults)
            let imageData = Data([0x01, 0x02, 0x03])
            let imageBlock = HarnValue.dict([
                "type": .string("image"),
                "media_type": .string("image/png"),
                "base64": .string("AQID")
            ])
            let textBlock = HarnValue.dict([
                "type": .string("text"),
                "text": .string("Describe this image")
            ])
            manager.pendingImages = [imageData]

            manager.appendMessageToHistory("Describe this image")

            XCTAssertTrue(manager.pendingImages.isEmpty)
            XCTAssertEqual(manager.pendingPromptImageContent, [imageBlock])
            let consumedImageBlocks = manager.consumePendingPromptImageContent()
            XCTAssertEqual(consumedImageBlocks, [imageBlock])
            XCTAssertTrue(manager.pendingPromptImageContent.isEmpty)
            XCTAssertEqual(
                manager.initialPromptContent(for: "Describe this image", imageBlocks: consumedImageBlocks),
                [imageBlock, textBlock]
            )

            let lastMessage = try XCTUnwrap(manager.messageHistory.last)
            XCTAssertEqual(lastMessage["role"] as? String, "user")
            let contentBlocks = try XCTUnwrap(lastMessage["content"] as? [[String: Any]])
            XCTAssertEqual(contentBlocks.count, 2)
            XCTAssertEqual(contentBlocks.last?["type"] as? String, "text")
            XCTAssertEqual(contentBlocks.last?["text"] as? String, "Describe this image")
        })
    }

    func testAppendMessageToHistoryPreservesAuthoredImagesRegardlessOfSelectedModel() throws {
        try withSelectedModel(matching: { !$0.supportsVision }, run: {
            let manager = ConversationManager(defaults: defaults)
            manager.pendingImages = [Data([0x01, 0x02, 0x03])]

            manager.appendMessageToHistory("Describe this image")

            XCTAssertTrue(manager.pendingImages.isEmpty)
            XCTAssertEqual(manager.pendingPromptImageContent.count, 1)
            XCTAssertEqual(manager.initialPromptContent(for: "Describe this image")?.first?.asDict?["base64"]?.asString, "AQID")
            let content = try XCTUnwrap(manager.messageHistory.last?["content"] as? [[String: Any]])
            XCTAssertEqual(content.first?["base64"] as? String, "AQID")
            XCTAssertEqual(content.last?["text"] as? String, "Describe this image")
        })
    }

}

// MARK: - Prompt assembly

@MainActor
extension ConversationManagerTests {
    func testInitialPromptContentCarriesLoadedSkillsAndAttachedResource() {
        let manager = ConversationManager(defaults: defaults)
        manager.loadedSkillPrompts = ["Always cite the file you read."]
        manager.pendingResourceContent = "README: run make setup first."

        let prompt = manager.buildMessageText("How do I build?")

        XCTAssertEqual(
            manager.initialPromptContent(for: "How do I build?", prompt: prompt, imageBlocks: []),
            [.dict([
                "type": .string("text"),
                "text": .string(
                    "[Attached MCP Resource]\nREADME: run make setup first.\n\n"
                        + "[Loaded Skills]\nAlways cite the file you read.\n\nHow do I build?"
                )
            ])]
        )
        XCTAssertNil(manager.initialPromptContent(for: "How do I build?", prompt: "How do I build?", imageBlocks: []))
    }
}

// MARK: - Helpers

@MainActor
extension ConversationManagerTests {
    static func makeMergeCaptainManifest(
        extraFixturePayload: [String: HarnValue] = [:]
    ) throws -> PersonaManifest {
        PersonaManifest(
            id: "merge_captain",
            name: "Merge Captain",
            description: "Harn-owned persona.",
            version: "0.1.0",
            iconName: "arrow.triangle.merge",
            pipeline: "harn-persona://merge_captain",
            autonomy: .edit,
            sideEffect: .external,
            riskyCapabilities: [],
            triggers: [PersonaTrigger(kind: .manual, label: "Run from sidebar")],
            tools: ["github", "ci"],
            budgets: PersonaBudgets(maxTokens: 80_000, maxUSD: 12.0),
            modelPolicy: PersonaModelPolicy(preferred: "gpt-5.4-mini"),
            handoffs: [],
            contextPacks: [PersonaContextPack(name: "repo_policy", description: "Repo policy")],
            evals: [PersonaEvalReference(
                name: "merge_captain_smoke",
                path: "personas/merge_captain/evals/merge_captain_smoke.json"
            )],
            receipts: PersonaReceiptPolicy(required: true),
            fixtures: [
                PersonaFixture(
                    name: "smoke",
                    description: "Smoke",
                    payload: .dict([
                        "mode": .string("fixture"),
                        "fixture_path": .string("personas/merge_captain/fixtures/github_snapshot.json"),
                        "dry_run": .bool(true)
                    ].merging(extraFixturePayload) { _, new in new })
                )
            ],
            harnPackage: PersonaHarnPackage(
                manifest: "personas/merge_captain/harn.toml",
                persona: "merge_captain",
                package: "harn-merge-captain-persona"
            )
        )
    }

    func withSelectedModel(
        matching predicate: (LLMModel) -> Bool,
        run test: () throws -> Void
    ) throws {
        let registry = ModelRegistry.shared
        let originalModelId = registry.selectedModelId
        let originalProvider = registry.selectedProvider
        guard let model = registry.allModels.first(where: predicate) else {
            throw XCTSkip("No model in the test catalog matched the requested capability")
        }

        registry.selectModel(model)
        defer {
            if let originalModel = registry.model(id: originalModelId, provider: originalProvider) {
                registry.selectModel(originalModel)
            }
        }
        try test()
    }

    func makeTemporaryDirectory(_ name: String) throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ConversationManagerTests-\(UUID().uuidString)-\(name)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return (path as NSString).standardizingPath
    }

    func writeWorkspacePolicy(root: String, id: String) throws {
        let policyPath = PermissionPolicyStore.workspacePolicyPath(projectRoot: root)
        try FileManager.default.createDirectory(
            atPath: (policyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try """
        {"version":1,"rules":[{"id":"\(id)","action":"ask","match":{"tool":"run"}}]}
        """.write(toFile: policyPath, atomically: true, encoding: .utf8)
    }

    func writeProjectSkill(
        root: String,
        name: String,
        description: String,
        body: String
    ) throws {
        let dir = URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent(".burin/skills/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        ---
        name: \(name)
        description: \(description)
        ---

        \(body)
        """.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }
}

@MainActor
private func assertCatalogSelectionMetadata(
    _ payload: [String: HarnValue],
    modelID: String
) throws {
    let catalog = ProviderRegistry.shared
    let resolved = try XCTUnwrap(catalog.resolve(modelID: modelID))
    let entry = try XCTUnwrap(catalog.modelEntry(id: resolved.modelID, provider: resolved.provider))

    XCTAssertEqual(payload["selected_model"], HarnValue.string(resolved.modelID))
    XCTAssertEqual(payload["selected_provider"], HarnValue.string(resolved.provider))
    XCTAssertEqual(payload["selected_model_context_window"], HarnValue.int(entry.effectiveContextWindow))
    XCTAssertEqual(payload["selected_model_supports_tools"], HarnValue.bool(entry.capabilities.contains("tools")))
    XCTAssertEqual(payload["selected_model_supports_vision"], HarnValue.bool(entry.capabilities.contains("vision")))
    XCTAssertEqual(payload["selected_tool_format"], resolved.toolFormat.map(HarnValue.string))
}

private func staleCatalogModel(id: String) -> LLMModel {
    LLMModel(
        id: id,
        name: "Stale UI descriptor",
        provider: .huggingface,
        capabilities: [.tools, .vision],
        contextWindow: 1
    )
}
