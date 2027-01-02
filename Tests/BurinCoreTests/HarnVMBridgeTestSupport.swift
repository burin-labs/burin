//
//  HarnVMBridgeTestSupport.swift
//  BurinCoreTests
//

import XCTest
import AcceptanceSupport
import CollaborationEngine
@testable import BurinCore

// MARK: - Helpers

func makePipelineConfig() -> AgentPipelineConfig {
    AgentPipelineConfig(
        selectedModelId: "stub-model",
        selectedProvider: "stub"
    )
}

func makeFlowAtomEvent(content: String) throws -> FlowAtomEvent {
    let provenance = FlowProvenance(
        principal: "site-a",
        persona: "user",
        agentRunId: "run-1",
        traceId: "trace-1",
        transcriptRef: "transcript-1",
        timestamp: "2026-04-25T12:00:00Z"
    )
    let atom = try FlowAtom(
        ops: [FlowTextOp(kind: .insert, offset: 0, content: content)],
        provenance: provenance
    )
    return FlowAtomEvent(path: "file.swift", siteId: "site-a", atom: atom)
}

struct FakeHarnFiles {
    let directory: URL
    let pipeline: URL
    let script: URL
    let log: URL
}

/// Stage the shared fake Harn program and register cleanup before either file write.
func makeFakeHarnFiles(
    for testCase: XCTestCase,
    prefix: String
) throws -> FakeHarnFiles {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)\(UUID().uuidString)", isDirectory: true)
    let pipeline = directory.appendingPathComponent("test.harn")
    let script = directory.appendingPathComponent("fake-harn.py")
    let log = directory.appendingPathComponent("stdin.jsonl")

    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    testCase.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
    try fakeHarnScript().write(to: script, atomically: true, encoding: .utf8)
    return FakeHarnFiles(directory: directory, pipeline: pipeline, script: script, log: log)
}

func fakeHarnScript() -> String {
    // These fragments are split only to satisfy function_body_length; they form
    // one Python program, so rejoin them with the newline the split removed.
    fakeHarnScriptImports() + "\n" + fakeHarnIngressHelpers() + "\n"
        + fakeHarnPromptIngressHelpers() + "\n" + fakeHarnScriptHeader() + "\n"
        + fakeHarnScriptPromptHandlers() + "\n" + fakeHarnScriptHandlers()
}

private func fakeHarnScriptImports() -> String {
    """
    import json
    import os
    import signal
    import sys
    import time

    # Swift's Linux worker threads can pass blocked stop signals to this child.
    if hasattr(signal, "pthread_sigmask"):
        signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGINT, signal.SIGTERM])
    if os.environ.get("BURIN_FAKE_HARN_IGNORE_TERMINATION") == "1":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)

    def session_identity(seq):
        return "fake-session" if seq == 1 or os.environ.get("BURIN_FAKE_HARN_SAME_SESSION") == "1" else f"fake-session-{seq}"

    def delivery_receipt(message, mode):
        if mode == "missing":
            return {"stopReason": "end_turn"}
        if mode == "terminal_before_insertion":
            return {"stopReason": "cancelled", "_meta": {"harn": {"terminal": {
                "kind": "user_cancelled", "reason": "cancelled", "owner": "user"
            }}}}
        if mode in ("empty", "whitespace", "mismatched"):
            return {"messageId": {"empty": "", "whitespace": " ", "mismatched": "other-message"}[mode]}
        return {"messageId": message["params"].get("messageId")}
    """
}

private func fakeHarnIngressHelpers() -> String {
    """
    def emit_test_event(session_id, message):
        params = {"kind": "iteration_start", "iteration": 0, "message": message}
        if session_id is not None:
            params["sessionId"] = session_id
        params["promptCorrelation"] = {"messageId": prompt_correlation}
        print(json.dumps({"jsonrpc": "2.0", "method": "_harn/agentEvent", "params": params}), flush=True)

    def emit_idle_ingress():
        emit_test_event("fake-session", "idle")
        print(json.dumps({"jsonrpc": "2.0", "id": 8801, "method": "host/call",
            "params": {"sessionId": "fake-session", "name": "old"}}), flush=True)
        print(json.dumps({"jsonrpc": "2.0", "id": 8802, "method": "builtin_call",
            "params": {"name": "old", "args": []}}), flush=True)
        print(json.dumps({"jsonrpc": "2.0", "method": "log",
            "params": {"level": "info", "message": "idle-process-diagnostic"}}), flush=True)

    def emit_active_ingress(session_seq):
        sid = session_identity(session_seq)
        emit_test_event(sid, f"current-{session_seq}")
        print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid,
            "update": {"sessionUpdate": "current_mode_update"}}}), flush=True)
        print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid,
            "promptCorrelation": {"messageId": prompt_correlation},
            "update": {"sessionUpdate": "agent_message_chunk"}}}), flush=True)
        for request_id, method in [(8821, "builtin_call"), (8822, "skill/match"),
            (8823, "session/request_permission"), (8824, "host/capabilities")]:
            print(json.dumps({"jsonrpc": "2.0", "id": request_id, "method": method,
                "params": {"sessionId": sid, "promptCorrelation": {"messageId": prompt_correlation},
                    "name": "current", "args": []}}), flush=True)
        if session_seq > 1:
            emit_old_prompt_ingress(sid)
            emit_test_event("fake-session" if sid != "fake-session" else "other-session", "stale-prior-session")
            for request_id, method, params in [
                (8811, "builtin_call", {"name": "old", "args": []}),
                (8812, "builtin_call", {"sessionId": "fake-session", "name": "old", "args": []}),
                (8813, "skill/match", {"task": "old task"}),
                (8814, "skill/match", {"sessionId": "fake-session", "task": "old task"}),
            ]:
                print(json.dumps({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}), flush=True)
            for method in ["flow/slice_updated", "harn.hitl.requested"]:
                for params in [{"sessionId": "fake-session"}, {}]:
                    print(json.dumps({"jsonrpc": "2.0", "method": method, "params": params}), flush=True)
        emit_test_event(None, "missing-identity")
        emit_test_event("", "empty-identity")
        print(json.dumps({"jsonrpc": "2.0", "method": "_harn/agentEvent",
            "params": {"kind": "invalid-kind"}}), flush=True)
        for method in ["flow/slice_updated", "harn.hitl.requested"]:
            print(json.dumps({"jsonrpc": "2.0", "method": method,
                "params": {"sessionId": sid, "promptCorrelation": {"messageId": prompt_correlation}}}), flush=True)
        for params in [{}, {"sessionId": sid}]:
            print(json.dumps({"jsonrpc": "2.0", "method": "fixture/unknown", "params": params}), flush=True)
    """
}

private func fakeHarnPromptIngressHelpers() -> String {
    """
    # Harn sends a helper's steps on the chat's connection, marked with the helper's own session.
    def emit_helper_steps(sid):
        for session, update in [
            (sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "from the chat"}}),
            ("helper-session", {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "from the helper"}}),
            ("helper-session", {"sessionUpdate": "tool_call_update", "toolCallId": "helper-call", "title": "helper-read", "status": "completed"}),
        ]:
            print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session,
                "promptCorrelation": {"messageId": prompt_correlation}, "update": update}}), flush=True)

    def emit_old_prompt_ingress(sid):
        for offset, method in enumerate(["builtin_call", "skill/match", "session/request_permission", "host/capabilities"]):
            for seq, correlation in enumerate([{"messageId": previous_prompt_correlation}, None]):
                print(json.dumps({"jsonrpc": "2.0", "id": 8831 + offset * 2 + seq, "method": method,
                    "params": {"sessionId": sid, "promptCorrelation": correlation}}), flush=True)
        for method, params in [
            ("_harn/agentEvent", {"sessionId": sid, "kind": "iteration_start", "iteration": 0, "message": "old-prompt"}),
            ("session/update", {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk"}}),
            ("session/update", {"sessionId": sid, "update": {"sessionUpdate": "current_mode_update"}}),
            ("harn.hitl.requested", {"sessionId": sid}),
        ]:
            params["promptCorrelation"] = {"messageId": previous_prompt_correlation}
            print(json.dumps({"jsonrpc": "2.0", "method": method, "params": params}), flush=True)
    """
}

private func fakeHarnScriptHeader() -> String {
    """

    log_path = os.environ["BURIN_FAKE_HARN_LOG"]
    held_deliveries = {}
    delivery_turn_running = False
    session_seq = 0
    pending_prompt = None
    pending_host_ids = set()
    prompt_correlation, previous_prompt_correlation = None, None
    with open(log_path, "a", encoding="utf-8") as log:
        for line in sys.stdin:
            log.write(line)
            log.flush()
            message = json.loads(line)
            if "id" not in message:
                if message.get("method") == "fixture/idle":
                    emit_idle_ingress()
                if message.get("method") == "$/cancel_request":
                    request_id = message["params"].get("requestId")
                    if request_id in held_deliveries:
                        print(json.dumps({"jsonrpc": "2.0", "id": request_id, "error": {
                            "code": -32800, "message": "request cancelled",
                            "data": {"reason": "request_cancelled", "messageId": held_deliveries.pop(request_id)},
                        }}), flush=True)
                if message.get("method") == "session/cancel" and pending_prompt is not None:
                    print(json.dumps({"jsonrpc": "2.0", "id": pending_prompt, "result": {
                        "stopReason": "cancelled", "_meta": {"harn": {"terminal": {
                            "kind": "user_cancelled", "reason": "cancelled", "owner": "user"
                        }}}
                    }}), flush=True)
                    pending_prompt = None
                if message.get("method") == "session/cancel" and delivery_turn_running:
                    print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                        "sessionId": session_identity(session_seq), "update": {
                            "sessionUpdate": "state_update", "state": "idle", "stopReason": "cancelled",
                            "_meta": {"harn": {"terminal": {
                                "kind": "user_cancelled", "reason": "cancelled", "owner": "user"
                            }}}
                        }
                    }}), flush=True)
                    delivery_turn_running = False
                continue
            method = message.get("method")
            if method is None and pending_prompt is not None and message.get("id") in pending_host_ids:
                pending_host_ids.remove(message["id"])
                if pending_host_ids:
                    continue
                print(json.dumps({"jsonrpc": "2.0", "id": pending_prompt, "result": {
                    "stopReason": "end_turn", "_meta": {"harn": {"terminal": {
                        "kind": "natural", "reason": "completed", "owner": "agent"
                    }}}
                }}), flush=True)
                pending_prompt = None
                continue
            if method is None:
                continue
    """
}

private func fakeHarnScriptPromptHandlers() -> String {
    """
            if method == "initialize":
                time.sleep(float(os.environ.get("BURIN_FAKE_HARN_INITIALIZATION_DELAY", "0")))
                if os.environ.get("BURIN_FAKE_HARN_WARM_INGRESS") == "1":
                    print(json.dumps({"jsonrpc": "2.0", "id": 8700, "method": "host/capabilities",
                        "params": {}}), flush=True)
                # Advertise prompt delivery so the bridge's host-side gate
                # lets deliverUserMessage through.
                result = {"agentCapabilities": {
                    "promptCapabilities": {"delivery": {"steer": {}, "queue": {}}},
                    "session": {
                    "remind": {"modes": ["interrupt_immediate", "finish_step", "audit_only"],
                        "pending": {"list": True, "revoke": True}},
                }}}
            elif method == "session/new":
                if os.environ.get("BURIN_FAKE_HARN_LOGIN_QUESTION"):
                    print(json.dumps({"jsonrpc": "2.0", "id": "burin-github-login",
                        "method": "burin/githubLoginQuestion", "params": {}}), flush=True)
                    log.write(sys.stdin.readline())
                    log.flush()
                    if os.environ["BURIN_FAKE_HARN_LOGIN_QUESTION"] == "then-hang":
                        continue
                session_seq += 1
                result = {"sessionId": session_identity(session_seq)}
            elif method == "session/close" and os.path.exists(os.environ.get("BURIN_FAKE_HARN_CLOSE_BARRIER", "")):
                continue
            elif method == "session/prompt" and message["params"].get("delivery"):
                # A delivery prompt answers at insertion. Held ones wait for
                # `$/cancel_request`, which withdraws them with -32800.
                if os.environ.get("BURIN_FAKE_HARN_HOLD_DELIVERY") == "1" or delivery_turn_running:
                    held_deliveries[message["id"]] = message["params"].get("messageId")
                    continue
                receipt = os.environ.get("BURIN_FAKE_HARN_DELIVERY_RECEIPT", "valid")
                result = delivery_receipt(message, receipt)
                if os.environ.get("BURIN_FAKE_HARN_RUN_DELIVERY_TURN") == "1":
                    delivery_turn_running = True
                    print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                        "sessionId": session_identity(session_seq),
                        "update": {"sessionUpdate": "state_update", "state": "running"}
                    }}), flush=True)
                    if receipt == "terminal_before_insertion":
                        delivery_turn_running = False
            elif method == "session/prompt":
                previous_prompt_correlation, prompt_correlation = prompt_correlation, message["params"].get("messageId")
                if os.environ.get("BURIN_FAKE_HARN_WARM_INGRESS") == "1":
                    emit_active_ingress(session_seq)
                if os.environ.get("BURIN_FAKE_HARN_HELPER_STEPS") == "1":
                    emit_helper_steps(session_identity(session_seq))
                if session_seq > 1:
                    time.sleep(float(os.environ.get("BURIN_FAKE_HARN_SECOND_PROMPT_DELAY", "0")))
                if os.environ.get("BURIN_FAKE_HARN_WARM_HOST") == "1":
                    pending_prompt, pending_host_ids = message["id"], {900 + session_seq}
                    if os.environ.get("BURIN_FAKE_HARN_WARM_INGRESS") == "1":
                        pending_host_ids.update([8821, 8822, 8823, 8824])
                    print(json.dumps({"jsonrpc": "2.0", "id": 900 + session_seq, "method": "host/call",
                        "params": {"sessionId": session_identity(session_seq), "promptCorrelation": {"messageId": prompt_correlation},
                            "name": "warm_test"}}), flush=True)
                    continue
                if os.environ.get("BURIN_FAKE_HARN_COOPERATIVE_STOP") == "1":
                    if session_seq == 1:
                        pending_prompt = message["id"]
                        continue
                    time.sleep(4)
                if os.environ.get("BURIN_FAKE_HARN_EMIT_RESULT") == "1":
                    print(json.dumps({
                        "jsonrpc": "2.0", "id": 900, "method": "builtin_call",
                        "params": {"name": "host_call", "args": [
                            "runtime.set_result", {"text": "captured-before-stop"}
                        ]},
                    }), flush=True)
                    continue
                if os.environ.get("BURIN_FAKE_HARN_BLOCK_PROMPT") == "1":
                    continue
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
    """
}

private func fakeHarnScriptHandlers() -> String {
    """
            elif method == "session/close" and os.environ.get("BURIN_FAKE_HARN_CONTINUATION"):
                prefix = os.environ["BURIN_FAKE_HARN_CONTINUATION"]
                result = {"continuation": 1 if prefix == "malformed" else prefix + message["params"]["sessionId"]}
            elif method == "session/cancel_tool_call":
                result = {
                    "status": "cancelled",
                    "call_id": message.get("params", {}).get("toolCallId"),
                    "tool": "run",
                }
            elif method == "session/remind":
                result = {
                    "reminderId": message.get("params", {}).get("id", "fake-reminder")
                }
            elif method == "session/pending_prompts":
                result = {
                    "prompts": [],
                    "reminders": [{
                        "kind": "reminder",
                        "id": "rem-list",
                        "reminderId": "rem-list",
                        "mode": "finish_step",
                        "position": 0,
                        "body": "Listed reminder",
                        "source": "bridge",
                        "dedupeKey": "listed",
                        "ttlTurns": 2,
                    }],
                }
            elif method == "session/revoke_reminder":
                reminder_id = message.get("params", {}).get("reminderId")
                if reminder_id == "rem-delivered":
                    response = {
                        "jsonrpc": "2.0",
                        "id": message["id"],
                        "error": {"code": -32001, "message": "already_delivered: rem-delivered"},
                    }
                    print(json.dumps(response), flush=True)
                    continue
                if reminder_id == "rem-ghost":
                    response = {
                        "jsonrpc": "2.0",
                        "id": message["id"],
                        "error": {"code": -32001, "message": "unknown_reminder_id: rem-ghost"},
                    }
                    print(json.dumps(response), flush=True)
                    continue
                status = "already_revoked" if reminder_id == "rem-revoked" else "revoked"
                result = {"reminderId": reminder_id, "status": status}
            else:
                result = {}
            response = {"jsonrpc": "2.0", "id": message["id"], "result": result}
            print(json.dumps(response), flush=True)
    """
}

func fakeHarnBridge(script: URL, log: URL, timeoutSeconds: TimeInterval = 30) -> HarnVMBridge {
    makeHarnTestBridge(
        binaryPath: "/usr/bin/python3",
        config: HarnVMConfig(
            timeoutSeconds: timeoutSeconds,
            launchArgumentsPrefix: [script.path],
            extraEnvironment: ["BURIN_FAKE_HARN_LOG": log.path]
        )
    )
}

func makeHarnTestBridge(binaryPath: String, config: HarnVMConfig) -> HarnVMBridge {
    HarnAgentTurn(binaryPath: binaryPath, config: config).bridge
}

/// Waits until the fake Harn, a process of its own, has logged what a test looks for.
/// A line may be half written when it is read; the next look sees all of it.
private func logged<Found>(_ what: String, in log: URL, _ read: @Sendable (URL) throws -> Found?) async -> Found? {
    await TestWait.until("\(what) in the fake Harn's log", lastSeen: fakeHarnLogMethods(in: log)) {
        (try? read(log)) != nil
    }
    return try? read(log)
}

private func fakeHarnLogMethods(in log: URL) -> String {
    guard let lines = try? readFakeHarnLog(in: log) else { return "no readable log" }
    return lines.isEmpty ? "an empty log" : lines.map { $0["method"] as? String ?? "a reply" }.joined(separator: ", ")
}

func flowAtomNotifications(in log: URL, count: Int) async throws -> [[String: Any]] {
    _ = await logged("\(count) flow/atom_emitted", in: log) { log in
        try readFlowAtomNotifications(in: log).count >= count ? true : nil
    }
    return Array(try readFlowAtomNotifications(in: log).prefix(count))
}

func readFlowAtomNotifications(in log: URL) throws -> [[String: Any]] {
    try readFakeHarnLog(in: log).filter { object in
        object["method"] as? String == "flow/atom_emitted"
    }
}

/// Wait for the first delivery `session/prompt` in the fake-harn log.
func deliveryPromptRequest(in log: URL) async throws -> [String: Any] {
    await logged("a delivery session/prompt", in: log, readDeliveryPromptRequest) ?? [:]
}

func readDeliveryPromptRequest(in log: URL) throws -> [String: Any]? {
    try readFakeHarnLog(in: log).first { object in
        object["method"] as? String == "session/prompt" && (object["params"] as? [String: Any])?["delivery"] != nil
    }
}

func sessionRemindNotification(in log: URL) async throws -> [String: Any] {
    await logged("session/remind", in: log, readSessionRemindNotification) ?? [:]
}

func readSessionRemindNotification(in log: URL) throws -> [String: Any]? {
    try readFakeHarnLog(in: log).first { object in
        object["method"] as? String == "session/remind"
    }
}

func readJSONRPCRequest(in log: URL, method: String) throws -> [String: Any]? {
    try readFakeHarnLog(in: log).first { object in
        object["method"] as? String == method && object["id"] != nil
    }
}

func jsonRPCRequest(in log: URL, method: String) async throws -> [String: Any] {
    await logged("a \(method) request", in: log) { try readJSONRPCRequest(in: $0, method: method) } ?? [:]
}

func flowAtomContent(_ notification: [String: Any]) -> String? {
    guard let params = notification["params"] as? [String: Any],
          let atom = params["atom"] as? [String: Any],
          let ops = atom["ops"] as? [[String: Any]] else {
        return nil
    }
    return ops.first?["content"] as? String
}

func makeExecutableShell(named name: String, body: String = "exit 0\n") throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("harn-vm-shell-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let shellURL = directory.appendingPathComponent(name)
    try ("#!/bin/sh\n" + body).write(to: shellURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: shellURL.path
    )
    return shellURL
}

final class CapturingVMDelegate: AgentDelegate {
    private struct State {
        var warnings: [String] = []
        var progresses: [AgentProgress] = []
        var reminders: [ReminderEntry] = []
        var deliveredInjectedMessages: [(messageId: String, content: String?)] = []
    }
    private let state = MutexBox(initialState: State())

    var warnings: [String] { state.withLock { $0.warnings } }
    var progresses: [AgentProgress] { state.withLock { $0.progresses } }
    var reminders: [ReminderEntry] { state.withLock { $0.reminders } }
    var deliveredInjectedMessages: [(messageId: String, content: String?)] {
        state.withLock { $0.deliveredInjectedMessages }
    }

    func agentDidReceiveWarning(_ message: String) { state.withLock { $0.warnings.append(message) } }
    func agentDidUpdateProgress(_ progress: AgentProgress) { state.withLock { $0.progresses.append(progress) } }
    func agentDidEmitReminder(_ reminder: ReminderEntry) { state.withLock { $0.reminders.append(reminder) } }
    func agentDidDeliverInjectedUserMessage(messageId: String, content: String?) {
        state.withLock { $0.deliveredInjectedMessages.append((messageId, content)) }
    }
    func agentDidComplete(summary: String?) {}
    func agentDidFail(error: String) {}
}

func packageRootURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

func makeScratchProject(
    pipelineSource: String,
    seedReadyMetadata: Bool
) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("harn-broken-\(UUID().uuidString)", isDirectory: true)
    let burinDir = root.appendingPathComponent(".burin", isDirectory: true)
    let pipelinesDir = burinDir.appendingPathComponent("pipelines", isDirectory: true)

    try FileManager.default.createDirectory(at: pipelinesDir, withIntermediateDirectories: true)
    try "print(\"ok\")\n".write(
        to: root.appendingPathComponent("main.swift"),
        atomically: true,
        encoding: .utf8
    )
    try pipelineSource.write(
        to: pipelinesDir.appendingPathComponent("auto.harn"),
        atomically: true,
        encoding: .utf8
    )

    if seedReadyMetadata {
        var store = DirectoryMetadataStore()
        var rootMetadata = DirectoryMetadata()
        rootMetadata.set(MetadataNamespace.classification, "readyState", .string("enriched"))
        store.entries[""] = rootMetadata
        let metadataURL = burinDir.appendingPathComponent(DirectoryMetadataStore.fileName)
        let data = try JSONEncoder().encode(store)
        try data.write(to: metadataURL)
    }

    return root
}

struct ProcessTimedOutError: Error, CustomStringConvertible {
    let timeout: Duration
    var description: String {
        "process did not exit within \(timeout) (killed by test harness)"
    }
}

func runProcess(
    executableURL: URL,
    arguments: [String],
    environment: [String: String],
    timeout: Duration = .seconds(60)
) throws -> TestProcessResult {
    let timeoutSeconds = TimeInterval(timeout.components.seconds)
    do {
        return try TestProcessRunner.run(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: packageRootURL(),
            environment: ProcessInfo.processInfo.environment.merging(environment) { _, new in new },
            timeout: timeoutSeconds
        )
    } catch TestProcessError.timedOut(_) {
        throw ProcessTimedOutError(timeout: timeout)
    } catch {
        throw error
    }
}
