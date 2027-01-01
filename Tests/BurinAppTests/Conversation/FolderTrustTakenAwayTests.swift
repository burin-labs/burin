@testable import BurinCore
import XCTest
@testable import BurinApp

/// A folder loses its trust while a reply runs in it, as when someone takes it
/// away in the terminal app. That is a second writer of the same file, so these
/// tests change the file and tell the app nothing.
@MainActor
final class FolderTrustTakenAwayTests: XCTestCase {
    /// A reply in one window. Its model keeps asking for calls, has a command
    /// running, and ignores being told to stop.
    @MainActor
    private final class Reply {
        let manager = ConversationManager()
        let bridge: HarnVMBridge
        let command: URL
        private(set) var calls = 0
        private var prompt: Task<Void, Error>?

        init(in project: URL, scratch: URL) throws {
            let folder = scratch.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            command = folder.appendingPathComponent("command.txt")
            let (script, pipeline) = (folder.appendingPathComponent("model.py"), folder.appendingPathComponent("test.harn"))
            try Self.model.write(to: script, atomically: true, encoding: .utf8)
            try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
            bridge = HarnAgentTurn(
                binaryPath: "/usr/bin/python3",
                config: HarnVMConfig(
                    timeoutSeconds: 120, launchArgumentsPrefix: [script.path],
                    extraEnvironment: ["BURIN_TEST_COMMAND_OUTPUT": command.path]
                ),
                keepsRuntimeAlive: true
            ).bridge
            bridge.onRequest = { [weak self] _ in
                await self?.count()
                return .object([:])
            }
            manager.isProcessing = true
            manager.activeVMBridge = bridge
            prompt = Task { [bridge] in
                try await bridge.start(pipelinePath: pipeline.path, task: "test", projectRoot: project.path)
            }
        }

        private func count() { calls += 1 }

        /// How much the command has written. It writes all the time.
        var output: Int { (try? Data(contentsOf: command).count) ?? 0 }

        var toldWhy: Bool { manager.entries.contains { $0.text.contains("no longer trusted") } }

        func end() async {
            if bridge.isRunning { _ = bridge.signalActiveTurn(bridge.turnAdmission.currentID, signal: SIGKILL) }
            bridge.cancel()
            prompt?.cancel()
            _ = try? await prompt?.value
        }

        private static let model = """
        import json, os, subprocess, sys, threading, time

        def send(message):
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}) + "\\n")
            sys.stdout.flush()

        def keep_calling(correlation):
            number = 1000
            while True:
                number += 1
                send({"id": number, "method": "host/call", "params": {
                    "sessionId": "test-session", "promptCorrelation": {"messageId": correlation}, "name": "next_call"}})
                time.sleep(0.1)

        for line in sys.stdin:
            message = json.loads(line)
            method = message.get("method")
            if method is None or "id" not in message:
                continue
            if method == "session/prompt":
                subprocess.Popen(["/bin/sh", "-c", 'while :; do printf x >> "$BURIN_TEST_COMMAND_OUTPUT"; sleep 0.05; done'])
                threading.Thread(target=keep_calling, args=(message["params"].get("messageId"),), daemon=True).start()
                continue
            result = {"sessionId": "test-session"} if method == "session/new" else {}
            if method == "initialize":
                result = {"agentCapabilities": {"promptCapabilities": {"delivery": {}}}}
            send({"id": message["id"], "result": result})
        """
    }

    private var scratch: URL!
    private var replies: [Reply] = []
    private let record = URL(fileURLWithPath: WorkspaceTrustStore.shared.path)
    /// As the terminal app has one of its own.
    private let terminal = WorkspaceTrustStore(filePath: WorkspaceTrustStore.shared.path)

    override func setUp() async throws {
        guard record.path.hasPrefix(NSTemporaryDirectory()) else {
            throw NSError(domain: "a test would change the real record of trusted folders", code: 1)
        }
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderTrust-\(UUID().uuidString)").resolvingSymlinksInPath()
        for name in ["one", "two"] {
            let project = scratch.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            terminal.setTrustLevel(.trusted, forProjectRoot: project.path)
        }
    }

    override func tearDown() async throws {
        for reply in replies { await reply.end() }
        replies = []
        try? FileManager.default.removeItem(at: record)
        try? FileManager.default.removeItem(at: scratch)
    }

    func testTakingTrustAwayStopsTheReplyInEveryWindowOfTheFolder() async throws {
        let (first, second, other) = (try await reply(in: "one"), try await reply(in: "one"), try await reply(in: "two"))
        let window = FileSystemModel()
        XCTAssertTrue(window.openFolder(at: project("one").path))
        XCTAssertEqual(window.workspaceTrustLevel, .trusted)

        terminal.setTrustLevel(.untrusted, forProjectRoot: project("one").path)
        for reply in [first, second] { try await expectStopped(reply) }
        await expect("the window shows that the folder is not trusted") { window.workspaceTrustLevel == .untrusted }
        try await expectRunning(other)
    }

    func testAFolderThatIsNoLongerRecordedIsNotTrusted() async throws {
        let forgotten = try await reply(in: "one")
        XCTAssertTrue(terminal.forget(projectRoot: project("one").path))
        try await expectStopped(forgotten)

        let (one, two) = (try await reply(in: "one", trusting: true), try await reply(in: "two"))
        try FileManager.default.removeItem(at: record)
        for reply in [one, two] { try await expectStopped(reply) }

        // The file is a new one now, and is still watched.
        let later = try await reply(in: "two", trusting: true)
        terminal.setTrustLevel(.untrusted, forProjectRoot: project("two").path)
        try await expectStopped(later)
    }

    func testAnUnreadableRecordIsReadAgainBeforeItCounts() async throws {
        let reply = try await reply(in: "one")
        let whole = try Data(contentsOf: record)
        try whole.prefix(whole.count / 2).write(to: record)
        try await Task.sleep(for: .milliseconds(100))
        try whole.write(to: record)
        try await expectRunning(reply)

        try whole.prefix(whole.count / 2).write(to: record)
        try await expectStopped(reply)
    }

    func testAFolderThatGainsTrustStopsNothing() async throws {
        terminal.setTrustLevel(.untrusted, forProjectRoot: project("one").path)
        let reply = try await reply(in: "one")
        terminal.setTrustLevel(.trusted, forProjectRoot: project("one").path)
        try await expectRunning(reply)
        XCTAssertNil(reply.bridge.trustedWorkspaceRoot.withLock { $0 }, "the reply gained access while it ran")
    }

    // MARK: - Helpers

    private func project(_ name: String) -> URL { scratch.appendingPathComponent(name) }

    private func reply(in name: String, trusting: Bool = false) async throws -> Reply {
        if trusting { terminal.setTrustLevel(.trusted, forProjectRoot: project(name).path) }
        let reply = try Reply(in: project(name), scratch: scratch)
        replies.append(reply)
        await expect("the reply runs a command and asks for calls") { reply.calls > 1 && reply.output > 1 }
        return reply
    }

    /// Nothing new starts, the command ends, and the person sees why.
    private func expectStopped(_ reply: Reply, line: UInt = #line) async throws {
        await expect("the reply stops", line: line) { !reply.manager.isProcessing }
        XCTAssertTrue(reply.toldWhy, "nobody is told why", line: line)
        let calls = reply.calls
        // Burin gives a reply that ignores the stop a few seconds.
        await expect("its command ends", line: line) { !reply.bridge.isRunning }
        let output = reply.output
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(reply.output, output, "the command went on", line: line)
        XCTAssertEqual(reply.calls, calls, "a call was answered after the stop", line: line)
    }

    private func expectRunning(_ reply: Reply, line: UInt = #line) async throws {
        try await Task.sleep(for: .seconds(1))
        let (calls, output) = (reply.calls, reply.output)
        await expect("the reply goes on", line: line) { reply.calls > calls && reply.output > output }
        XCTAssertTrue(reply.manager.isProcessing, line: line)
        XCTAssertFalse(reply.toldWhy, line: line)
    }

    private func expect(_ what: String, line: UInt = #line, _ isTrue: () -> Bool) async {
        let end = Date().addingTimeInterval(30)
        while !isTrue(), Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(isTrue(), what, line: line)
    }
}
