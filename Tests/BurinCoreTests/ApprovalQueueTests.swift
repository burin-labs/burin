import XCTest

@testable import BurinCore

final class ApprovalQueueTests: XCTestCase {
    func testEnqueueOrdersByCreatedAtAndBulkResolveRemovesSelectedIDs() async {
        let queue = ApprovalQueue()
        for index in 0..<10 {
            let id = "request-\(index)"
            let request = PermissionApprovalRequest(toolName: "tool-\(index)", rawArguments: [:])
            await queue.enqueue(
                request,
                id: id,
                createdAt: Date(timeIntervalSince1970: TimeInterval(index))
            )
        }
        let initial = await queue.snapshot().map(\.id)
        XCTAssertEqual(initial, (0..<10).map { "request-\($0)" })

        await queue.bulkResolve(
            ids: ["request-3", "request-7"],
            decision: AgentToolApprovalDecision(approved: true)
        )
        let after = await queue.snapshot().map(\.id)
        XCTAssertEqual(after, [0, 1, 2, 4, 5, 6, 8, 9].map { "request-\($0)" })
    }

    func testRequestReturnsDecisionAfterResolve() async throws {
        let queue = ApprovalQueue()
        let request = PermissionApprovalRequest(toolName: "edit", rawArguments: [:])
        async let decisionTask = queue.request(request)

        let pending = try await pollPending(queue: queue, until: { $0.count == 1 })

        let id = try XCTUnwrap(pending.first?.id)
        await queue.resolve(
            id: id,
            decision: AgentToolApprovalDecision(approved: true, reason: "ok")
        )
        let decision = await decisionTask
        XCTAssertTrue(decision.approved)
        XCTAssertEqual(decision.reason, "ok")
    }

    func testSessionScopeCachesSubsequentEnqueueOfSameTool() async throws {
        let queue = try sessionQueue()
        let request = PermissionApprovalRequest(toolName: "edit", rawArguments: [:])
        let id = await queue.enqueue(request, id: "first")
        await queue.resolve(
            id: id,
            decision: AgentToolApprovalDecision(approved: true),
            scope: .session
        )

        // Next enqueue for the same tool resolves inline without ever
        // entering the pending list.
        let next = await queue.enqueue(request, id: "second")
        let pendingDuringResolve = await queue.snapshot().map(\.id)
        XCTAssertFalse(pendingDuringResolve.contains("second"))
        let decision = await queue.decision(for: next)
        XCTAssertTrue(decision.approved)
        XCTAssertEqual(decision.reason, "User approved this exact invocation.")
    }

    func testSessionScopeIsKeyedByRequestIdentityNotJustToolName() async throws {
        let queue = try sessionQueue()
        let allowLs = PermissionApprovalRequest(
            toolName: "run",
            rawArguments: ["command": .string("ls")]
        )
        let first = await queue.enqueue(allowLs, id: "ls-1")
        await queue.resolve(
            id: first,
            decision: AgentToolApprovalDecision(approved: true),
            scope: .session
        )

        // A *different* command for the same tool must NOT inherit the grant —
        // a session "allow this run" must not silently auto-approve every run.
        let rm = PermissionApprovalRequest(
            toolName: "run",
            rawArguments: ["command": .string("rm -rf /")]
        )
        await queue.enqueue(rm, id: "rm-1")
        let pendingIDs = await queue.snapshot().map(\.id)
        XCTAssertTrue(
            pendingIDs.contains("rm-1"),
            "a distinct command must surface for its own decision"
        )

        // The same command resolves inline from the session cache.
        let lsAgain = await queue.enqueue(allowLs, id: "ls-2")
        let pendingAfter = await queue.snapshot().map(\.id)
        XCTAssertFalse(pendingAfter.contains("ls-2"))
        let decision = await queue.decision(for: lsAgain)
        XCTAssertTrue(decision.approved)
    }

    func testClearSessionCacheDropsCachedDecisions() async throws {
        let queue = try sessionQueue()
        let request = PermissionApprovalRequest(
            toolName: "run",
            rawArguments: ["command": .string("ls")]
        )
        let id = await queue.enqueue(request, id: "first")
        await queue.resolve(
            id: id,
            decision: AgentToolApprovalDecision(approved: true),
            scope: .session
        )
        await queue.clearSessionCache()

        // After clearing (e.g. a new conversation), the same request must
        // surface again rather than resolve from a stale cross-conversation
        // session grant.
        await queue.enqueue(request, id: "second")
        let pendingIDs = await queue.snapshot().map(\.id)
        XCTAssertTrue(pendingIDs.contains("second"))
    }

    func testSessionGrantDoesNotIgnoreAdditionalArguments() async throws {
        let queue = try sessionQueue()
        let request = PermissionApprovalRequest(
            toolName: "run", rawArguments: ["command": .string("git status"), "cwd": .string("src")]
        )
        let first = await queue.enqueue(request, id: "first")
        await queue.resolve(id: first, decision: AgentToolApprovalDecision(approved: true), scope: .session)
        let identical = await queue.sessionCachedAction(for: request)
        XCTAssertEqual(identical, .allow, "the positive control must reach session memory")

        let changed = PermissionApprovalRequest(
            toolName: "run", rawArguments: ["command": .string("git status"), "cwd": .string("other")]
        )
        await queue.enqueue(changed, id: "changed")
        let pending = await queue.snapshot().map(\.id)
        XCTAssertTrue(pending.contains("changed"), "the complete invocation must constrain the grant")
    }

    func testClearAllResolvesPendingWithDeniedDecision() async {
        let queue = ApprovalQueue()
        let request1 = PermissionApprovalRequest(toolName: "edit", rawArguments: [:])
        let request2 = PermissionApprovalRequest(toolName: "run", rawArguments: [:])
        async let decision1 = queue.request(request1)
        async let decision2 = queue.request(request2)
        _ = try? await pollPending(queue: queue, until: { $0.count == 2 })

        await queue.clearAll(reason: "Cancelled by user")
        let snapshot = await queue.snapshot()
        XCTAssertTrue(snapshot.isEmpty)
        let outcomes = await [decision1, decision2]
        for outcome in outcomes {
            XCTAssertFalse(outcome.approved)
            XCTAssertEqual(outcome.reason, "Cancelled by user")
        }
    }

    func testAlwaysWorkspaceScopePersistsRule() async throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let queue = ApprovalQueue(policyStore: store)
        let request = PermissionApprovalRequest(
            toolName: "web_fetch",
            rawArguments: ["url": .string("https://example.com")]
        )
        let id = await queue.enqueue(request, id: "deny-future")
        await queue.resolve(
            id: id,
            decision: AgentToolApprovalDecision(approved: false, reason: "no remote calls"),
            scope: .alwaysWorkspace
        )

        // The next enqueue with the same surface area should resolve via
        // policy memory rather than re-prompting.
        let future = PermissionApprovalRequest(
            toolName: "web_fetch",
            rawArguments: ["url": .string("https://example.com")]
        )
        let storedDecision = store.decision(for: future)
        XCTAssertEqual(storedDecision?.approved, false)
    }

    func testSubscribeYieldsCurrentSnapshotImmediatelyThenChanges() async {
        let queue = ApprovalQueue()
        let stream = await queue.subscribe()
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next() ?? []
        XCTAssertTrue(initial.isEmpty)

        let request = PermissionApprovalRequest(toolName: "edit", rawArguments: [:])
        await queue.enqueue(request, id: "alpha")
        let afterEnqueue = await iterator.next() ?? []
        XCTAssertEqual(afterEnqueue.map(\.id), ["alpha"])

        await queue.resolve(id: "alpha", decision: AgentToolApprovalDecision(approved: true))
        let afterResolve = await iterator.next() ?? []
        XCTAssertTrue(afterResolve.isEmpty)
    }

    // MARK: - Helpers

    /// Only the person answers such a question, each time: neither the yes kept
    /// for the session nor a scope chosen on a shared card stands in.
    func testAQuestionForThePersonIsNeverAnsweredFromMemory() async throws {
        func request(_ metadata: [String: ACPValue]) -> PermissionApprovalRequest {
            PermissionApprovalRequest(
                toolName: "notes__post", rawArguments: ["text": .string("made up")],
                policyDecision: ["required_approval": .object(["metadata": .object(metadata)])]
            )
        }
        let yes = AgentToolApprovalDecision(approved: true)
        for metadata: [String: ACPValue] in [
            ["authority": .string("mode"), "mode": .string("ask")], ["authority": .string("made_up_later")]
        ] {
            let queue = try sessionQueue()
            await queue.resolve(id: await queue.enqueue(request([:])), decision: yes, scope: .session)
            let ordinary = await queue.sessionCachedAction(for: request([:]))
            XCTAssertEqual(ordinary, .allow)
            for _ in 0..<2 {
                let id = await queue.enqueue(request(metadata))
                let waiting = await queue.snapshot().map(\.id)
                XCTAssertEqual(waiting, [id], "\(metadata)")
                await queue.resolve(id: id, decision: yes, scope: .session)
            }
            let back = await queue.sessionCachedAction(for: request([:]))
            XCTAssertEqual(back, .allow, "an ordinary call still uses what was remembered")
        }
    }

    private func sessionQueue() throws -> ApprovalQueue {
        let fixture = try makeTempFixture()
        return ApprovalQueue(policyStore: PermissionPolicyStore(
            projectRoot: fixture.projectRoot, userPolicyPath: fixture.userPolicyPath, workspaceTrust: .trusted
        ))
    }

    private func pollPending(
        queue: ApprovalQueue,
        until predicate: @escaping ([ApprovalQueue.PendingApproval]) -> Bool,
        attempts: Int = 100
    ) async throws -> [ApprovalQueue.PendingApproval] {
        var lastSnapshot: [ApprovalQueue.PendingApproval] = []
        for _ in 0..<attempts {
            let snapshot = await queue.snapshot()
            if predicate(snapshot) { return snapshot }
            lastSnapshot = snapshot
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Pending queue never reached expected state")
        return lastSnapshot
    }

    private func makeTempFixture() throws -> (projectRoot: String, userPolicyPath: String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-approval-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("workspace"), withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return (
            projectRoot: url.appendingPathComponent("workspace", isDirectory: true).path,
            userPolicyPath: url.appendingPathComponent("home/.burin/permission-policy.json").path
        )
    }
}
