import AcceptanceSupport
import AppKit
@testable import BurinCore
import XCTest
@testable import BurinApp

/// The question about the GitHub login is open and the person leaves it. While
/// it is open the program reads on for an answer only, so nothing the app sends
/// can end it.
@MainActor
final class GitHubLoginQuestionStopTests: XCTestCase {
    /// Asks when a chat opens, and notes what it is sent from then on. It does
    /// not leave by itself when its input closes.
    private static let program = """
    import json, sys, time
    notes = open(sys.argv[1], "a")
    for line in sys.stdin:
        message = json.loads(line)
        if message.get("method") == "session/new":
            print(json.dumps({"jsonrpc": "2.0", "id": "burin-github-login",
                "method": "burin/githubLoginQuestion", "params": {}}), flush=True)
            for answer in sys.stdin:
                notes.write(answer)
                notes.flush()
            time.sleep(60)
        elif "id" in message:
            print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": {}}), flush=True)
    """

    func testStopTakesTheQuestionAwayAndEndsTheProgram() async throws {
        try await leaveTheQuestion { $0.cancelCurrentOperation() }
    }

    func testClosingTheChatTakesTheQuestionAwayAndEndsTheProgram() async throws {
        let defaults = try XCTUnwrap(TestUserDefaults.suite("GitHubLoginQuestionStopTests-\(UUID().uuidString)"))
        try await leaveTheQuestion { manager in
            let workspace = AgentPaneWorkspace(
                primaryConversation: ConversationManager(defaults: defaults), defaults: defaults
            )
            let pane = AgentPaneSession(title: "Agent 2", conversation: manager)
            workspace.appendPane(pane)
            workspace.closePane(pane.id)
        }
    }

    func testClosingTheWindowTakesTheQuestionAwayAndEndsTheProgram() async throws {
        // Never shown.
        let window = NSWindow()
        window.isReleasedWhenClosed = false
        try await leaveTheQuestion { manager in
            manager.sessionInputs.bind(to: window)
            NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        }
    }

    /// The program says so while it answers a message. A chat that has gone on
    /// to another program doesn't show it.
    func testAChatSaysThatTheLoginWasUsed() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-login-used-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (script, pipeline) = (folder.appendingPathComponent("program.py"), folder.appendingPathComponent("test.harn"))
        try """
        import json, sys
        def send(message):
            print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)
        results = {"session/new": {"sessionId": "test"}, "session/prompt": {"stopReason": "end_turn"}}
        for line in sys.stdin:
            message = json.loads(line)
            method = message.get("method")
            if method == "session/prompt":
                send({"method": "$/githubLoginUsed", "params": {}})
            if "id" in message:
                send({"id": message["id"], "result": results.get(method, {})})
        """.write(to: script, atomically: true, encoding: .utf8)
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)

        for isCurrent in [true, false] {
            let manager = ConversationManager()
            let bridge = HarnAgentTurn(
                binaryPath: "/usr/bin/python3",
                config: HarnVMConfig(turnLifetime: .interactive, launchArgumentsPrefix: [script.path]),
                keepsRuntimeAlive: true
            ).bridge
            let environment = IDEAgentEnvironment(from: manager)
            let host = HarnHostServer(
                context: AgentContext(projectRoot: folder.path, task: "test"), environment: environment,
                delegate: MinimalAgentDelegate(), pipelineBridge: HarnPipelineBridge(agentDelegate: nil)
            )
            let generation = UUID()
            manager.activeVMGeneration = isCurrent ? generation : UUID()
            manager.wireAgentLoopHostEvents(host, vmBridge: bridge, environment: environment, generation: generation)

            _ = try await bridge.start(pipelinePath: pipeline.path, task: "test", projectRoot: folder.path)
            func lines() -> [String] { manager.entries.filter { $0.origin == .system }.map(\.text) }
            if isCurrent { await TestWait.until("the line") { !lines().isEmpty } }
            XCTAssertEqual(lines(), isCurrent ? ["GitHub access used your gh login"] : [])
            bridge.close()
        }
    }

    private func leaveTheQuestion(by leaving: (ConversationManager) -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-login-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (script, notes) = (folder.appendingPathComponent("program.py"), folder.appendingPathComponent("notes.txt"))
        let pipeline = folder.appendingPathComponent("test.harn")
        try Self.program.write(to: script, atomically: true, encoding: .utf8)
        try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)

        let manager = ConversationManager()
        let bridge = HarnAgentTurn(
            binaryPath: "/usr/bin/python3",
            config: HarnVMConfig(
                turnLifetime: .interactive, launchArgumentsPrefix: [script.path, notes.path]
            ),
            keepsRuntimeAlive: true
        ).bridge
        bridge.onRequest = { @Sendable [weak manager] _ in
            let answer = await manager?.requestPlannerQuestion(AgentQuestionRequest(
                question: "Use it?", type: "approval", options: ["Allow", "Not now"], yesOptions: ["Allow"]
            ))
            return (answer ?? nil).map(ACPValue.string) ?? .null
        }
        manager.isProcessing = true
        manager.activeVMBridge = bridge
        let reply = Task {
            try await bridge.start(pipelinePath: pipeline.path, task: "test", projectRoot: folder.path)
        }
        await TestWait.until("the question") { manager.pendingPlannerQuestion != nil }
        XCTAssertTrue(bridge.isRunning)

        leaving(manager)

        await TestWait.until("the question gone and the program ended", limit: 3) {
            manager.pendingPlannerQuestion == nil && !bridge.isRunning
        }
        if case .success = await reply.result { XCTFail("the chat opened") }
        let sent = (try? String(contentsOf: notes, encoding: .utf8)) ?? ""
        XCTAssertFalse(sent.contains("Allow") || sent.contains("Not now"), sent)
    }
}
