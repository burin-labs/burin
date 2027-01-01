//
//  HarnRPCEncodingTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

// MARK: - JSON-RPC Encoding

final class HarnRPCEncodingTests: XCTestCase {
    override func tearDown() {
        ProviderRegistry.shared.resetToBundledCatalog()
        super.tearDown()
    }

    func testNotificationHasNoId() throws {
        let json = String(data: try JSONEncoder().encode(ACPNotification(method: "session/update")), encoding: .utf8)!
        XCTAssertFalse(json.contains("\"id\""))
    }

    func testIncomingFrameKindDispatchesByJSONRPCShape() {
        XCTAssertEqual(HarnVMBridge.incomingFrameKind(for: Data(
            #"{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{}}"#.utf8
        )), .request)
        XCTAssertEqual(HarnVMBridge.incomingFrameKind(for: Data(
            #"{"jsonrpc":"2.0","method":"session/update","params":{}}"#.utf8
        )), .notification)
        XCTAssertEqual(HarnVMBridge.incomingFrameKind(for: Data(
            #"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#.utf8
        )), .response)
    }

    func testIncomingFrameKindRejectsAmbiguousMethodFrames() {
        XCTAssertEqual(HarnVMBridge.incomingFrameKind(for: Data(
            #"{"jsonrpc":"2.0","id":100,"method":"session/update","result":{"ok":true}}"#.utf8
        )), .invalid("JSON-RPC method frame also included response fields"))
        XCTAssertEqual(HarnVMBridge.incomingFrameKind(for: Data(
            #"{"jsonrpc":"2.0","id":100,"method":"session/update","error":{"code":-1,"message":"bad"}}"#.utf8
        )), .invalid("JSON-RPC method frame also included response fields"))
    }

    func testIncomingFrameKindRejectsInvalidResponses() {
        XCTAssertEqual(HarnVMBridge.incomingFrameKind(for: Data(
            #"{"jsonrpc":"2.0","id":100,"result":null,"error":{"code":-1,"message":"bad"}}"#.utf8
        )), .invalid("JSON-RPC response included both result and error"))
        XCTAssertEqual(HarnVMBridge.incomingFrameKind(for: Data(
            #"{"jsonrpc":"2.0","id":100}"#.utf8
        )), .invalid("unrecognized JSON-RPC frame shape"))
    }

    func testSessionPromptBlocksDefaultToTextPrompt() {
        let blocks = HarnVMBridge.sessionPromptBlocks(task: "Describe the file")

        XCTAssertEqual(blocks, [
            .object([
                "type": .string("text"),
                "text": .string("Describe the file")
            ])
        ])
    }

    func testSessionPromptBlocksPreserveStructuredContent() {
        let blocks = HarnVMBridge.sessionPromptBlocks(
            task: "Describe the image",
            promptContent: [
                .dict([
                    "type": .string("image"),
                    "media_type": .string("image/png"),
                    "base64": .string("aGVsbG8=")
                ]),
                .dict([
                    "type": .string("text"),
                    "text": .string("Describe the image")
                ])
            ]
        )

        XCTAssertEqual(blocks, [
            .object([
                "type": .string("image"),
                "media_type": .string("image/png"),
                "base64": .string("aGVsbG8=")
            ]),
            .object([
                "type": .string("text"),
                "text": .string("Describe the image")
            ])
        ])
    }

    func testStartSendsSessionPromptAsACPContentBlocks() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-prompt-bridge-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        try await vm.start(
            pipelinePath: files.pipeline.path,
            task: "Describe this image",
            projectRoot: files.directory.path,
            promptContent: [
                .dict([
                    "type": .string("image"),
                    "media_type": .string("image/png"),
                    "base64": .string("aGVsbG8=")
                ]),
                .dict([
                    "type": .string("text"),
                    "text": .string("Describe this image")
                ])
            ]
        )

        let request = try XCTUnwrap(readJSONRPCRequest(in: files.log, method: "session/prompt"))
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertNil(params["content"])
        let prompt = try XCTUnwrap(params["prompt"] as? [[String: Any]])
        XCTAssertEqual(prompt.count, 2)
        XCTAssertEqual(prompt[0]["type"] as? String, "image")
        XCTAssertEqual(prompt[0]["media_type"] as? String, "image/png")
        XCTAssertEqual(prompt[0]["base64"] as? String, "aGVsbG8=")
        XCTAssertEqual(prompt[1]["type"] as? String, "text")
        XCTAssertEqual(prompt[1]["text"] as? String, "Describe this image")
        XCTAssertEqual(vm.promptResult?.stopReason, "end_turn")
        XCTAssertEqual(vm.promptResult?._meta?.harn.terminal?.kind, .natural)
        XCTAssertEqual(vm.promptResult?._meta?.harn.terminal?.owner, .agent)
        XCTAssertEqual(vm.promptResult?._meta?.harn.terminal?.reason, "completed")

        vm.cancel()
        _ = await vm.waitForExit()
        XCTAssertFalse(vm.hasActivePipeReaders)
    }

    func testStartProjectsConfiguredSpendingLimitsBeforePrompt() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-spending-limits-")

        let vm = makeHarnTestBridge(
            binaryPath: "/usr/bin/python3",
            config: HarnVMConfig(
                launchArgumentsPrefix: [files.script.path],
                extraEnvironment: ["BURIN_FAKE_HARN_LOG": files.log.path],
                spendingLimits: .init(maxCostUsd: 100, maxTokens: 50_000)
            )
        )
        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let lines = try String(contentsOf: files.log, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { line in
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            }
        let methods = lines.compactMap { $0["method"] as? String }
        let budgetIndex = try XCTUnwrap(methods.firstIndex(of: "session/set_budget"))
        let promptIndex = try XCTUnwrap(methods.firstIndex(of: "session/prompt"))
        XCTAssertLessThan(budgetIndex, promptIndex)
        let notification = lines[budgetIndex]
        XCTAssertNil(notification["id"])
        let params = try XCTUnwrap(notification["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, "fake-session")
        XCTAssertEqual(params["llm_cost_usd"] as? Double, 100)
        XCTAssertEqual(params["llm_tokens"] as? Int, 50_000)

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testSessionNewStatesEveryEnvironmentPolicyByName() throws {
        // Harn v0.10.140 resolves an omitted `environmentPolicy` to `isolated`,
        // so a surface that means "inherit the launching process's
        // environment" must say so. The offline first-run turn regressed on
        // exactly this: its `BURIN_LLM_MOCK_PATH` never reached the pipeline.
        for policy in [HarnSessionEnvironmentPolicy.inherited, .isolated] {
            let params = HarnVMBridge.sessionNewParams(cwd: "/workspace", environmentPolicy: policy, workspaceCheckpoint: false)
            let wire = try XCTUnwrap(params["environmentPolicy"]?.objectValue)
            XCTAssertEqual(wire["kind"]?.stringValue, policy.kind.rawValue)
            XCTAssertEqual(wire["grants"]?.arrayValue?.count, 0)
        }
        let granted = HarnVMBridge.sessionNewParams(
            cwd: "/workspace",
            environmentPolicy: .granting(environmentVariables: ["B", "A"]),
            workspaceCheckpoint: false
        )
        let wire = try XCTUnwrap(granted["environmentPolicy"]?.objectValue)
        XCTAssertEqual(wire["kind"]?.stringValue, "granted")
        XCTAssertEqual(
            wire["grants"]?.arrayValue?.compactMap { $0["name"]?.stringValue },
            ["burin-env:A", "burin-env:B"]
        )
        XCTAssertEqual(
            wire["grants"]?.arrayValue?.compactMap { $0["expose_to"]?.stringValue },
            ["session", "session"]
        )
    }

    func testOnlyAgentTurnsRequestWorkspaceCheckpoints() async throws {
        // A checkpoint walks the whole workspace before the prompt runs, about
        // 5 s on a large project. Each learning-view memory read paid it.
        // It also writes to the folder's Git store, so it waits for trust.
        for (tracks, trusted) in [(false, true), (true, true), (true, false)] {
            let files = try makeFakeHarnFiles(for: self, prefix: "harn-checkpoint-opt-in-")
            WorkspaceTrustStore.shared.setTrustLevel(trusted ? .trusted : .untrusted, forProjectRoot: files.directory.path)
            let vm = makeHarnTestBridge(
                binaryPath: "/usr/bin/python3",
                config: HarnVMConfig(
                    timeoutSeconds: 30,
                    launchArgumentsPrefix: [files.script.path],
                    extraEnvironment: ["BURIN_FAKE_HARN_LOG": files.log.path],
                    tracksWorkspaceCheckpoints: tracks
                )
            )
            try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)
            let request = try XCTUnwrap(readJSONRPCRequest(in: files.log, method: "session/new"))
            let params = try XCTUnwrap(request["params"] as? [String: Any])
            XCTAssertEqual(params["workspaceCheckpoint"] as? Bool, tracks && trusted)
            vm.cancel()
            _ = await vm.waitForExit()
        }
        XCTAssertFalse(HarnVMConfig().tracksWorkspaceCheckpoints, "utility runs must not pay for a checkpoint by default")
    }

    func testStartDeclaresExactGrantedSessionEnvironment() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-environment-policy-")
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: files.directory.path)

        let environment = [
            "BURIN_FAKE_HARN_LOG": files.log.path,
            "FIREWORKS_API_KEY": "harn-secret://operator/fireworks",
            "HARN_LLM_PROVIDER": "fireworks"
        ]
        let vm = makeHarnTestBridge(
            binaryPath: "/usr/bin/python3",
            config: HarnVMConfig(
                timeoutSeconds: 30,
                launchArgumentsPrefix: [files.script.path],
                extraEnvironment: environment,
                sessionEnvironmentPolicy: .granting(environmentVariables: environment.keys)
            )
        )

        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let request = try XCTUnwrap(readJSONRPCRequest(in: files.log, method: "session/new"))
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        let policy = try XCTUnwrap(params["environmentPolicy"] as? [String: Any])
        XCTAssertEqual(policy["kind"] as? String, "granted")
        let grants = try XCTUnwrap(policy["grants"] as? [[String: Any]])
        XCTAssertEqual(
            grants.compactMap { $0["name"] as? String },
            environment.keys.sorted().map { "burin-env:\($0)" } + ["burin-inference-boundary"]
        )
        let boundaryGrant = try XCTUnwrap(grants.first { ($0["name"] as? String) == "burin-inference-boundary" })
        XCTAssertEqual(boundaryGrant["expose_to"] as? String, "in_process")
        XCTAssertEqual(boundaryGrant["expose_as_env"] as? String, PrivacyProfile.hostBoundaryEnvironmentKey)
        let boundarySource = try XCTUnwrap(boundaryGrant["source"] as? [String: Any])
        let literal = try XCTUnwrap(boundarySource["literal"] as? [String: Any])
        XCTAssertEqual(literal["value"] as? String, PrivacyProfile().hostBoundaryJSON)
        let credentialGrant = try XCTUnwrap(
            grants.first { ($0["name"] as? String) == "burin-env:FIREWORKS_API_KEY" }
        )
        XCTAssertEqual(credentialGrant["expose_to"] as? String, "in_process")
        XCTAssertEqual(
            grants.first { ($0["name"] as? String) == "burin-env:HARN_LLM_PROVIDER" }?["expose_to"]
                as? String,
            "session"
        )
        let source = try XCTUnwrap(credentialGrant["source"] as? [String: Any])
        let envSource = try XCTUnwrap(source["env"] as? [String: Any])
        XCTAssertEqual(envSource["var"] as? String, "FIREWORKS_API_KEY")
        XCTAssertEqual(credentialGrant["expose_as_env"] as? String, "FIREWORKS_API_KEY")
        XCTAssertFalse(
            String(data: try JSONSerialization.data(withJSONObject: request), encoding: .utf8)?
                .contains("harn-secret://operator/fireworks") == true,
            "session/new must carry only value-free grant descriptors"
        )

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testStartRequestsLiveProviderCatalogAfterInitialize() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-provider-refresh-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        XCTAssertNotNil(
            try readJSONRPCRequest(in: files.log, method: HarnProtocolConstants.harnProviderCatalogMethod)
        )

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testFlowAtomsFlushAfterPromptReadyInCausalOrder() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-flow-bridge-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        vm.enqueueFlowAtom(try makeFlowAtomEvent(content: "a"))
        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)
        vm.enqueueFlowAtom(try makeFlowAtomEvent(content: "b"))
        vm.enqueueFlowAtom(try makeFlowAtomEvent(content: "c"))

        let notifications = try await flowAtomNotifications(in: files.log, count: 3)
        let contents = notifications.compactMap(flowAtomContent)
        XCTAssertEqual(contents, ["a", "b", "c"])

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testDeliverUserMessageSendsSteerPromptAndReturnsInsertedId() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-prompt-delivery-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        let early = try await vm.deliverUserMessage("too early")
        XCTAssertEqual(early, .unavailable, "no session to deliver to yet")

        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let outcome = try await vm.deliverUserMessage("Keep it scoped to greetings.txt", messageId: "steer-1")
        XCTAssertEqual(outcome, .inserted(messageId: "steer-1"))
        let message = try await deliveryPromptRequest(in: files.log)
        XCTAssertNotNil(message["id"], "a delivery prompt is a request that answers at insertion")
        let params = try XCTUnwrap(message["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, "fake-session")
        XCTAssertEqual(params["delivery"] as? String, "steer")
        XCTAssertEqual(params["messageId"] as? String, "steer-1")
        XCTAssertEqual(promptText(params), "Keep it scoped to greetings.txt")
        XCTAssertNil(params["_meta"], "an ordinary correction must not retire the objective")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testDeliverNowSendsSteerWithGoalThenCancelsTheRunningTurn() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-prompt-deliver-now-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)
        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let outcome = try await vm.deliverUserMessage(
            "Switch to the documentation fix.",
            objective: "Replace the old task with a documentation fix.",
            interruptRunningTurn: true
        )
        XCTAssertNotNil(outcome.insertedMessageId)
        // The insertion reply can precede the child consuming session/cancel.
        // A later reply proves every earlier stdin frame reached the fixture.
        _ = try await vm.sendRequest(method: "fixture/drain", params: .object([:]))
        let records = try readFakeHarnLog(in: files.log)
        let steerIndex = try XCTUnwrap(records.firstIndex {
            $0["method"] as? String == "session/prompt" && ($0["params"] as? [String: Any])?["delivery"] != nil
        })
        let params = try XCTUnwrap(records[steerIndex]["params"] as? [String: Any])
        let goal = ((params["_meta"] as? [String: Any])?["harn"] as? [String: Any])?["goal"] as? [String: String]
        XCTAssertEqual(goal?["objective"], "Replace the old task with a documentation fix.")
        XCTAssertTrue(records[(steerIndex + 1)...].contains { $0["method"] as? String == "session/cancel" },
                      "deliver now is a steer followed by session/cancel")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testDeliverUserMessagePreservesACPContentBlocksOnQueue() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-prompt-delivery-blocks-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)
        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let blocks: ACPValue = .array([
            .object(["type": .string("text"), "text": .string("Read this file")]),
            .object(["type": .string("resource_link"), "uri": .string("file:///repo/README.md")])
        ])
        _ = try await vm.deliverUserMessage(content: blocks, delivery: .queue)
        let message = try await deliveryPromptRequest(in: files.log)
        let params = try XCTUnwrap(message["params"] as? [String: Any])
        XCTAssertEqual(params["delivery"] as? String, "queue")
        let content = try XCTUnwrap(params["prompt"] as? [[String: Any]])
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["text"] as? String, "Read this file")
        XCTAssertEqual(content[1]["type"] as? String, "resource_link")
        XCTAssertEqual(content[1]["uri"] as? String, "file:///repo/README.md")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testWithdrawPendingPromptCancelsItsOwnRequestBeforeInsertion() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-prompt-withdraw-")
        let vm = makeHarnTestBridge(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            timeoutSeconds: 30,
            launchArgumentsPrefix: [files.script.path],
            extraEnvironment: ["BURIN_FAKE_HARN_LOG": files.log.path, "BURIN_FAKE_HARN_HOLD_DELIVERY": "1"]
        ))
        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        XCTAssertFalse(vm.withdrawPendingPrompt(messageId: "steer-held"), "nothing is pending yet")
        let delivery = Task { try await vm.deliverUserMessage("Never mind.", messageId: "steer-held") }
        let request = try await deliveryPromptRequest(in: files.log)
        XCTAssertTrue(vm.withdrawPendingPrompt(messageId: "steer-held"))

        let outcome = try await delivery.value
        XCTAssertEqual(outcome, .withdrawn(reason: "request_cancelled"))
        let cancel = try XCTUnwrap(try readFakeHarnLog(in: files.log).first { $0["method"] as? String == "$/cancel_request" })
        XCTAssertNil(cancel["id"], "$/cancel_request is a notification")
        let params = try XCTUnwrap(cancel["params"] as? [String: Any])
        XCTAssertEqual(params["requestId"] as? Int, request["id"] as? Int)
        XCTAssertFalse(vm.withdrawPendingPrompt(messageId: "steer-held"), "a withdrawn prompt is no longer pending")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    private func promptText(_ params: [String: Any]) -> String? {
        (params["prompt"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
    }

    func testCancelToolCallEmitsCanonicalACPRequest() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-session-cancel-tool-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        let earlyResult = try await vm.cancelToolCallResult(toolCallId: "call-too-early")
        XCTAssertEqual(earlyResult, .unavailable)

        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let result = try await vm.cancelToolCallResult(
            toolCallId: "call-run-1",
            reason: "operator stopped the duplicate command"
        )
        XCTAssertEqual(result, .cancelled)

        let request = try XCTUnwrap(
            readJSONRPCRequest(in: files.log, method: "session/cancel_tool_call")
        )
        XCTAssertEqual(request["method"] as? String, "session/cancel_tool_call")
        XCTAssertNotNil(request["id"], "session/cancel_tool_call must be a request")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, "fake-session")
        XCTAssertEqual(params["toolCallId"] as? String, "call-run-1")
        XCTAssertEqual(params["reason"] as? String, "operator stopped the duplicate command")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testSubagentResumeRequestQueuesExactLifecycleDirective() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-subagent-resume-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let resumeTask = Task {
            try await vm.sendSubagentResumeRequest(
                handle: "worker-abcdef",
                input: .object(["note": .string("continue")]),
                continueTranscript: false
            )
        }

        let notification = try await deliveryPromptRequest(in: files.log)
        let params = try XCTUnwrap(notification["params"] as? [String: Any])
        XCTAssertEqual(params["delivery"] as? String, "steer")
        let content = try XCTUnwrap(promptText(params))
        XCTAssertTrue(content.contains("subagent_resume"))
        XCTAssertTrue(content.contains(#""handle": "worker-abcdef""#))
        XCTAssertTrue(content.contains(#""input": {"note":"continue"}"#))
        XCTAssertTrue(content.contains(#""continue_transcript": false"#))
        _ = try await resumeTask.value

        vm.cancel()
        _ = await vm.waitForExit()
        XCTAssertFalse(vm.hasActivePipeReaders)
    }

    func testDrainDecisionOverrideRequestInjectsDirective() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "drain-override-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let injectTask = Task {
            try await vm.sendDrainDecisionOverrideRequest(
                pipelineId: "pipeline-abc",
                itemId: "worker-1",
                originalAction: "resume",
                requestedAction: "cancel"
            )
        }

        let notification = try await deliveryPromptRequest(in: files.log)
        let params = try XCTUnwrap(notification["params"] as? [String: Any])
        let content = try XCTUnwrap(promptText(params))
        XCTAssertTrue(content.contains("drain_override"))
        XCTAssertTrue(content.contains(#""pipeline_id": "pipeline-abc""#))
        XCTAssertTrue(content.contains(#""item_id": "worker-1""#))
        XCTAssertTrue(content.contains(#""original_action": "resume""#))
        XCTAssertTrue(content.contains(#""requested_action": "cancel""#))
        _ = try await injectTask.value

        vm.cancel()
        _ = await vm.waitForExit()
    }

}

// MARK: - sendReminder (issue #923)

extension HarnRPCEncodingTests {
    func testWarmSessionDoesNotReplayQueuedAtomsFromItsClosedPredecessor() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-flow-reuse-")
        let vm = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            launchArgumentsPrefix: [files.script.path], extraEnvironment: ["BURIN_FAKE_HARN_LOG": files.log.path]
        ), keepsRuntimeAlive: true).bridge
        defer { vm.close() }

        try await vm.start(pipelinePath: files.pipeline.path, task: "first", projectRoot: files.directory.path)
        vm.enqueueFlowAtom(try makeFlowAtomEvent(content: "first"))
        let firstSession = try XCTUnwrap(vm.sessionId)
        let initial = try await flowAtomNotifications(in: files.log, count: 1)
        XCTAssertEqual(initial.compactMap(flowAtomContent), ["first"])
        try await vm.finishSession()
        vm.finishTurn()
        vm.enqueueFlowAtom(try makeFlowAtomEvent(content: "stale"))

        try await vm.start(pipelinePath: files.pipeline.path, task: "second", projectRoot: files.directory.path)
        XCTAssertNotEqual(try XCTUnwrap(vm.sessionId), firstSession)
        vm.enqueueFlowAtom(try makeFlowAtomEvent(content: "second"))
        let notifications = try await flowAtomNotifications(in: files.log, count: 2)
        XCTAssertEqual(notifications.compactMap(flowAtomContent), ["first", "second"])
        XCTAssertFalse(try readFlowAtomNotifications(in: files.log).compactMap(flowAtomContent).contains("stale"))
        vm.close()
        _ = await vm.waitForExit()
    }

    func testReminderSpecEncodesSnakeCaseFieldsMatchingHarnSchema() throws {
        let spec = ReminderSpec(
            contentOrigin: .host,
            id: "reminder-123",
            body: "Approaching context window cap.",
            tags: ["token_pressure", "memory"],
            dedupeKey: "token_pressure",
            ttlTurns: 3,
            preserveOnCompact: true,
            propagate: .session,
            roleHint: .developer
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(spec)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )

        // Field names must match harn#1816's `system_reminder` schema
        // (lifecycle envelope) one-for-one — snake_case on the wire.
        XCTAssertEqual(object["id"] as? String, "reminder-123")
        XCTAssertEqual(object["body"] as? String, "Approaching context window cap.")
        XCTAssertEqual(object["tags"] as? [String], ["token_pressure", "memory"])
        XCTAssertEqual(object["dedupe_key"] as? String, "token_pressure")
        XCTAssertEqual(object["ttl_turns"] as? Int, 3)
        XCTAssertEqual(object["preserve_on_compact"] as? Bool, true)
        XCTAssertEqual(object["propagate"] as? String, "session")
        XCTAssertEqual(object["role_hint"] as? String, "developer")
        // No leaked camelCase aliases — the bridge must not double-emit.
        XCTAssertNil(object["dedupeKey"])
        XCTAssertNil(object["ttlTurns"])
        XCTAssertNil(object["preserveOnCompact"])
        XCTAssertNil(object["roleHint"])
    }

    func testReminderRoleHintUserBlockEncodesSnakeCase() throws {
        let spec = ReminderSpec(contentOrigin: .host, body: "advisory", roleHint: .userBlock)
        let data = try JSONEncoder().encode(spec)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["role_hint"] as? String, "user_block")
    }

    func testReminderSpecRoundTripsThroughCodable() throws {
        let original = ReminderSpec(
            contentOrigin: .host,
            id: "reminder-roundtrip",
            body: "Hello",
            tags: ["a", "b"],
            dedupeKey: "k",
            ttlTurns: 7,
            preserveOnCompact: false,
            propagate: .all,
            roleHint: .ephemeralCache
        )
        let data = try JSONEncoder().encode(original)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["role_hint"] as? String, "ephemeral_cache")
        XCTAssertNil(object["contentOrigin"])
        let decoded = try JSONDecoder().decode(ReminderSpec.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.contentOrigin, .host)
    }

    func testReminderOriginGuardDistinguishesUserAuthoredContent() {
        let host = ReminderSpec(contentOrigin: .host, body: "ambient host context")
        let user = ReminderSpec(contentOrigin: .user, body: "typed by a person")

        XCTAssertTrue(HarnVMBridge.isHostOriginatedReminder(host))
        XCTAssertFalse(HarnVMBridge.isHostOriginatedReminder(user))
    }

    func testSendReminderRequiresActiveSession() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-session-remind-noop-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        // No active session yet — reminder must report not-delivered.
        XCTAssertFalse(vm.sendReminder(spec: ReminderSpec(contentOrigin: .host, body: "too early")))
    }

    func testSendReminderEmitsSessionRemindNotificationWithFullSpec() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-session-remind-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        XCTAssertTrue(vm.sendReminder(spec: ReminderSpec(
            contentOrigin: .host,
            body: "Hook produced additional context.",
            tags: ["hook", "PostToolUse"],
            dedupeKey: "stop_hook",
            ttlTurns: 5,
            preserveOnCompact: true,
            propagate: .session,
            roleHint: .system
        )))

        let notification = try await sessionRemindNotification(in: files.log)
        XCTAssertEqual(notification["method"] as? String, "session/remind")
        XCTAssertNil(
            notification["id"],
            "session/remind must be a JSON-RPC notification, not a request"
        )
        let params = try XCTUnwrap(notification["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, "fake-session")
        XCTAssertEqual(params["mode"] as? String, "finish_step")
        XCTAssertEqual(params["body"] as? String, "Hook produced additional context.")
        XCTAssertEqual(params["tags"] as? [String], ["hook", "PostToolUse"])
        XCTAssertEqual(params["dedupe_key"] as? String, "stop_hook")
        XCTAssertEqual(params["ttl_turns"] as? Int, 5)
        XCTAssertEqual(params["preserve_on_compact"] as? Bool, true)
        XCTAssertEqual(params["propagate"] as? String, "session")
        XCTAssertEqual(params["role_hint"] as? String, "system")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testSendReminderOmitsAbsentOptionalFields() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-session-remind-min-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)
        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        XCTAssertTrue(vm.sendReminder(spec: ReminderSpec(contentOrigin: .host, body: "minimal")))

        let notification = try await sessionRemindNotification(in: files.log)
        let params = try XCTUnwrap(notification["params"] as? [String: Any])
        XCTAssertEqual(params["body"] as? String, "minimal")
        XCTAssertEqual(params["mode"] as? String, "finish_step")
        XCTAssertEqual(params["tags"] as? [String], [])
        XCTAssertEqual(params["preserve_on_compact"] as? Bool, false)
        XCTAssertEqual(params["propagate"] as? String, "session")
        XCTAssertEqual(params["role_hint"] as? String, "developer")
        // Absent optionals must be omitted so the Harn side can apply
        // its own defaults rather than seeing JSON null.
        XCTAssertNil(params["dedupe_key"])
        XCTAssertNil(params["ttl_turns"])

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testSendReminderRequestReturnsReminderIdAndDeliveryMode() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-session-remind-request-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)
        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let reminderID = try await vm.sendReminderRequest(
            spec: ReminderSpec(
                contentOrigin: .host,
                id: "ide-reminder-1",
                body: "Stop before dispatching the next tool.",
                dedupeKey: "ide/stop-next-tool",
                ttlTurns: 1
            ),
            mode: .interruptImmediate
        )

        XCTAssertEqual(reminderID, "ide-reminder-1")
        let request = try await jsonRPCRequest(in: files.log, method: "session/remind")
        XCTAssertNotNil(request["id"], "tracked reminder enqueue should use request/response")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["id"] as? String, "ide-reminder-1")
        XCTAssertEqual(params["mode"] as? String, "interrupt_immediate")
        XCTAssertEqual(params["dedupe_key"] as? String, "ide/stop-next-tool")
        XCTAssertEqual(params["ttl_turns"] as? Int, 1)

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testPendingBridgeRemindersListQueuedReminderRows() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-pending-reminder-list-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)
        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let reminders = try await vm.pendingBridgeReminders()

        XCTAssertEqual(reminders, [
            PendingBridgeReminder(
                id: "rem-list",
                body: "Listed reminder",
                mode: .finishStep,
                source: "bridge",
                dedupeKey: "listed",
                ttlTurns: 2,
                position: 0
            )
        ])
        let request = try await jsonRPCRequest(in: files.log, method: "session/pending_prompts")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, "fake-session")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testPendingReminderRevokeResultsExposeSadPaths() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-pending-reminder-revoke-")

        let vm = fakeHarnBridge(script: files.script, log: files.log)

        let earlyResult = try await vm.revokePendingReminderResult(reminderId: "too-early")
        XCTAssertEqual(earlyResult, .unavailable)

        try await vm.start(pipelinePath: files.pipeline.path, task: "test", projectRoot: files.directory.path)

        let applied = try await vm.revokePendingReminderResult(reminderId: "rem-123")
        let alreadyRevoked = try await vm.revokePendingReminderResult(reminderId: "rem-revoked")
        let alreadyDelivered = try await vm.revokePendingReminderResult(reminderId: "rem-delivered")
        let unknownReminder = try await vm.revokePendingReminderResult(reminderId: "rem-ghost")
        XCTAssertEqual(applied, .applied)
        XCTAssertEqual(alreadyRevoked, .alreadyRevoked)
        XCTAssertEqual(alreadyDelivered, .alreadyDelivered)
        XCTAssertEqual(unknownReminder, .unknownReminderId)

        let request = try await jsonRPCRequest(in: files.log, method: "session/revoke_reminder")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, "fake-session")
        XCTAssertEqual(params["reminderId"] as? String, "rem-123")

        vm.cancel()
        _ = await vm.waitForExit()
    }
}
