import XCTest
@testable import BurinCore

/// Verifies session/update events on a HarnHostServer with `harnSessionId`
/// set flow through to the registered session's transcript snapshot.
/// Covers the wiring that powers the Sessions pane's live conversation view
/// for debug launches, notebook cells, and agent-loop runs.
final class HarnHostServerTranscriptTests: XCTestCase {

    private func makeServer(
        sessionId: UUID,
        delegate: any AgentDelegate = MinimalAgentDelegate(),
        transcriptStore: TranscriptStore? = nil
    ) -> HarnHostServer {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: delegate, pipelineBridge: bridge)
        server.harnSessionId = sessionId
        server.transcriptStore = transcriptStore
        return server
    }

    private func registerSession() async -> UUID {
        let entry = HarnSessionEntry(
            kind: .debugLaunch,
            label: "test",
            projectRoot: makeProjectRoot()
        )
        await HarnSessionRegistryAccess.register(entry)
        addTeardownBlock {
            await HarnSessionRegistryAccess.remove(id: entry.id)
        }
        return entry.id
    }

    private func transcriptSnapshotAfterAsyncDrain(sessionId: UUID) async -> [[String: String]] {
        await Task.yield()
        return await HarnSessionRegistryAccess.entry(id: sessionId)?.transcriptSnapshot ?? []
    }

    func testAssistantChunksAccumulateAsSingleEntry() async {
        let sessionId = await registerSession()
        let store = TranscriptStore()
        let server = makeServer(sessionId: sessionId, transcriptStore: store)

        // Two chunks within the same turn should flush as one assistant entry
        // when a non-chunk event arrives.
        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["text": .string("Hello, ")])
        ]))
        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["text": .string("world!")])
        ]))
        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("t1"),
            "title": .string("read"),
            "status": .string("completed")
        ]))

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.count, 2, "expected assistant + tool entries")
        XCTAssertEqual(transcript[0]["role"], "assistant")
        XCTAssertEqual(transcript[0]["content"], "Hello, world!")
        XCTAssertEqual(transcript[1]["role"], "tool")
        XCTAssertTrue(transcript[1]["content"]?.contains("read") ?? false)
        XCTAssertTrue(transcript[1]["content"]?.contains("completed") ?? false)
        guard case .assistantText(let assistant) = store.entries.first else {
            return XCTFail("canonical transcript store must receive the assistant reply")
        }
        XCTAssertEqual(assistant.text, "Hello, world!")
        XCTAssertFalse(assistant.isStreaming)
    }

    func testAssistantChunkAcceptsStringContentShape() async {
        let sessionId = await registerSession()
        let server = makeServer(sessionId: sessionId)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .string("plain string content")
        ]))
        server.flushPendingAssistantTranscript()

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.count, 1)
        XCTAssertEqual(transcript[0]["role"], "assistant")
        XCTAssertEqual(transcript[0]["content"], "plain string content")
    }

    func testAssistantChunkAcceptsNestedTopLevelTextShape() async {
        let sessionId = await registerSession()
        let server = makeServer(sessionId: sessionId)

        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("s1"),
            "update": .object([
                "sessionUpdate": .string("agent_message_chunk"),
                "text": .string("nested text")
            ])
        ]))
        server.flushPendingAssistantTranscript()

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.count, 1)
        XCTAssertEqual(transcript[0]["role"], "assistant")
        XCTAssertEqual(transcript[0]["content"], "nested text")
    }

    func testAssistantChunkPrefersHarnVisibleDeltaFromContentMetadata() async {
        let sessionId = await registerSession()
        let server = makeServer(sessionId: sessionId)

        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("s1"),
            "update": .object([
                "sessionUpdate": .string("agent_message_chunk"),
                "content": .object([
                    "type": .string("text"),
                    "text": .string("<internal>hidden</internal>visible"),
                    "_meta": .object([
                        "harn": .object([
                            "visible_delta": .string("visible")
                        ])
                    ])
                ])
            ])
        ]))
        server.flushPendingAssistantTranscript()

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.count, 1)
        XCTAssertEqual(transcript[0]["role"], "assistant")
        XCTAssertEqual(transcript[0]["content"], "visible")
    }

    func testRuntimeEmitResponseRecordsAssistantTranscript() async throws {
        let sessionId = await registerSession()
        let server = makeServer(sessionId: sessionId)

        _ = try await server.handleRequest(ACPRequest(id: 1, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("runtime.emit_response"),
                .object(["text": .string("visible answer")])
            ])
        ])))
        server.flushPendingAssistantTranscript()

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.count, 1)
        XCTAssertEqual(transcript[0]["role"], "assistant")
        XCTAssertEqual(transcript[0]["content"], "visible answer")
    }

    func testFinalFlushRecordsTrailingAssistantText() async {
        let sessionId = await registerSession()
        let server = makeServer(sessionId: sessionId)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["text": .string("final turn")])
        ]))
        // No terminating event — owner must flush at session end.
        server.flushPendingAssistantTranscript()

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.count, 1)
        XCTAssertEqual(transcript[0]["role"], "assistant")
        XCTAssertEqual(transcript[0]["content"], "final turn")
    }

    func testHandoffUpdateRecordsDelegateStoreAndSessionTranscript() async {
        let sessionId = await registerSession()
        let delegate = CapturingHandoffDelegate()
        let store = TranscriptStore()
        let server = makeServer(sessionId: sessionId, delegate: delegate, transcriptStore: store)

        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("s1"),
            "_meta": .object([
                "request": .string("outer metadata")
            ]),
            "update": .object([
                "sessionUpdate": .string("handoff"),
                "_meta": .object([
                    "harn": .object([
                        "handoffId": .string("handoff-host"),
                        "artifactId": .string("artifact-host"),
                        "handoff": .object([
                            "_type": .string("handoff_artifact"),
                            "source_persona": .string("planner"),
                            "target_persona_or_human": .object([
                                "kind": .string("human"),
                                "label": .string("Reviewer")
                            ]),
                            "task": .string("Review parser changes"),
                            "reason": .string("Blocked on product judgement")
                        ])
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(delegate.handoffEvents.map(\.handoff.id), ["handoff-host"])
        guard case .handoffEvent(let stored)? = store.entries.first else {
            XCTFail("expected stored handoff event")
            return
        }
        XCTAssertEqual(stored.artifactID, "artifact-host")

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.last?["role"], "handoff")
        XCTAssertTrue(transcript.last?["content"]?.contains("Review parser changes") ?? false)
    }

    func testArtifactUpdateRecordsDelegateStoreAndSessionTranscript() async {
        let sessionId = await registerSession()
        let delegate = CapturingArtifactDelegate()
        let store = TranscriptStore()
        let server = makeServer(sessionId: sessionId, delegate: delegate, transcriptStore: store)

        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("s1"),
            "update": .object([
                "sessionUpdate": .string("artifact"),
                "_meta": .object([
                    "harn": .object([
                        "artifactId": .string("chart-1"),
                        "kind": .string("mermaid"),
                        "title": .string("Build graph"),
                        "mimeType": .string("text/vnd.mermaid"),
                        "spec": .object(["code": .string("graph TD; A-->B")]),
                        "fallback": .string("A -> B"),
                        "sizeBytes": .int(17),
                        "provenance": .object(["tool": .string("emit_artifact")]),
                        "metadata": .object([:])
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(delegate.artifacts.map(\.artifactId), ["chart-1"])
        XCTAssertEqual(delegate.artifacts.first?.mermaidCode, "graph TD; A-->B")

        guard case .artifact(let stored)? = store.entries.first else {
            XCTFail("expected stored artifact entry")
            return
        }
        XCTAssertEqual(stored.kind, .mermaid)
        XCTAssertEqual(stored.title, "Build graph")

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.last?["role"], "artifact")
        XCTAssertEqual(transcript.last?["content"], "Build graph")
    }

    func testFileArtifactUpdateRecordsMetadata() async {
        let sessionId = await registerSession()
        let delegate = CapturingArtifactDelegate()
        let store = TranscriptStore()
        let server = makeServer(sessionId: sessionId, delegate: delegate, transcriptStore: store)

        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("s1"),
            "update": .object([
                "sessionUpdate": .string("artifact"),
                "_meta": .object([
                    "harn": .object([
                        "artifactId": .string("report-1"),
                        "kind": .string("file"),
                        "title": .string("Security report"),
                        "mimeType": .string("application/pdf"),
                        "spec": .object([
                            "uri": .string("file:///tmp/security-report.pdf"),
                            "path": .string("/tmp/security-report.pdf"),
                            "name": .string("security-report.pdf"),
                            "mime_type": .string("application/pdf"),
                            "size_bytes": .int(2048),
                            "sha256": .string(
                                "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
                            )
                        ]),
                        "fallback": .string("File artifact: security-report.pdf"),
                        "sizeBytes": .int(2048),
                        "provenance": .object(["tool": .string("emit_artifact")]),
                        "metadata": .object([:])
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(delegate.artifacts.map(\.artifactId), ["report-1"])
        let artifact = delegate.artifacts.first
        XCTAssertEqual(artifact?.kind, .file)
        XCTAssertEqual(artifact?.mimeType, "application/pdf")
        XCTAssertEqual(artifact?.fileURI, "file:///tmp/security-report.pdf")
        XCTAssertEqual(artifact?.filePath, "/tmp/security-report.pdf")
        XCTAssertEqual(artifact?.fileName, "security-report.pdf")
        XCTAssertEqual(artifact?.fileSizeBytes, 2048)
        XCTAssertEqual(
            artifact?.fileSHA256,
            "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        )

        guard case .artifact(let stored)? = store.entries.first else {
            XCTFail("expected stored artifact entry")
            return
        }
        XCTAssertEqual(stored.kind, .file)
        XCTAssertEqual(stored.fileName, "security-report.pdf")

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.last?["role"], "artifact")
        XCTAssertEqual(transcript.last?["content"], "Security report")
    }

    func testCompositionAgentEventsRecordTranscriptStoreAndSessionTranscript() async {
        let sessionId = await registerSession()
        let store = TranscriptStore()
        let server = makeServer(sessionId: sessionId, transcriptStore: store)

        let envelope: [String: ACPValue] = [
            "sessionId": .string("s1"),
            "runId": .string("cmp-1"),
            "language": .string("harn"),
            "snippetHash": .string("sha256:abc"),
            "bindingManifestHash": .string("sha256:def"),
            "requestedSideEffectCeiling": .string("write"),
            "stdout": .null,
            "stderr": .null,
            "artifacts": .array([]),
            "result": .null,
            "failureCategory": .null,
            "error": .null,
            "durationMs": .null,
            "metadata": .null
        ]
        server.handleNotification(method: "_harn/agentEvent", params: .object(envelope.merging([
            "kind": .string("composition_start")
        ]) { $1 }))
        server.handleNotification(method: "_harn/agentEvent", params: .object([
            "kind": .string("composition_child_call"),
            "sessionId": .string("s1"),
            "runId": .string("cmp-1"),
            "toolCallId": .string("tool-1"),
            "toolName": .string("edit"),
            "operationIndex": .int(0),
            "requestedSideEffectLevel": .string("write"),
            "annotations": .object(["kind": .string("edit")]),
            "policyContext": .null,
            "rawInput": .object(["path": .string("Sources/App.swift")])
        ]))
        server.handleNotification(method: "_harn/agentEvent", params: .object([
            "kind": .string("composition_child_result"),
            "sessionId": .string("s1"),
            "runId": .string("cmp-1"),
            "toolCallId": .string("tool-1"),
            "toolName": .string("edit"),
            "operationIndex": .int(0),
            "status": .string("failed"),
            "rawOutput": .null,
            "error": .null,
            "errorCategory": .string("permission_denied"),
            "executor": .object(["kind": .string("host_bridge")]),
            "durationMs": .int(12),
            "executionDurationMs": .null
        ]))
        server.handleNotification(method: "_harn/agentEvent", params: .object(envelope.merging([
            "kind": .string("composition_error"),
            "failureCategory": .string("permission_denied"),
            "error": .string("permission denied"),
            "durationMs": .int(18)
        ]) { $1 }))

        let run = store.compositionRun(for: "cmp-1")
        XCTAssertEqual(run?.status, .failed)
        XCTAssertEqual(run?.snippetHash, "sha256:abc")
        XCTAssertEqual(run?.failureCategory, "permission_denied")
        XCTAssertEqual(run?.children.count, 1)
        XCTAssertEqual(run?.children.first?.toolName, "edit")
        XCTAssertEqual(run?.children.first?.annotationKind, .edit)
        XCTAssertEqual(run?.children.first?.status, "failed")
        XCTAssertEqual(run?.children.first?.executor, .hostBridge)

        let transcript = await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
        XCTAssertEqual(transcript.last?["role"], "composition")
        XCTAssertEqual(transcript.last?["content"], "harn composition (failed)")
    }

    /// A host with no transcript store still sees tool activity. The
    /// previous hole: `tool_call_audit` has no banner, so
    /// `agentDidReceiveHarnAgentEvent` never fired, and `tool_call` never
    /// reached `agentDidStartToolCall` on the VM path (bc#6678).
    func testToolActivityReachesDelegateWithoutTranscriptStore() {
        let sessionId = UUID()
        let delegate = RecordingToolActivityDelegate()
        let server = makeServer(sessionId: sessionId, delegate: delegate)

        XCTAssertNil(server.transcriptStore)

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("tc-liveness"),
            "title": .string("edit"),
            "status": .string("pending")
        ]))
        server.handleNotification(method: "_harn/agentEvent", params: Self.toolCallAuditParams)

        XCTAssertEqual(delegate.startedToolCalls.count, 1)
        XCTAssertEqual(delegate.startedToolCalls.first?.id, "tc-liveness")
        XCTAssertEqual(delegate.startedToolCalls.first?.name, "edit")
        XCTAssertEqual(delegate.agentEvents.count, 1)
        XCTAssertEqual(delegate.agentEvents.first?.kind, .toolCallAudit)
        XCTAssertEqual(delegate.agentEvents.first?.toolCallAudit?.toolCallId, "tc-liveness")
    }

    func testToolCallAuditStillPatchesAttachedTranscriptStore() {
        let sessionId = UUID()
        let store = TranscriptStore()
        let delegate = RecordingToolActivityDelegate()
        let server = makeServer(sessionId: sessionId, delegate: delegate, transcriptStore: store)

        store.apply(.beginToolCall(
            toolCallId: "tc-liveness",
            name: "edit",
            kind: .edit,
            lifecycle: .executing,
            startedAt: Date()
        ))
        server.handleNotification(method: "_harn/agentEvent", params: Self.toolCallAuditParams)

        XCTAssertEqual(store.toolCall(for: "tc-liveness")?.audit?.summary, "write the file")
        XCTAssertEqual(delegate.agentEvents.count, 1)
    }

    private static let toolCallAuditParams = ACPValue.object([
        "kind": .string("tool_call_audit"),
        "sessionId": .string("s1"),
        "toolCallId": .string("tc-liveness"),
        "toolName": .string("edit"),
        "audit": .object([
            "summary": .string("write the file"),
            "kind": .string("edit")
        ])
    ])

    /// A refused call shows Harn's reason, not "tool call failed" (#12386).
    func testRefusedToolCallShowsTheTypedReason() {
        let store = TranscriptStore()
        let server = makeServer(sessionId: UUID(), delegate: RecordingToolActivityDelegate(), transcriptStore: store)
        let reason = "Approval policy denial: Workspace is untrusted; trust this folder before writes, commands, network access, or desktop control."
        for update: [String: ACPValue] in [
            ["sessionUpdate": .string("tool_call"), "toolCallId": .string("tc-refused"),
             "title": .string("run"), "status": .string("pending")],
            ["sessionUpdate": .string("tool_call_update"), "toolCallId": .string("tc-refused"),
             "status": .string("failed"),
             "_meta": .object(["harn": .object([
                 "errorCategory": .string("permission_denied"), "error": .string(reason)
             ])])]
        ] {
            server.handleNotification(method: "session/update", params: .object([
                "sessionId": .string("s1"), "update": .object(update)
            ]))
        }

        let error = store.toolCall(for: "tc-refused")?.error
        XCTAssertEqual(error?.category, .permissionDenied)
        XCTAssertEqual(error?.message, reason)
    }

    func testNoRecordingWhenSessionIdUnset() async {
        // No harnSessionId → no transcript mutation anywhere.
        let sessionId = await registerSession()
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)
        // harnSessionId intentionally nil.

        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["text": .string("should not record")])
        ]))
        server.flushPendingAssistantTranscript()

        let entry = await HarnSessionRegistryAccess.entry(id: sessionId)
        XCTAssertEqual(entry?.transcriptSnapshot.count, 0)
    }

    /// A chat keeps its runtime between replies.
    @MainActor
    func testAHelpersStepsStayOutOfAChat() async throws {
        let transcript = try await transcriptOfARunWithAHelper(keepsRuntimeAlive: true)
        XCTAssertEqual(transcript, ["assistant: from the chat"])
    }

    /// A notebook cell starts a runtime of its own.
    @MainActor
    func testAHelpersStepsStayOutOfANotebookCell() async throws {
        let transcript = try await transcriptOfARunWithAHelper(keepsRuntimeAlive: false)
        XCTAssertEqual(transcript, ["assistant: from the chat"])
    }

    @MainActor
    private func transcriptOfARunWithAHelper(keepsRuntimeAlive: Bool) async throws -> [String] {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-helper-steps-")
        let sessionId = await registerSession()
        let server = makeServer(sessionId: sessionId, transcriptStore: TranscriptStore())
        let turn = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            timeoutSeconds: 30,
            launchArgumentsPrefix: [files.script.path],
            extraEnvironment: ["BURIN_FAKE_HARN_LOG": files.log.path, "BURIN_FAKE_HARN_HELPER_STEPS": "1"]
        ), keepsRuntimeAlive: keepsRuntimeAlive)
        defer { turn.bridge.close() }
        server.attach(to: turn.bridge)
        let receipt = try await turn.run(.init(
            pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path
        ))
        XCTAssertTrue(receipt.completedNaturally)
        server.flushPendingAssistantTranscript()
        return await transcriptSnapshotAfterAsyncDrain(sessionId: sessionId)
            .map { "\($0["role"] ?? ""): \($0["content"] ?? "")" }
    }

    private func makeProjectRoot() -> String {
        let projectRoot = NSTemporaryDirectory() + "harn-transcript-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        return projectRoot
    }
}

private final class RecordingToolActivityDelegate: AgentDelegate {
    private struct StartedToolCall {
        let id: String
        let name: String
    }

    private let started = MutexBox(initialState: [StartedToolCall]())
    private let events = MutexBox(initialState: [HarnAgentEventParams]())

    var startedToolCalls: [(id: String, name: String)] {
        started.withLock { $0.map { (id: $0.id, name: $0.name) } }
    }

    var agentEvents: [HarnAgentEventParams] {
        events.withLock { $0 }
    }

    func agentDidStartToolCall(id: String, name: String, nodeId: UUID) {
        started.withLock { $0.append(StartedToolCall(id: id, name: name)) }
    }

    func agentDidReceiveHarnAgentEvent(_ event: HarnAgentEventParams) -> Bool {
        events.withLock { $0.append(event) }
        return true
    }
}

private final class CapturingHandoffDelegate: AgentDelegate {
    private let state = MutexBox(initialState: [HandoffEventEntry]())

    var handoffEvents: [HandoffEventEntry] { state.withLock { $0 } }

    func agentDidReceiveHandoff(_ event: HandoffEventEntry) {
        state.withLock { $0.append(event) }
    }
}

private final class CapturingArtifactDelegate: AgentDelegate {
    private let state = MutexBox(initialState: [ArtifactEntry]())

    var artifacts: [ArtifactEntry] { state.withLock { $0 } }

    func agentDidEmitArtifact(_ artifact: ArtifactEntry) {
        state.withLock { $0.append(artifact) }
    }
}
