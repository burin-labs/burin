import AcceptanceSupport
import XCTest
@testable import BurinCore

/// Verifies the unified `dispatchHostCall(capability:operation:params:)`
/// entry point used by both the agent loop and the DAP debug path.
/// These tests pin the JSON ↔ ACPValue conversion contract that the DAP
/// reverse-request bridge relies on, and confirm unknown capabilities
/// surface as `HarnVMError.hostCapabilityUnavailable`.
final class HarnHostServerUnifiedDispatchTests: XCTestCase {

    private func makeServer() -> HarnHostServer {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        return HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)
    }

    func testUnknownCapabilityThrows() async {
        let server = makeServer()
        do {
            _ = try await server.dispatchHostCall(
                capability: "definitely_not_a_capability",
                operation: "nope",
                params: [:]
            )
            XCTFail("expected hostCapabilityUnavailable")
        } catch let error as HarnVMError {
            switch error {
            case .hostCapabilityUnavailable(let name):
                XCTAssertTrue(name.contains("definitely_not_a_capability"))
            default:
                XCTFail("expected .hostCapabilityUnavailable, got \(error)")
            }
        } catch {
            XCTFail("expected HarnVMError, got \(error)")
        }
    }

    func testRegisteredCallbackRoundTrips() async throws {
        let server = makeServer()
        let projectRoot = makeProjectRoot()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        let registry = HostCallbackRegistry()
        registry.register("host.workspace.echo") { args in
            let echoed = args["msg"]?.asString ?? ""
            return .dict(["value": .string(echoed.uppercased())])
        }
        ctx.hostCallbacks = registry

        // Build a fresh server bound to this context so the callback is
        // visible to dispatchHostCall via context.hostCallbacks.
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let pipelineBridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server2 = HarnHostServer(
            context: ctx,
            environment: env,
            delegate: del,
            pipelineBridge: pipelineBridge
        )
        _ = server  // silence unused warning

        let result = try await server2.dispatchHostCall(
            capability: "workspace",
            operation: "echo",
            params: ["msg": "hello"]
        )

        guard let dict = result as? [String: Any] else {
            return XCTFail("expected dict result, got \(String(describing: result))")
        }
        XCTAssertEqual(dict["value"] as? String, "HELLO")
    }

    func testRegisteredCallbackPreservesJSONZeroAndOneAsIntegers() async throws {
        let projectRoot = makeProjectRoot()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        let registry = HostCallbackRegistry()
        registry.register("host.workspace.inspect_scalars") { args in
            func typeName(_ value: HarnValue?) -> HarnValue {
                switch value {
                case .int: return .string("int")
                case .bool: return .string("bool")
                case .float: return .string("float")
                case .string: return .string("string")
                case .nilValue: return .string("nil")
                case .list: return .string("list")
                case .dict: return .string("dict")
                case nil: return .string("missing")
                }
            }
            return .dict([
                "zero": typeName(args["zero"]),
                "one": typeName(args["one"]),
                "false": typeName(args["false"]),
                "true": typeName(args["true"])
            ])
        }
        ctx.hostCallbacks = registry
        let delegate = MinimalAgentDelegate()
        let server = HarnHostServer(
            context: ctx,
            environment: MinimalAgentEnvironment(projectRoot: projectRoot),
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        let data = Data(#"{"zero":0,"one":1,"false":false,"true":true}"#.utf8)
        let params = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        guard let result = try await server.dispatchHostCall(
            capability: "workspace",
            operation: "inspect_scalars",
            params: params
        ) as? [String: Any] else {
            return XCTFail("expected scalar inspection result")
        }

        XCTAssertEqual(result["zero"] as? String, "int")
        XCTAssertEqual(result["one"] as? String, "int")
        XCTAssertEqual(result["false"] as? String, "bool")
        XCTAssertEqual(result["true"] as? String, "bool")
    }

    func testWorkspaceWriteFallbackRejectsPathEscape() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let pipelineBridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(
            context: ctx,
            environment: env,
            delegate: del,
            pipelineBridge: pipelineBridge
        )
        let escapedPath = ((projectRoot as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("escaped.txt")
        addTeardownBlock { try? FileManager.default.removeItem(atPath: escapedPath) }

        guard let result = try await server.dispatchHostCall(
            capability: "workspace",
            operation: "write_text",
            params: ["path": "../escaped.txt", "content": "escape"]
        ) as? [String: Any] else {
            return XCTFail("expected workspace write result")
        }

        XCTAssertEqual(result["success"] as? Bool, false)
        XCTAssertEqual(result["is_error"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: escapedPath))
    }

    func testSkillMatchRequestUsesRegisteredCallback() async throws {
        let projectRoot = makeProjectRoot()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        let registry = HostCallbackRegistry()
        registry.register(HarnHostServer.skillMatchCallbackName) { _ in
            .list([
                .dict([
                    "name": .string("explore-only"),
                    "score": .float(9),
                    "reason": .string("Loaded via command palette")
                ])
            ])
        }
        ctx.hostCallbacks = registry

        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let pipelineBridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(
            context: ctx,
            environment: env,
            delegate: del,
            pipelineBridge: pipelineBridge
        )

        let result = try await server.handleRequest(
            ACPRequest(
                id: 1,
                method: "skill/match",
                params: .object([
                    "prompt": .string("Explore this codebase"),
                    "candidates": .array([
                        .object(["name": .string("explore-only")])
                    ])
                ])
            )
        )

        guard let matches = result.objectValue?["matches"]?.arrayValue else {
            return XCTFail("expected normalized matches array")
        }
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.objectValue?["name"]?.stringValue, "explore-only")

        let capabilities = try await server.handleRequest(
            ACPRequest(id: 12, method: "builtin_call", params: .object([
                "name": .string("host_capabilities"),
                "args": .array([])
            ]))
        )
        XCTAssertNil(
            capabilities["skill"],
            "ACP skill/match must not synthesize a host.skill capability"
        )
        XCTAssertFalse(server.hostOperationExists(capability: "skill", op: "match"))
    }

    func testRequestPlannerQuestionRoutesThroughDelegate() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = RecordingPlannerQuestionDelegate(answer: "use LRU")
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let result = try await server.dispatchHostCall(
            capability: "agent",
            operation: "request_planner_question",
            params: [
                "question": "Which cache policy?",
                "task_id": "task-42"
            ]
        )

        guard let dict = result as? [String: Any] else {
            return XCTFail("expected dict result, got \(String(describing: result))")
        }
        XCTAssertEqual(dict["answer"] as? String, "use LRU")
        XCTAssertNotNil(dict["answered_at"] as? String)
        XCTAssertEqual(del.lastQuestion, "Which cache policy?")
        XCTAssertEqual(del.lastType, "planner:task-42")
    }

    func testRequestPlannerQuestionWithEmptyTaskIDUsesPlannerType() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = RecordingPlannerQuestionDelegate(answer: "yes")
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        _ = try await server.dispatchHostCall(
            capability: "agent",
            operation: "request_planner_question",
            params: ["question": "Confirm?"]
        )
        XCTAssertEqual(del.lastType, "planner")
    }

    /// The pipeline asks before the first file change only where this says a
    /// person can answer, so a host without one must not be able to claim it.
    func testThePipelineLearnsWhetherAPersonCanAnswer() async throws {
        let projectRoot = makeProjectRoot()
        let delegates: [(AgentDelegate, Bool)] = [
            (RecordingPlannerQuestionDelegate(answer: "yes"), true), (MinimalAgentDelegate(), false)
        ]
        for (delegate, canAnswer) in delegates {
            let context = AgentContext(projectRoot: projectRoot, task: "test")
            let callbacks = HostCallbackRegistry()
            callbacks.register("host.runtime.pipeline_input") { _ in
                .dict(["question_ui_available": .bool(!canAnswer)])
            }
            context.hostCallbacks = callbacks
            let server = HarnHostServer(
                context: context,
                environment: MinimalAgentEnvironment(projectRoot: projectRoot),
                delegate: delegate,
                pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
            )
            let delivered = try await server.handleHostInvoke(
                capability: "runtime", op: "pipeline_input", params: .object([:])
            )
            XCTAssertEqual(delivered.objectValue?["question_ui_available"]?.boolValue, canAnswer)
        }
    }

    /// `emit_plan` is the unified-loop plan-mode terminal tool (#411).
    /// The host capability dispatch should hand the structured plan +
    /// canonical raw text to the delegate's `agentDidEmitPlan(...)` and
    /// echo the delegate's accept/reject decision back to the model.
    func testEmitPlanCapabilityRoutesStructuredPayloadThroughDelegate() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let delegate = RecordingEmitPlanDelegate(accepted: true)
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        let server = HarnHostServer(
            context: ctx,
            environment: env,
            delegate: delegate,
            pipelineBridge: bridge
        )

        let plan: [String: Any] = [
            "mode": "fast_execute",
            "direction": "Add per-IP rate limit to /admin/stats",
            "targets": ["server/src/admin.ts"],
            "tasks": ["Add rateLimit middleware to /admin/stats route"],
            "verification": ["npm test"],
            "ready": true
        ]
        let result = try await server.dispatchHostCall(
            capability: "agent",
            operation: "emit_plan",
            params: ["plan": plan]
        )

        guard let dict = result as? [String: Any] else {
            return XCTFail("expected dict result, got \(String(describing: result))")
        }
        XCTAssertEqual(dict["accepted"] as? Bool, true)
        XCTAssertNotNil(dict["message"] as? String)
        XCTAssertEqual(delegate.lastPlan?["direction"] as? String, "Add per-IP rate limit to /admin/stats")
        XCTAssertEqual(delegate.lastPlan?["mode"] as? String, "fast_execute")
        // The canonical JSON encoding is sorted by key so a downstream
        // host can replay the plan through any first_order_plan parser.
        XCTAssertTrue(delegate.lastRawText?.contains("\"direction\":\"Add per-IP rate limit") ?? false)
    }

    /// When the model passes `plan` as a JSON-stringified object (the
    /// `string` schema variant), the dispatcher decodes it before
    /// surfacing it to the delegate so the host UI sees a structured
    /// dict, not a raw blob.
    func testEmitPlanCapabilityDecodesJSONStringArgument() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let delegate = RecordingEmitPlanDelegate(accepted: true)
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        let server = HarnHostServer(
            context: ctx,
            environment: env,
            delegate: delegate,
            pipelineBridge: bridge
        )

        let raw = "{\"mode\":\"plan_then_execute\",\"direction\":\"Refactor cache layer\",\"ready\":false}"
        _ = try await server.dispatchHostCall(
            capability: "agent",
            operation: "emit_plan",
            params: ["plan": raw]
        )

        XCTAssertEqual(delegate.lastPlan?["direction"] as? String, "Refactor cache layer")
        XCTAssertEqual(delegate.lastPlan?["mode"] as? String, "plan_then_execute")
        XCTAssertEqual(delegate.lastPlan?["ready"] as? Bool, false)
        XCTAssertEqual(delegate.lastRawText, raw)
    }

    /// A delegate that rejects the plan should propagate `accepted:
    /// false` so the model knows the plan didn't make it onto the
    /// approval UI and can recover with a plain-text explanation.
    func testEmitPlanCapabilitySurfacesDelegateRejection() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let delegate = RecordingEmitPlanDelegate(accepted: false)
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        let server = HarnHostServer(
            context: ctx,
            environment: env,
            delegate: delegate,
            pipelineBridge: bridge
        )

        let result = try await server.dispatchHostCall(
            capability: "agent",
            operation: "emit_plan",
            params: ["plan": ["direction": "x"]]
        )

        guard let dict = result as? [String: Any] else {
            return XCTFail("expected dict result")
        }
        XCTAssertEqual(dict["accepted"] as? Bool, false)
    }

    func testRequestPlannerQuestionDeclineReturnsEmptyDict() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = RecordingPlannerQuestionDelegate(answer: nil)
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let result = try await server.dispatchHostCall(
            capability: "agent",
            operation: "request_planner_question",
            params: ["question": "Decline?", "task_id": "t"]
        )

        guard let dict = result as? [String: Any] else {
            return XCTFail("expected dict result, got \(String(describing: result))")
        }
        XCTAssertNil(dict["answer"])
        XCTAssertNil(dict["answered_at"])
    }

}

// MARK: - Dashboard host capability tests

extension HarnHostServerUnifiedDispatchTests {

    func testDashboardCreateTaskAndAttachWidgetPersistThroughHostCapability() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let created = try await server.dispatchHostCall(
            capability: "dashboard",
            operation: "create_task",
            params: [
                "card_id": "task-card",
                "title": "Review Home capability",
                "summary": "Created through Harn host dispatch.",
                "priority": "high",
                "issue_url": "https://github.com/example-org/example-repo/issues/646",
                "actor_id": "agent-1",
                "actor_display_name": "Agent One"
            ]
        )

        guard let createdDict = created as? [String: Any] else {
            return XCTFail("expected dashboard create result")
        }
        XCTAssertEqual(createdDict["ok"] as? Bool, true)
        XCTAssertEqual(createdDict["card_id"] as? String, "task-card")

        let opened = try await server.dispatchHostCall(
            capability: "dashboard",
            operation: "open_canvas",
            params: [
                "card_id": "task-card",
                "canvas_document_id": "canvas-646"
            ]
        )

        guard let openedDict = opened as? [String: Any] else {
            return XCTFail("expected dashboard open canvas result")
        }
        XCTAssertEqual(openedDict["ok"] as? Bool, true)
        XCTAssertEqual(openedDict["canvas_document_id"] as? String, "canvas-646")
        XCTAssertEqual(openedDict["open_requested"] as? Bool, true)

        let attached = try await server.dispatchHostCall(
            capability: "dashboard",
            operation: "attach_widget",
            params: [
                "card_id": "task-card",
                "widget_id": "triage_widget",
                "title": "Triage Widget",
                "manifest": [
                    "schema": "burin.widget",
                    "entry": "widget.harn",
                    "permissions": ["read_dashboard"]
                ]
            ]
        )

        guard let attachedDict = attached as? [String: Any] else {
            return XCTFail("expected dashboard attach result")
        }
        XCTAssertEqual(attachedDict["ok"] as? Bool, true)
        XCTAssertEqual(attachedDict["manifest_path"] as? String, "widgets/triage_widget/manifest.json")

        let store = try DashboardStore(projectRoot: projectRoot)
        let loaded = store.load().document
        XCTAssertEqual(loaded?.sections.map(\.id), DashboardDefaults.sections.map(\.id))
        let card = taskCard(in: loaded, id: "task-card")
        XCTAssertEqual(taskDetails(card)?.title, "Review Home capability")
        XCTAssertEqual(taskDetails(card)?.priority, .high)
        XCTAssertEqual(taskDetails(card)?.canvasID, "canvas-646")
        XCTAssertEqual(taskDetails(card)?.githubRefs.first?.url, "https://github.com/example-org/example-repo/issues/646")
        XCTAssertEqual(card?.widgetRefs.count, 1)
        XCTAssertEqual(card?.widgetRefs.first?.id, "triage_widget")
        XCTAssertEqual(card?.widgetRefs.first?.manifestPath, "widgets/triage_widget/manifest.json")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: try store.widgetManifestURL(widgetID: "triage_widget").path
        ))

        let eventLog = try String(contentsOf: store.eventLogURL, encoding: .utf8)
        XCTAssertEqual(eventLog.split(separator: "\n").count, 4)
        XCTAssertTrue(eventLog.contains(#""id":"agent-1""#))
        XCTAssertTrue(eventLog.contains(#""display_name":"Agent One""#))
    }

    func testDashboardPatchStateRequiresApprovalForDestructivePayloads() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        _ = try await server.dispatchHostCall(
            capability: "dashboard",
            operation: "create_task",
            params: [
                "card_id": "task-card",
                "title": "Review Home capability"
            ]
        )

        let denied = try await server.dispatchHostCall(
            capability: "dashboard",
            operation: "patch_state",
            params: [
                "payload": [
                    "kind": "remove_card",
                    "section_id": DashboardDefaults.tasksSectionID,
                    "card_id": "task-card"
                ]
            ]
        )
        XCTAssertEqual((denied as? [String: Any])?["ok"] as? Bool, false)
        XCTAssertNotNil(taskCard(in: try DashboardStore(projectRoot: projectRoot).load().document, id: "task-card"))

        let approved = try await server.dispatchHostCall(
            capability: "dashboard",
            operation: "patch_state",
            params: [
                "destructive_approved": true,
                "payload": [
                    "kind": "remove_card",
                    "section_id": DashboardDefaults.tasksSectionID,
                    "card_id": "task-card"
                ]
            ]
        )
        XCTAssertEqual((approved as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertNil(taskCard(in: try DashboardStore(projectRoot: projectRoot).load().document, id: "task-card"))
    }

    func testDashboardWriteBulletinCreatesPendingReviewCard() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let result = try await server.dispatchHostCall(
            capability: "dashboard",
            operation: "write_bulletin",
            params: [
                "card_id": "bulletin-card",
                "bullet": "Prefer local models for evaluation passes.",
                "scope": "project",
                "confidence": "high",
                "review_after": "2026-05-01",
                "expires_at": "2026-06-01",
                "provenance_summary": "Proposed from test transcript",
                "evidence": [[
                    "id": "transcript-1",
                    "kind": "transcript",
                    "label": "Transcript excerpt",
                    "excerpt": "User asked to prefer local models."
                ]]
            ]
        )

        XCTAssertEqual((result as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertNil((result as? [String: Any])?["memory_record_id"], "a proposal writes no memory")
        let card = bulletinCard(in: try DashboardStore(projectRoot: projectRoot).load().document, id: "bulletin-card")
        guard case .bulletin(let bulletin) = card?.content else {
            return XCTFail("expected bulletin card")
        }
        XCTAssertEqual(bulletin.bullet, "Prefer local models for evaluation passes.")
        XCTAssertEqual(bulletin.state, .pendingReview)
        XCTAssertNil(bulletin.memoryRecordID)
        XCTAssertEqual(bulletin.scope, .project)
        XCTAssertEqual(bulletin.confidence, .high)
        XCTAssertEqual(bulletin.evidence.first?.label, "Transcript excerpt")
        XCTAssertEqual(bulletin.reviewAfter, dateOnly("2026-05-01"))
        XCTAssertEqual(bulletin.expiresAt, dateOnly("2026-06-01"))
    }

    // MARK: - Private helpers

    fileprivate func makeProjectRoot() -> String {
        let projectRoot = NSTemporaryDirectory() + "harn-unified-dispatch-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        return projectRoot
    }

    fileprivate func dateOnly(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: raw)
    }

    fileprivate func taskCard(in document: DashboardDocument?, id: String) -> DashboardCard? {
        document?
            .sections
            .flatMap(\.cards)
            .first { $0.id == id }
    }

    fileprivate func bulletinCard(in document: DashboardDocument?, id: String) -> DashboardCard? {
        document?
            .sections
            .first { $0.id == DashboardDefaults.bulletinsSectionID }?
            .cards
            .first { $0.id == id }
    }

    fileprivate func taskDetails(_ card: DashboardCard?) -> TaskCard? {
        guard case .task(let task) = card?.content else { return nil }
        return task
    }
}

// MARK: - Session, project and librarian tests

extension HarnHostServerUnifiedDispatchTests {

    func testSessionLoadSkillRendersKnownSkill() async throws {
        // Spawns a live harn child over stdio; gated to the non-required
        // integration lane so an environmental subprocess crash can't SIGBUS
        // the whole required `swift test` run.
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("load-skill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        let ctx = AgentContext(projectRoot: projectRoot.path, task: "test")
        let registry = HostCallbackRegistry()
        registry.register("host.project.skills") { _ in
            .list([
                .dict([
                    "name": .string("explore-only"),
                    "description": .string("Explore without editing"),
                    "body": .string("Inspect the codebase and summarize findings."),
                    "disable_model_invocation": .bool(false),
                    "allowed_tools": .list([.string("look")]),
                    "skill_dir": .string(projectRoot.path)
                ])
            ])
        }
        ctx.hostCallbacks = registry

        let env = MinimalAgentEnvironment(projectRoot: projectRoot.path)
        let del = MinimalAgentDelegate()
        let pipelineBridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(
            context: ctx,
            environment: env,
            delegate: del,
            pipelineBridge: pipelineBridge
        )

        guard let result = try await server.dispatchHostCall(
            capability: "session",
            operation: "load_skill",
            params: ["name": "explore-only"]
        ) as? [String: Any] else {
            return XCTFail("expected skill payload")
        }

        XCTAssertEqual(result["name"] as? String, "explore-only")
        XCTAssertEqual(result["body"] as? String, "Inspect the codebase and summarize findings.")
    }

    func testProjectSymbolRankUsesScanResultRelevance() async throws {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        env.scanResult = ScanResult(
            project: ProjectMetadata(name: "Demo"),
            folders: [],
            files: [],
            symbols: [
                SymbolRecord(
                    id: "1",
                    name: "PaymentValidator",
                    kind: .structDecl,
                    filePath: "Sources/Billing/PaymentValidator.swift",
                    line: 12,
                    signature: "struct PaymentValidator",
                    referenceCount: 3,
                    importanceScore: 8
                ),
                SymbolRecord(
                    id: "2",
                    name: "SearchIndexer",
                    kind: .classDecl,
                    filePath: "Sources/Search/SearchIndexer.swift",
                    line: 4,
                    signature: "final class SearchIndexer",
                    referenceCount: 1,
                    importanceScore: 2
                ),
                SymbolRecord(
                    id: "3",
                    name: "PaymentValidatorTests",
                    kind: .classDecl,
                    filePath: "Tests/Billing/PaymentValidatorTests.swift",
                    line: 5,
                    signature: "final class PaymentValidatorTests",
                    referenceCount: 0,
                    importanceScore: 10
                )
            ],
            dependencies: [],
            repoMap: ""
        )
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "payment validation")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let result = try await server.dispatchHostCall(
            capability: "project",
            operation: "symbol_rank",
            params: [
                "task": "payment validation",
                "max_results": 2
            ]
        )

        guard let symbols = result as? [[String: Any]] else {
            return XCTFail("expected ranked symbol array, got \(String(describing: result))")
        }
        XCTAssertEqual(symbols.count, 2)
        XCTAssertEqual(symbols.first?["name"] as? String, "PaymentValidator")
        XCTAssertEqual(symbols.first?["file_path"] as? String, "Sources/Billing/PaymentValidator.swift")
        XCTAssertGreaterThan(symbols.first?["score"] as? Double ?? 0, 0)
        XCTAssertEqual(symbols.first?["matched_keywords"] as? [String], ["payment"])
    }

    func testRetiredAgentContextOperationsAreUnavailable() async throws {
        let server = makeServer()

        for operation in [
            "memories.load_context",
            "memories.harvest_auto",
            "memories.list",
            "memories.set_status",
            "hypotheses.load_context",
            "hypotheses.list",
            "hypotheses.set_status",
            "prompt_librarian.context",
            "prompt_librarian.tenant_id",
            "prompt_librarian.library_path",
            "prompt_librarian.harvested_conversations",
            "prompt_librarian.replace_pending",
            "prompt_librarian.list_pending",
            "prompt_librarian.accept",
            "prompt_librarian.reject",
            "prompt_librarian.set_opted_out",
            "prompt_librarian.record_override",
            "prompt_librarian.evict_below_floor",
            "prompt_librarian.stats",
            "prompt_librarian.export_jsonl",
            "prompt_librarian.wipe",
            "user_profile.append_bullet"
        ] {
            do {
                _ = try await server.dispatchHostCall(
                    capability: "agent",
                    operation: operation,
                    params: [:]
                )
                XCTFail("expected \(operation) to be unavailable")
            } catch let error as HarnVMError {
                guard case .hostCapabilityUnavailable(let name) = error else {
                    return XCTFail("expected hostCapabilityUnavailable for \(operation), got \(error)")
                }
                XCTAssertEqual(name, "agent.\(operation)")
            }
        }
    }

}

/// Delegate that records the planner-question prompts it receives and returns
/// a fixed answer (or nil). Used to pin the `agent.request_planner_question`
/// capability dispatch end-to-end without spinning up a real UI.
private final class RecordingPlannerQuestionDelegate: AgentDelegate {
    private struct State {
        var lastQuestion: String?
        var lastType: String?
    }
    private let answer: String?
    private let state = MutexBox(initialState: State())

    var lastQuestion: String? { state.withLock { $0.lastQuestion } }
    var lastType: String? { state.withLock { $0.lastType } }

    init(answer: String?) {
        self.answer = answer
    }

    func agentDidAskQuestion(_ question: AgentQuestionRequest) async -> String? {
        state.withLock {
            $0.lastQuestion = question.question
            $0.lastType = question.type
        }
        return answer
    }

    func agentCanAskQuestion() async -> Bool { true }
}

/// Delegate that records the structured plan it receives via the
/// `agent.emit_plan` capability and returns a fixed accept/reject
/// decision. Pins the dispatch contract for #411 end-to-end without
/// spinning up the IDE plan-approval card or the TUI's plan chip.
private final class RecordingEmitPlanDelegate: AgentDelegate {
    private struct State {
        var lastPlan: [String: Any]?
        var lastRawText: String?
    }
    private let accepted: Bool
    private let state = MutexBox(initialState: State())

    var lastPlan: [String: Any]? { state.withLock { $0.lastPlan } }
    var lastRawText: String? { state.withLock { $0.lastRawText } }

    init(accepted: Bool) {
        self.accepted = accepted
    }

    func agentDidEmitPlan(plan: [String: Any], rawText: String) async -> Bool {
        state.withLock {
            $0.lastPlan = plan
            $0.lastRawText = rawText
        }
        return accepted
    }
}
