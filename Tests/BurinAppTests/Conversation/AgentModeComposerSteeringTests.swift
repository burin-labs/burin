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
    with open(log_path, "a", encoding="utf-8") as log:
        for line in sys.stdin:
            log.write(line)
            log.flush()
            message = json.loads(line)
            if message.get("method") == "test/complete" and prompt_id is not None:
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
            method = message.get("method")
            if method == "initialize":
                delivery = {"steer": {}, "queue": {}} if supports_steer else {}
                result = {"agentCapabilities": {"promptCapabilities": {"delivery": delivery}}}
            elif method == "session/new":
                result = {"sessionId": "app-session"}
            elif method == "session/prompt" and message["params"].get("delivery"):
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

private func steerFakeHarnBridge(script: URL, log: URL, supportsSteer: Bool = true) -> HarnVMBridge {
    HarnAgentTurn(
        binaryPath: "/usr/bin/python3",
        config: HarnVMConfig(
            timeoutSeconds: 30,
            launchArgumentsPrefix: [script.path],
            extraEnvironment: [
                "BURIN_APP_FAKE_HARN_LOG": log.path,
                "BURIN_APP_FAKE_HARN_STEER": supportsSteer ? "1" : "0"
            ]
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
    steerLoggedMessages(in: log).first {
        $0["method"] as? String == "session/prompt" && ($0["params"] as? [String: Any])?["delivery"] != nil
    }
}

private func steerJSONRPCNotification(in log: URL, method: String) -> [String: Any]? {
    steerLoggedMessages(in: log).first { $0["method"] as? String == method && $0["id"] == nil }
}
