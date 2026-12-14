import XCTest
@testable import BurinCore

/// Verifies ACP `session/update` skill and tool-search events route to
/// the corresponding `AgentDelegate` hooks, so the IDE's Tool Use chip
/// row can subscribe to live skill lifecycle and tool promotion
/// without polling transcript text.
final class HarnHostServerSkillEventsTests: XCTestCase {

    private func makeServer(delegate: AgentDelegate) -> HarnHostServer {
        let projectRoot = NSTemporaryDirectory()
            .appending("harn-skill-events-\(UUID().uuidString)")
        return makeServer(projectRoot: projectRoot, delegate: delegate)
    }

    private func makeServer(projectRoot: String, delegate: AgentDelegate) -> HarnHostServer {
        try? FileManager.default.createDirectory(
            atPath: projectRoot,
            withIntermediateDirectories: true
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(atPath: projectRoot)
        }
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        return HarnHostServer(context: ctx, environment: env, delegate: delegate, pipelineBridge: bridge)
    }

    func testSkillActivatedRoutesToDelegate() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("skill_activated"),
            "_meta": .object([
                "harn": .object([
                    "skillName": .string("ship"),
                    "iteration": .int(1),
                    "reason": .string("metadata match")
                ])
            ])
        ]))

        XCTAssertEqual(recorder.activated, [.init(name: "ship", iteration: 1, reason: "metadata match")])
    }

    func testSkillActivatedWithoutIdentityDoesNotRoute() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("skill_activated"),
            "_meta": .object([
                "harn": .object([
                    "skillName": .string(""),
                    "iteration": .int(1)
                ])
            ])
        ]))
        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("skill_activated"),
            "_meta": .object([
                "harn": .object([
                    "skillName": .string("ship")
                ])
            ])
        ]))

        XCTAssertEqual(recorder.activated, [])
    }

    func testSkillDeactivatedRoutesToDelegate() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("skill_deactivated"),
            "_meta": .object([
                "harn": .object([
                    "skillName": .string("ship"),
                    "iteration": .int(2)
                ])
            ])
        ]))

        XCTAssertEqual(recorder.deactivated, [.init(name: "ship", iteration: 2)])
    }

    func testSkillScopeToolsRoutesToDelegate() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("skill_scope_tools"),
            "_meta": .object([
                "harn": .object([
                    "skillName": .string("ship"),
                    "allowedTools": .array([.string("deploy_service"), .string("look")])
                ])
            ])
        ]))

        XCTAssertEqual(recorder.scoped, [.init(name: "ship", tools: ["deploy_service", "look"])])
    }

    func testToolSearchQueryRoutesToDelegate() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("tool_search_query"),
            "_meta": .object([
                "harn": .object([
                    "toolUseId": .string("tool-use-1"),
                    "name": .string("tool_search"),
                    "query": .object(["q": .string("deploy")]),
                    "strategy": .string("bm25"),
                    "mode": .string("client")
                ])
            ])
        ]))

        XCTAssertEqual(recorder.searchQueries, [.init(query: "deploy", strategy: "bm25", mode: "client")])
    }

    func testToolSearchResultRoutesToDelegate() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("tool_search_result"),
            "_meta": .object([
                "harn": .object([
                    "toolUseId": .string("tool-use-1"),
                    "promoted": .array([.string("deploy_service")]),
                    "strategy": .string("bm25"),
                    "mode": .string("client")
                ])
            ])
        ]))

        XCTAssertEqual(
            recorder.searchResults,
            [.init(promoted: ["deploy_service"], strategy: "bm25", mode: "client")]
        )
    }

    func testNestedToolSearchQueryRoutesToDelegate() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("sid-1"),
            "update": .object([
                "sessionUpdate": .string("tool_search_query"),
                "_meta": .object([
                    "harn": .object([
                        "toolUseId": .string("tool-use-1"),
                        "name": .string("tool_search"),
                        "query": .object(["q": .string("deploy")]),
                        "strategy": .string("bm25"),
                        "mode": .string("client")
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(recorder.searchQueries, [.init(query: "deploy", strategy: "bm25", mode: "client")])
    }

    func testNestedToolSearchResultRoutesToDelegate() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("sid-1"),
            "update": .object([
                "sessionUpdate": .string("tool_search_result"),
                "_meta": .object([
                    "harn": .object([
                        "toolUseId": .string("tool-use-1"),
                        "promoted": .array([.string("deploy_service"), .string("run")]),
                        "strategy": .string("bm25"),
                        "mode": .string("client")
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(
            recorder.searchResults,
            [.init(promoted: ["deploy_service", "run"], strategy: "bm25", mode: "client")]
        )
    }

    func testMissingSkillNameIsIgnored() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("skill_activated"),
            "_meta": .object([
                "harn": .object([
                    "iteration": .int(1)
                ])
            ])
        ]))

        XCTAssertTrue(recorder.activated.isEmpty)
    }

    func testSkillStateTypedCheckpointRoutesToDelegate() {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "_harn/agentEvent", params: .object([
            "sessionId": .string("sid-1"),
            "kind": .string("typed_checkpoint"),
            "checkpoint": .object([
                "schema": .string("burin.skill_state.v1"),
                "kind": .string("skill_state"),
                "states": .array([
                    .object([
                        "name": .string("zsh-scripting"),
                        "state": .string("shown"),
                        "eligible": .bool(true),
                        "shown": .bool(true),
                        "omitted": .bool(false),
                        "loaded": .bool(false),
                        "reason": .string("Detected zsh")
                    ]),
                    .object([
                        "name": .string("python-scripting"),
                        "state": .string("omitted"),
                        "eligible": .bool(true),
                        "shown": .bool(false),
                        "omitted": .bool(true),
                        "loaded": .bool(false),
                        "omissionReason": .string("over card budget")
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(recorder.skillStates.count, 1)
        XCTAssertEqual(recorder.skillStates[0].map(\.name), ["zsh-scripting", "python-scripting"])
        XCTAssertEqual(recorder.skillStates[0][0].state, .shown)
        XCTAssertEqual(recorder.skillStates[0][1].omissionReason, "over card budget")
    }

    func testContextSnapshotTypedCheckpointPersistsLiveHarnPayload() throws {
        let projectRoot = NSTemporaryDirectory()
            .appending("harn-context-snapshot-\(UUID().uuidString)")
        let server = makeServer(projectRoot: projectRoot, delegate: SkillEventRecorder())

        server.handleNotification(method: "_harn/agentEvent", params: .object([
            "sessionId": .string("sid-1"),
            "kind": .string("typed_checkpoint"),
            "checkpoint": .object([
                "schema": .string(HarnContextSnapshot.schemaIdentifier),
                "assembled_at": .string("2026-07-15T12:34:56Z"),
                "project_root": .string(projectRoot),
                "system_prompt": .string("exact live prompt"),
                "layers": .array([
                    .object([
                        "id": .string("project_rules"),
                        "title": .string("Project Rules"),
                        "token_ceiling": .int(4_000),
                        "body": .string("Follow AGENTS.md"),
                        "estimated_tokens": .int(4)
                    ])
                ])
            ])
        ]))

        let snapshot = try XCTUnwrap(HarnContextSnapshotStore().read(workspaceRoot: projectRoot))
        XCTAssertEqual(snapshot.systemPrompt, "exact live prompt")
        XCTAssertEqual(snapshot.layers.map(\.id), ["project_rules"])
        XCTAssertEqual(snapshot.layers.first?.body, "Follow AGENTS.md")
    }

    func testReviewChangesetTypedCheckpointRoutesToDelegate() throws {
        let recorder = SkillEventRecorder()
        let server = makeServer(delegate: recorder)

        server.handleNotification(method: "_harn/agentEvent", params: .object([
            "sessionId": .string("sid-1"),
            "kind": .string("typed_checkpoint"),
            "checkpoint": .object([
                "schema": .string("harn.review_changeset.v1"),
                "status": .string("ok"),
                "counts": .object([
                    "files_structural": .int(1),
                    "files_reshaped_only": .int(0),
                    "files_degraded": .int(0),
                    "symbols_added": .int(0),
                    "symbols_removed": .int(0),
                    "symbols_moved": .int(0),
                    "symbols_renamed": .int(0),
                    "signatures_changed": .int(1),
                    "exported_signatures_changed": .int(1)
                ]),
                "changes": .array([]),
                "candidate_callers": .array([])
            ])
        ]))

        let changeset = try XCTUnwrap(recorder.reviewChangesets.first)
        XCTAssertEqual(changeset.status, "ok")
        XCTAssertEqual(changeset.counts.signaturesChanged, 1)
        XCTAssertEqual(changeset.counts.exportedSignaturesChanged, 1)
    }
}

private final class SkillEventRecorder: AgentDelegate {
    struct Activated: Equatable { let name: String; let iteration: Int; let reason: String? }
    struct Deactivated: Equatable { let name: String; let iteration: Int }
    struct Scoped: Equatable { let name: String; let tools: [String] }
    struct SearchQuery: Equatable { let query: String; let strategy: String?; let mode: String? }
    struct SearchResult: Equatable { let promoted: [String]; let strategy: String?; let mode: String? }

    private struct State {
        var activated: [Activated] = []
        var deactivated: [Deactivated] = []
        var scoped: [Scoped] = []
        var skillStates: [[SkillStateSnapshot]] = []
        var searchQueries: [SearchQuery] = []
        var searchResults: [SearchResult] = []
        var reviewChangesets: [HarnReviewChangeset] = []
    }
    private let state = MutexBox(initialState: State())

    var activated: [Activated] { state.withLock { $0.activated } }
    var deactivated: [Deactivated] { state.withLock { $0.deactivated } }
    var scoped: [Scoped] { state.withLock { $0.scoped } }
    var skillStates: [[SkillStateSnapshot]] { state.withLock { $0.skillStates } }
    var searchQueries: [SearchQuery] { state.withLock { $0.searchQueries } }
    var searchResults: [SearchResult] { state.withLock { $0.searchResults } }
    var reviewChangesets: [HarnReviewChangeset] { state.withLock { $0.reviewChangesets } }

    func agentSkillActivated(name: String, iteration: Int, reason: String?) {
        state.withLock { $0.activated.append(.init(name: name, iteration: iteration, reason: reason)) }
    }
    func agentSkillDeactivated(name: String, iteration: Int) {
        state.withLock { $0.deactivated.append(.init(name: name, iteration: iteration)) }
    }
    func agentSkillScopeTools(skillName: String, allowedTools: [String]) {
        state.withLock { $0.scoped.append(.init(name: skillName, tools: allowedTools)) }
    }
    func agentSkillStatesUpdated(_ states: [SkillStateSnapshot]) {
        state.withLock { $0.skillStates.append(states) }
    }
    func agentToolSearchQuery(query: String, strategy: String?, mode: String?) {
        state.withLock { $0.searchQueries.append(.init(query: query, strategy: strategy, mode: mode)) }
    }
    func agentToolSearchResult(promoted: [String], strategy: String?, mode: String?) {
        state.withLock { $0.searchResults.append(.init(promoted: promoted, strategy: strategy, mode: mode)) }
    }
    func agentReviewChangesetUpdated(_ changeset: HarnReviewChangeset) {
        state.withLock { $0.reviewChangesets.append(changeset) }
    }
}
