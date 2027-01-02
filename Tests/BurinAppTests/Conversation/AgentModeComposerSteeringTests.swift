//
//  AgentModeComposerSteeringTests.swift
//  BurinAppTests
//
//  Agent mode answered "what happens when you type while the agent is running?"
//  with `cancelCurrentOperation()`, so Return mid-run killed the turn and threw
//  away the text meant to redirect it — while `ConversationManager`, the chat
//  panel, and the TUI all treat typing mid-run as steering.
//

@testable import BurinCore
import SwiftUI
import ViewInspector
import XCTest
import AcceptanceSupport
@testable import BurinApp

@MainActor
final class AgentModeComposerSteeringTests: XCTestCase {

    // MARK: - Routing

    /// The same submission when nothing is running still starts a turn, so the
    /// fix is a routing rule rather than a behaviour swap.
    func testSubmissionWhileIdleStartsATurn() {
        let submission = ComposerSubmission.route(
            text: "Skip the generated files.",
            hasAttachedImages: false,
            isAgentRunning: false
        )
        XCTAssertEqual(submission, .message("Skip the generated files."))
    }

    /// Nothing a reader can type or attach can reach a
    /// cancel while a turn is in flight — the composer's only two mid-run
    /// outcomes are "do nothing" and "hand the text to the conversation".
    func testNoMidRunSubmissionCanDoAnythingButIgnoreOrSendText() {
        for text in ["", "   ", "\n", "steer me"] {
            for hasImages in [true, false] {
                let submission = ComposerSubmission.route(
                    text: text,
                    hasAttachedImages: hasImages,
                    isAgentRunning: true
                )
                switch submission {
                case .ignore:
                    continue
                case .message(let routed):
                    XCTAssertEqual(routed, text.trimmingCharacters(in: .whitespacesAndNewlines))
                case .messageWithImages:
                    XCTFail("mid-run submission started a turn: \(submission) for \(text)/\(hasImages)")
                }
            }
        }
    }

    /// Steering travels as text on a `session/prompt` steer, so images stay in the
    /// composer for the next full turn instead of being silently dropped.
    func testAttachedImagesDoNotRideAMidRunSteer() {
        XCTAssertEqual(
            ComposerSubmission.route(
                text: "look at this",
                hasAttachedImages: true,
                isAgentRunning: true
            ),
            .message("look at this")
        )
        XCTAssertEqual(
            ComposerSubmission.route(
                text: "look at this",
                hasAttachedImages: true,
                isAgentRunning: false
            ),
            .messageWithImages("look at this")
        )
        // An image with no words is a turn of its own when idle, and nothing at
        // all mid-run, because there is no way to steer with a picture.
        XCTAssertEqual(
            ComposerSubmission.route(
                text: "",
                hasAttachedImages: true,
                isAgentRunning: false
            ),
            .messageWithImages("")
        )
        XCTAssertEqual(
            ComposerSubmission.route(
                text: "",
                hasAttachedImages: true,
                isAgentRunning: true
            ),
            .ignore
        )
    }

    func testEmptySubmissionIsIgnored() {
        XCTAssertEqual(
            ComposerSubmission.route(
                text: "   \n ",
                hasAttachedImages: false,
                isAgentRunning: false
            ),
            .ignore
        )
    }

    func testAgentModeDisablesComposerInputBeforeTheRunCanSteer() throws {
        let manager = ConversationManager()
        manager.runtimeState.activeExecutionState = .localStarting
        manager.isProcessing = true
        let view = AgentModeView(
            conversation: manager,
            fileSystem: FileSystemModel(),
            harnSidebarStore: HarnOrchestratorSidebarStore()
        )

        let composer = try view.inspect()
            .find(viewWithAccessibilityIdentifier: "agent-mode-composer-input")
        XCTAssertTrue(composer.isDisabled())
    }

    // MARK: - What the routed message does on the wire

    /// The claim end-to-end at the seam that owns it: handing the routed text
    /// to `ConversationManager` while a turn is in flight puts a
    /// `session/prompt` with `delivery: "steer"` on the wire, and leaves the
    /// turn running.
    func testMidRunMessageSteersAndLeavesTheTurnRunning() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-app-enter-steer-\(UUID().uuidString)", isDirectory: true)
        let pipeline = directory.appendingPathComponent("test.harn")
        let script = directory.appendingPathComponent("fake-harn.py")
        let log = directory.appendingPathComponent("stdin.jsonl")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
        try steerFakeHarnScript().write(to: script, atomically: true, encoding: .utf8)

        let vm = steerFakeHarnBridge(script: script, log: log)
        defer { vm.cancel() }

        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        // Exercise the startup race at the composer routing seam: the turn is
        // processing, but the local bridge has not been published as ready.
        manager.runtimeState.activeExecutionState = .localStarting
        manager.chatMode = .ask
        manager.acceptAssistantTurn(task: "Explain the generated files")
        manager.isProcessing = true
        manager.activeVMBridge = vm
        manager.markLocalExecutionReady(using: vm)

        XCTAssertFalse(manager.canSteerActiveRun)
        XCTAssertFalse(ComposerSendGate.canEditInput(isProcessing: true, canSteerActiveRun: manager.canSteerActiveRun))
        XCTAssertEqual(
            ComposerSubmission.route(
                text: "Skip the generated files.",
                hasAttachedImages: false,
                isAgentRunning: manager.isProcessing
            ),
            .message("Skip the generated files.")
        )
        XCTAssertFalse(manager.entries.contains { $0.kind == .userMessage && $0.text == "Skip the generated files." })
        manager.sendMessage("Skip the generated files.")
        XCTAssertFalse(manager.entries.contains { $0.kind == .userMessage && $0.text == "Skip the generated files." })

        // The fake agent holds session/prompt open. The bridge callback can
        // publish readiness only after that request was actually written.
        let promptTask = Task { [weak manager] in
            try await vm.start(
                pipelinePath: pipeline.path,
                task: "test",
                projectRoot: directory.path,
                onPromptDispatched: { [weak manager] in
                    Task { @MainActor in
                        manager?.markLocalExecutionReady(using: vm)
                    }
                }
            )
        }
        let ready = await steerEventually {
            manager.canSteerActiveRun && vm.isPromptRequestPending
        }
        XCTAssertTrue(ready, "composer never became ready while session/prompt was pending")
        XCTAssertTrue(manager.canSteerActiveRun)
        XCTAssertTrue(ComposerSendGate.canEditInput(isProcessing: true, canSteerActiveRun: manager.canSteerActiveRun))
        manager.sendMessage("Skip the generated files.")

        let steered = await steerEventually { steerDeliveryRequest(in: log) != nil }
        XCTAssertTrue(steered, "no steer reached the agent")

        let request = try XCTUnwrap(steerDeliveryRequest(in: log))
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["delivery"] as? String, "steer")
        XCTAssertEqual(params["sessionId"] as? String, "app-session")
        XCTAssertEqual((params["prompt"] as? [[String: Any]])?.first?["text"] as? String, "Skip the generated files.")
        let input = manager.runtimePipelineInputPayload(model: ModelRegistry.shared.selectedModel)
        XCTAssertEqual(input["turn_authority"], .string("read_only"))
        XCTAssertEqual(input["selected_mode"], .string("ask"))
        XCTAssertEqual(input["task"], .string("Explain the generated files"))
        XCTAssertTrue(vm.isPromptRequestPending, "session/prompt ended before steering reached the agent")

        // The other half of the report: the turn survived the keystroke.
        XCTAssertTrue(manager.isProcessing, "steering ended the turn")
        XCTAssertFalse(manager.isCancelling, "steering asked the turn to cancel")
        XCTAssertNil(steerJSONRPCNotification(in: log, method: "session/cancel"), "steering cancelled the session")

        vm.sendNotification(method: "test/complete", params: nil)
        try await promptTask.value
        XCTAssertFalse(vm.isPromptRequestPending)
        manager.runtimeState.activeExecutionState = .localStarting
        manager.markLocalExecutionReady(using: vm)
        XCTAssertFalse(manager.canSteerActiveRun, "a late readiness callback reopened a completed prompt")

        vm.cancel()
        _ = await vm.waitForExit()
    }

    func testPromptWithoutSteerCapabilityKeepsComposerDisabled() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-app-no-steer-\(UUID().uuidString)", isDirectory: true)
        let pipeline = directory.appendingPathComponent("test.harn")
        let script = directory.appendingPathComponent("fake-harn.py")
        let log = directory.appendingPathComponent("stdin.jsonl")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
        try steerFakeHarnScript().write(to: script, atomically: true, encoding: .utf8)

        let vm = steerFakeHarnBridge(script: script, log: log, supportsSteer: false)
        defer { vm.cancel() }
        let manager = ConversationManager()
        manager.runtimeState.activeExecutionState = .localStarting
        manager.isProcessing = true
        manager.activeVMBridge = vm
        let promptTask = Task { [weak manager] in
            try await vm.start(
                pipelinePath: pipeline.path,
                task: "test",
                projectRoot: directory.path,
                onPromptDispatched: { [weak manager] in
                    Task { @MainActor in
                        manager?.markLocalExecutionReady(using: vm)
                    }
                }
            )
        }
        let pending = await steerEventually { vm.isPromptRequestPending }
        XCTAssertTrue(pending, "fake agent never received the prompt")
        XCTAssertFalse(manager.canSteerActiveRun)
        XCTAssertFalse(ComposerSendGate.canEditInput(isProcessing: true, canSteerActiveRun: manager.canSteerActiveRun))

        vm.sendNotification(method: "test/complete", params: nil)
        try await promptTask.value
        XCTAssertFalse(manager.canSteerActiveRun)
        vm.cancel()
        _ = await vm.waitForExit()
    }

    /// A reply started with full access stops when the folder loses trust. One
    /// that only ever read the folder carries on.
    func testLosingFolderTrustStopsOnlyAReplyThatHadIt() async throws {
        for trusted in [true, false] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("burin-app-trust-\(UUID().uuidString)", isDirectory: true)
            let pipeline = directory.appendingPathComponent("test.harn")
            let script = directory.appendingPathComponent("fake-harn.py")
            let log = directory.appendingPathComponent("stdin.jsonl")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let store = WorkspaceTrustStore.shared
            defer {
                store.forget(projectRoot: directory.path)
                try? FileManager.default.removeItem(at: directory)
            }
            try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
            try steerFakeHarnScript().write(to: script, atomically: true, encoding: .utf8)
            store.setTrustLevel(trusted ? .trusted : .untrusted, forProjectRoot: directory.path)

            let vm = steerFakeHarnBridge(script: script, log: log)
            let manager = ConversationManager()
            manager.isProcessing = true
            manager.activeVMBridge = vm
            let prompt = Task { try await vm.start(pipelinePath: pipeline.path, task: "test", projectRoot: directory.path) }
            let pending = await steerEventually { vm.isPromptRequestPending }
            XCTAssertTrue(pending)
            manager.stopIfTrustWasTakenAway()
            XCTAssertTrue(manager.isProcessing, "Nothing has changed yet.")

            store.setTrustLevel(.untrusted, forProjectRoot: directory.path)
            manager.stopIfTrustWasTakenAway()
            XCTAssertEqual(manager.isProcessing, !trusted)
            if trusted {
                let cancelled = await steerEventually { steerJSONRPCNotification(in: log, method: "session/cancel") != nil }
                XCTAssertTrue(cancelled, "the running reply was not told to stop")
            }
            vm.cancel()
            _ = await vm.waitForExit()
            prompt.cancel()
            _ = try? await prompt.value
        }
    }

    func testStopReturnsUnreadMessagesToBothComposersInOrder() async throws {
        for surface in [AdmissionComposerFixture.Surface.agent, .panel] {
            try await withWaitingMessages(surface) { fixture, vm, log in
                let manager = fixture.manager
                for (index, text) in ["first", "read", "last"].enumerated() {
                    fixture.post(insert: text, submit: true)
                    await TestWait.until("the steer reached the agent") {
                        steerDeliveries(in: log).count == index + 1
                    }
                }
                XCTAssertEqual(manager.pendingSteeringEntries.map(\.text), ["first", "read", "last"])
                fixture.post(insert: "draft", submit: false)
                await TestWait.until("the draft before Stop") {
                    fixture.layout()
                    return fixture.containsDraft("draft")
                }
                manager.cancelCurrentOperation()
                await TestWait.until("withdrawals before cancellation") {
                    steerJSONRPCNotification(in: log, method: "session/cancel") != nil
                }
                XCTAssertEqual(steerLoggedMessages(in: log).filter { $0["method"] as? String == "$/cancel_request" }.count, 3)
                fixture.layout()
                XCTAssertTrue(fixture.containsDraft("draft"))
                vm.sendNotification(method: "test/release", params: nil)
                let restored = await fixture.waitForDraft("first\nlast\ndraft")
                XCTAssertTrue(restored)
                XCTAssertEqual(manager.entries.filter { $0.kind == .userMessage }.map(\.text), ["read"])
                XCTAssertTrue(manager.pendingSteeringEntries.isEmpty)
                XCTAssertEqual(steerDeliveries(in: log).count, 3)
                XCTAssertFalse(manager.isProcessing)
            }
        }
    }

    func testPrivacyStopReturnsUnreadMessagesBeforeTheDraft() async throws {
        try await checkPrivacyStop(betweenReplies: false)
    }

    func testPrivacyChangeBetweenRepliesReturnsTheMessageHarnStillHolds() async throws {
        try await checkPrivacyStop(betweenReplies: true)
    }

    private func checkPrivacyStop(betweenReplies: Bool) async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("config.json").path
        try PrivacyProfile.update(path: path) { $0.inferenceReach = .anyHosted }
        try await withWaitingMessages(.agent, privacyPath: path) { fixture, vm, log in
            let manager = fixture.manager
            fixture.post(insert: "waiting", submit: true)
            await TestWait.until("the steer reached the agent") { steerDeliveries(in: log).count == 1 }
            if betweenReplies {
                vm.sendNotification(method: "test/complete", params: nil)
                await TestWait.until("Harn still holds a message between replies") { vm.isBetweenReplies }
            }
            let tighter = try PrivacyProfile.update(path: path) { $0.inferenceReach = .localOnly }
            if betweenReplies {
                XCTAssertTrue(manager.stopIfPrivacyTightened(to: tighter))
            } else {
                // The next send reaches the admission check before the watcher.
                fixture.post(insert: "late", submit: true)
                await TestWait.until("the blocked steer stops the reply") { !manager.isProcessing }
            }
            XCTAssertFalse(manager.isProcessing)
            fixture.post(insert: "draft", submit: false)
            vm.sendNotification(method: "test/release", params: nil)
            let restored = await fixture.waitForDraft(betweenReplies ? "waiting\ndraft" : "waiting\nlate\ndraft")
            XCTAssertTrue(restored)
            XCTAssertTrue(manager.pendingSteeringEntries.isEmpty)
            XCTAssertEqual(steerDeliveries(in: log).count, 1)
            XCTAssertEqual(manager.entries.filter { $0.text.contains("privacy settings changed") }.count, betweenReplies ? 0 : 1)
        }
    }

    func testStopHonorsReplacementAndWithdrawal() async throws {
        try await withWaitingMessages(.agent) { fixture, vm, log in
            let manager = fixture.manager
            for (index, text) in ["replace", "withdraw", "read"].enumerated() {
                fixture.post(insert: text, submit: true)
                await TestWait.until("the steer reached the agent") {
                    steerDeliveries(in: log).count == index + 1
                }
            }
            let ids = manager.pendingSteeringEntries.map(\.id)
            XCTAssertEqual(ids.count, 3)
            manager.replacePendingUserMessage(entryId: try XCTUnwrap(ids.first), content: "changed")
            manager.withdrawPendingUserMessage(entryId: try XCTUnwrap(ids.dropFirst().first))
            manager.replacePendingUserMessage(entryId: try XCTUnwrap(ids.last), content: "new wording")
            manager.cancelCurrentOperation()
            vm.sendNotification(method: "test/release", params: nil)
            let restored = await fixture.waitForDraft("changed\nnew wording")
            XCTAssertTrue(restored)
            XCTAssertEqual(manager.entries.filter { $0.kind == .userMessage }.map(\.text), ["read"])
            XCTAssertEqual(steerDeliveries(in: log).count, 3)
        }
    }

    func testLateWithdrawalCannotChangeAnotherChat() async throws {
        try await withWaitingMessages(.panel) { fixture, vm, log in
            let manager = fixture.manager
            fixture.post(insert: "waiting", submit: true)
            await TestWait.until("the steer reached the agent") { steerDeliveries(in: log).count == 1 }
            let id = try XCTUnwrap(manager.pendingSteeringEntries.first?.id)
            manager.cancelCurrentOperation()
            manager.clearConversation()
            manager.tree.append(entry: ChatEntry(id: id, kind: .userMessage, text: "new chat"), parentId: nil)
            fixture.post(insert: "new chat", submit: false)
            vm.sendNotification(method: "test/release", params: nil)
            await TestWait.until("the bridge settled") { !vm.isPromptRequestPending }
            XCTAssertTrue(fixture.containsDraft("new chat"))
            XCTAssertEqual(manager.entries.map(\.text), ["new chat"])
            XCTAssertTrue(manager.returnedMessages.isEmpty)
        }
    }

    func testStopBeforeDispatchKeepsTheOriginalDraftAndAttachments() async throws {
        try await withWaitingMessages(.agent) { fixture, _, log in
            let manager = fixture.manager
            let composer = ComposerState()
            let mention = MentionAttachment(id: "note", displayName: "Note", kind: .file)
            composer.mentions.attachedMentions = [mention]
            composer.images = [Data([1, 2, 3])]
            composer.draft.text = "  @Note  "
            manager.sendMessage("  @Note  \nexpanded content", typed: composer.typedMessage)
            composer.mentions.clearAttachments()
            composer.draft.text = "draft"
            manager.cancelCurrentOperation()
            await TestWait.until("the typed message returned") {
                composer.takeReturnedMessages(from: manager)
                return composer.draft.text != "draft"
            }
            XCTAssertEqual(composer.draft.text, "  @Note  \ndraft")
            XCTAssertEqual(composer.mentions.attachedMentions, [mention])
            XCTAssertEqual(composer.images, [Data([1, 2, 3])])
            XCTAssertTrue(steerDeliveries(in: log).isEmpty)
            XCTAssertTrue(manager.pendingSteeringEntries.isEmpty)
        }
    }

    func testManualWithdrawalRemovesOnlyTheUnreadBubble() async throws {
        try await withWaitingMessages(.panel) { fixture, vm, log in
            let manager = fixture.manager
            fixture.post(insert: "withdraw", submit: false)
            await TestWait.until("the text in the composer") {
                fixture.layout()
                return fixture.containsDraft("withdraw")
            }
            fixture.post(insert: nil, submit: true)
            let entry = try XCTUnwrap(manager.pendingSteeringEntries.first)
            XCTAssertEqual(entry.text, "withdraw")
            await TestWait.until("the steer reached the agent") { steerDeliveries(in: log).count == 1 }
            fixture.post(insert: "draft", submit: false)
            manager.withdrawPendingUserMessage(entryId: entry.id)
            await TestWait.until("the withdrawal reached the agent") {
                steerJSONRPCNotification(in: log, method: "$/cancel_request") != nil
            }
            vm.sendNotification(method: "test/release", params: nil)
            await TestWait.until("the bubble left the transcript") {
                manager.entries.map(\.text) == [AdmissionComposerFixture.previousReply]
            }
            XCTAssertTrue(manager.pendingSteeringEntries.isEmpty)
            XCTAssertTrue(manager.returnedMessages.isEmpty)
            await TestWait.until("the new draft stayed in the composer") {
                fixture.layout()
                return fixture.containsDraft("draft")
            }
            XCTAssertFalse(fixture.containsDraft("withdraw"))
        }
    }

    private func withWaitingMessages(
        _ surface: AdmissionComposerFixture.Surface,
        privacyPath: String = PrivacyProfile.configPath(),
        check: @MainActor (AdmissionComposerFixture, HarnVMBridge, URL) async throws -> Void
    ) async throws {
        let fixture = try AdmissionComposerFixture(surface: surface, window: .preparing)
        let manager = fixture.manager
        let root = URL(fileURLWithPath: manager.projectRoot)
        let script = root.appendingPathComponent("fake-harn.py")
        let log = root.appendingPathComponent("stdin.jsonl")
        let pipeline = root.appendingPathComponent("test.harn")
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
        try steerFakeHarnScript().write(to: script, atomically: true, encoding: .utf8)
        let vm = steerFakeHarnBridge(script: script, log: log, privacyPath: privacyPath)
        defer { vm.close(); fixture.close() }
        manager.admittingTurn = false
        manager.isProcessing = true
        manager.runtimeState.activeExecutionState = .localStarting
        manager.activeVMBridge = vm
        let turn = Task { try await vm.start(pipelinePath: pipeline.path, task: "test", projectRoot: root.path) }
        await TestWait.until("the prompt reached the agent") { vm.isPromptRequestPending }
        manager.markLocalExecutionReady(using: vm)
        XCTAssertTrue(manager.canSteerActiveRun)
        vm.sendNotification(method: "test/hold", params: nil)
        try await check(fixture, vm, log)
        vm.close()
        _ = await vm.waitForExit(timeout: 5)
        _ = try? await turn.value
    }

    /// The inverse on the same seam: the Stop control's action does cancel, so
    /// the assertions above are about where cancel lives rather than a cancel
    /// that stopped working.
    func testStopStillCancelsTheTurn() throws {
        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        manager.isProcessing = true

        manager.cancelCurrentOperation()

        XCTAssertFalse(manager.isProcessing)
        XCTAssertTrue(manager.isCancelling)
    }
}

private func steerFakeHarnScript() -> String {
    """
    import json
    import os
    import sys

    log_path = os.environ["BURIN_APP_FAKE_HARN_LOG"]
    supports_steer = os.environ.get("BURIN_APP_FAKE_HARN_STEER") == "1"
    prompt_id = None
    holding = False
    waiting = {}
    cancelled = set()
    with open(log_path, "a", encoding="utf-8") as log:
        for line in sys.stdin:
            log.write(line)
            log.flush()
            message = json.loads(line)
            method = message.get("method")
            if method == "test/hold":
                holding = True
            if method == "$/cancel_request":
                cancelled.add(message["params"]["requestId"])
            if method == "test/release":
                for key, params in reversed(list(waiting.items())):
                    if key not in cancelled:
                        continue
                    response = {"jsonrpc": "2.0", "id": key}
                    if params["prompt"][0]["text"] == "read":
                        response["result"] = {"messageId": params["messageId"]}
                    else:
                        response["error"] = {"code": -32800, "message": "withdrawn"}
                    print(json.dumps(response), flush=True)
                    del waiting[key]
            if method in ("test/complete", "test/release") and prompt_id is not None:
                result = {
                    "stopReason": "end_turn",
                    "_meta": {
                        "harn": {
                            "terminal": {
                                "kind": "natural",
                                "reason": "completed",
                                "owner": "agent",
                            },
                        },
                    },
                }
                print(json.dumps({"jsonrpc": "2.0", "id": prompt_id, "result": result}), flush=True)
                prompt_id = None
            if "id" not in message:
                continue
            if method == "initialize":
                delivery = {"steer": {}, "queue": {}} if supports_steer else {}
                result = {"agentCapabilities": {"promptCapabilities": {"delivery": delivery}}}
            elif method == "session/new":
                result = {"sessionId": "app-session"}
            elif method == "session/prompt" and message["params"].get("delivery"):
                if holding:
                    waiting[message["id"]] = message["params"]
                    continue
                result = {"messageId": message["params"].get("messageId")}
            elif method == "session/prompt":
                prompt_id = message["id"]
                continue
            else:
                result = {}
            response = {"jsonrpc": "2.0", "id": message["id"], "result": result}
            print(json.dumps(response), flush=True)
    """
}

private func steerFakeHarnBridge(
    script: URL, log: URL, supportsSteer: Bool = true, privacyPath: String = PrivacyProfile.configPath()
) -> HarnVMBridge {
    HarnAgentTurn(
        binaryPath: "/usr/bin/python3",
        config: HarnVMConfig(
            timeoutSeconds: 30,
            launchArgumentsPrefix: [script.path],
            extraEnvironment: [
                "BURIN_APP_FAKE_HARN_LOG": log.path,
                "BURIN_APP_FAKE_HARN_STEER": supportsSteer ? "1" : "0"
            ],
            privacyProfilePath: privacyPath
        )
    ).bridge
}

/// Preparing the bridge's launch inputs is CPU work that takes seconds on a busy
/// machine, so the deadline matches the bridge's own 30-second limit. A passing
/// wait returns as soon as the condition holds.
@MainActor
private func steerEventually(
    timeout: TimeInterval = 30,
    _ condition: @escaping () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return condition()
}

private func steerLoggedMessages(in log: URL) -> [[String: Any]] {
    guard let data = try? Data(contentsOf: log),
          let text = String(data: data, encoding: .utf8) else {
        return []
    }
    var messages: [[String: Any]] = []
    for line in text.split(separator: "\n") {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
              let message = object as? [String: Any] else { continue }
        messages.append(message)
    }
    return messages
}

private func steerDeliveryRequest(in log: URL) -> [String: Any]? {
    steerDeliveries(in: log).first
}

private func steerDeliveries(in log: URL) -> [[String: Any]] {
    steerLoggedMessages(in: log).filter {
        $0["method"] as? String == "session/prompt" && ($0["params"] as? [String: Any])?["delivery"] != nil
    }
}

private func steerJSONRPCNotification(in log: URL, method: String) -> [String: Any]? {
    steerLoggedMessages(in: log).first { $0["method"] as? String == method && $0["id"] == nil }
}
