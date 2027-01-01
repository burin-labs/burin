import AcceptanceSupport
@testable import BurinCore
import XCTest
@testable import BurinApp

/// A folder loses its trust while a reply runs in it, as when someone takes it
/// away in the terminal app. That is a second writer of the same file, so these
/// tests change the file and tell the app nothing.
@MainActor
final class FolderTrustTakenAwayTests: XCTestCase {
    /// Stands in for the program a reply runs in. It starts a command and a tool
    /// server, each in a session of its own and deaf to a polite stop, keeps
    /// asking for calls, and ignores being told to stop. It notes what it did in
    /// its own folder, and waits before it opens a session while `hold` is there.
    private struct StandIn {
        let folder: URL
        var script: URL { folder.appendingPathComponent("model.py") }

        init(in scratch: URL) throws {
            folder = scratch.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.model.write(to: script, atomically: true, encoding: .utf8)
        }

        /// The requests it got.
        var requests: [String] { read("requests.txt") }
        /// The command and the tool server.
        var programs: [Int32] { read("programs.txt").compactMap { Int32($0) } }
        var areProgramsGone: Bool { programs.allSatisfy { kill($0, 0) != 0 } }
        /// How much the command has written. It writes all the time.
        var output: Int { (try? Data(contentsOf: folder.appendingPathComponent("output.txt")).count) ?? 0 }

        func endPrograms() { programs.forEach { kill($0, SIGKILL) } }

        private func read(_ name: String) -> [String] {
            ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }

        private static let model = """
        import json, os, subprocess, sys, threading, time

        folder = os.path.dirname(os.path.abspath(__file__))

        def note(name, text):
            with open(os.path.join(folder, name), "a") as file:
                file.write(str(text) + "\\n")

        def send(message):
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}) + "\\n")
            sys.stdout.flush()

        def start(loop):
            program = subprocess.Popen(
                ["/bin/sh", "-c", "trap '' TERM HUP INT; while :; do " + loop + " sleep 0.05; done"],
                cwd=folder, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, start_new_session=True)
            threading.Thread(target=program.wait, daemon=True).start()
            note("programs.txt", program.pid)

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
            note("requests.txt", method)
            if method == "session/prompt":
                start("printf x >> output.txt;")
                start("")
                threading.Thread(target=keep_calling, args=(message["params"].get("messageId"),), daemon=True).start()
                continue
            while method == "session/new" and os.path.exists(os.path.join(folder, "hold")):
                time.sleep(0.05)
            result = {"sessionId": "test-session"} if method == "session/new" else {}
            if method == "initialize":
                result = {"agentCapabilities": {"promptCapabilities": {"delivery": {}}}}
            send({"id": message["id"], "result": result})
        """
    }

    /// A reply in one window.
    @MainActor
    private final class Reply {
        let manager = ConversationManager()
        let bridge: HarnVMBridge
        let standIn: StandIn
        private(set) var calls = 0
        private var prompt: Task<Void, Error>?

        init(in project: URL, scratch: URL) throws {
            standIn = try StandIn(in: scratch)
            let pipeline = standIn.folder.appendingPathComponent("test.harn")
            try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
            bridge = HarnAgentTurn(
                binaryPath: "/usr/bin/python3",
                config: HarnVMConfig(timeoutSeconds: 120, launchArgumentsPrefix: [standIn.script.path]),
                keepsRuntimeAlive: true
            ).bridge
            bridge.onRequest = { [weak self] _ in
                self?.count()
                return .object([:])
            }
            manager.isProcessing = true
            manager.activeVMBridge = bridge
            prompt = Task { [bridge] in
                try await bridge.start(pipelinePath: pipeline.path, task: "test", projectRoot: project.path)
            }
        }

        private func count() { calls += 1 }

        var output: Int { standIn.output }
        var toldWhy: Bool { manager.isToldWhy }

        func end() async {
            if bridge.isRunning { _ = bridge.signalActiveTurn(bridge.turnAdmission.currentID, signal: SIGKILL) }
            bridge.cancel()
            prompt?.cancel()
            _ = try? await prompt?.value
            standIn.endPrograms()
        }
    }

    /// Set once `setUp` has made sure that nothing real can be changed.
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
        // Also called when `setUp` refused. Then nothing here is the test's own.
        guard let scratch else { return }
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
        first.manager.tree.append(entry: ChatEntry(kind: .toolCall, text: "npm start &"), parentId: nil)

        terminal.setTrustLevel(.untrusted, forProjectRoot: project("one").path)
        try await expectStopped(first, second)
        XCTAssertTrue(other.standIn.programs.allSatisfy { kill($0, 0) == 0 }, "a program of another conversation ended")
        await expect("the window shows that the folder is not trusted") { window.workspaceTrustLevel == .untrusted }
        try await expectRunning(other)
        XCTAssertTrue(first.manager.isToldOfServers)
        XCTAssertFalse(second.manager.isToldOfServers, "it used no tools")
    }

    func testAFolderThatIsNoLongerRecordedIsNotTrusted() async throws {
        let forgotten = try await reply(in: "one")
        XCTAssertTrue(terminal.forget(projectRoot: project("one").path))
        try await expectStopped(forgotten)

        let (one, two) = (try await reply(in: "one", trusting: true), try await reply(in: "two"))
        try FileManager.default.removeItem(at: record)
        try await expectStopped(one, two)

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

    func testTakingTrustAwayStopsAReplyThatIsStillStarting() async throws {
        let (manager, standIn) = try await startableConversation()
        let hold = standIn.folder.appendingPathComponent("hold")
        try Data().write(to: hold)
        XCTAssertTrue(manager.startTurn("test", images: [], contentBlocks: []))
        await expect("the program of the reply runs", of: manager) { standIn.requests.contains("session/new") }

        terminal.setTrustLevel(.untrusted, forProjectRoot: project("one").path)
        await expect("the reply stops") { !manager.isProcessing }
        XCTAssertTrue(manager.isToldWhy)
        try FileManager.default.removeItem(at: hold)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(standIn.requests.contains("session/prompt"), "the reply began after all")
        XCTAssertEqual(standIn.programs, [])
    }

    func testTakingTrustAwayStopsAReplyBeforeItsProgramRuns() async throws {
        let (manager, standIn) = try await startableConversation()
        let (waiting, goOn) = (standIn.folder.appendingPathComponent("waiting"), standIn.folder.appendingPathComponent("go-on"))
        let hook = standIn.folder.appendingPathComponent("hook.sh")
        try "#!/bin/sh\ntouch '\(waiting.path)'\nwhile [ ! -e '\(goOn.path)' ]; do sleep 0.05; done\n"
            .write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let settings = project("one").appendingPathComponent(".burin/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        {"hooks": {"UserPromptSubmit": [{"hooks": [{"type": "command", "command": "\(hook.path)"}]}]}}
        """.write(to: settings, atomically: true, encoding: .utf8)
        HooksService.shared.loadHooks(projectRoot: project("one").path, workspaceTrust: .trusted)
        addTeardownBlock { @MainActor in HooksService.shared.loadHooks(projectRoot: "", workspaceTrust: .untrusted) }

        XCTAssertTrue(manager.startTurn("test", images: [], contentBlocks: []))
        await expect("the hook runs", of: manager) { FileManager.default.fileExists(atPath: waiting.path) }
        terminal.setTrustLevel(.untrusted, forProjectRoot: project("one").path)
        await expect("the reply stops") { !manager.isProcessing && !manager.admittingTurn }
        XCTAssertTrue(manager.isToldWhy)
        try Data().write(to: goOn)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(standIn.requests, [], "a program ran for a reply that was stopped")
    }

    // MARK: - Helpers

    /// A conversation whose replies run in a stand-in instead of Burin's own
    /// program, with no model behind it.
    private func startableConversation() async throws -> (ConversationManager, StandIn) {
        // The list of models comes from the real program, which needs a Mac that can confine it.
        // The stand-in replaces that program below.
        try SubprocessIntegrationTestSupport.requireOptIn()
        try await ProviderRegistry.shared.prepareDefaultSelection()
        let standIn = try StandIn(in: scratch)
        let program = standIn.folder.appendingPathComponent("burin")
        let real = HarnVMBridge.findBurinRuntimeBinary() ?? "/usr/bin/false"
        try """
        #!/bin/sh
        [ "$1" = acp-serve ] && exec /usr/bin/python3 '\(standIn.script.path)'
        exec '\(real)' "$@"
        """.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let previous = getenv(HarnVMBridge.burinRuntimeOverrideEnv).map { String(cString: $0) }
        setenv(HarnVMBridge.burinRuntimeOverrideEnv, program.path, 1)
        addTeardownBlock {
            if let previous { setenv(HarnVMBridge.burinRuntimeOverrideEnv, previous, 1) } else { unsetenv(HarnVMBridge.burinRuntimeOverrideEnv) }
        }
        let fixture = standIn.folder.appendingPathComponent("replies.jsonl")
        try #"{"id":"any","scope":"default","consume":"sticky","match":"*","text":"ok"}"#
            .write(to: fixture, atomically: true, encoding: .utf8)
        let manager = ConversationManager()
        manager.configure(apiKey: "", projectRoot: project("one").path)
        TestbenchRunSettingsStore.shared.configure(projectRoot: project("one").path)
        TestbenchRunSettingsStore.shared.setMockFixturePath(fixture.path)
        TestbenchRunSettingsStore.shared.setMode(.mock)
        await NotebookProbe.preserveModelSelection(in: self)
        try await NotebookProbe.selectOpenAIModel("gpt-6-luna", for: manager)
        addTeardownBlock { @MainActor in
            manager.cancelCurrentOperation()
            manager.workspaceRuntime.retire()
            standIn.endPrograms()
        }
        return (manager, standIn)
    }

    private func project(_ name: String) -> URL { scratch.appendingPathComponent(name) }

    private func reply(in name: String, trusting: Bool = false) async throws -> Reply {
        if trusting { terminal.setTrustLevel(.trusted, forProjectRoot: project(name).path) }
        let reply = try Reply(in: project(name), scratch: scratch)
        replies.append(reply)
        await expect("the reply runs a command and asks for calls") { reply.calls > 1 && reply.output > 1 }
        return reply
    }

    /// Nothing new starts, the command ends, and the person sees why.
    private func expectStopped(_ replies: Reply..., line: UInt = #line) async throws {
        await expect("the reply stops", line: line) { replies.allSatisfy { !$0.manager.isProcessing } }
        let calls = replies.map(\.calls)
        await expect("its command and tool server end", within: 2, line: line) {
            replies.allSatisfy(\.standIn.areProgramsGone)
        }
        // Burin gives a reply that ignores the stop a few seconds.
        XCTAssertTrue(replies.allSatisfy(\.bridge.isRunning), "they ended only because the reply did", line: line)
        await expect("the reply's own program ends", line: line) { replies.allSatisfy { !$0.bridge.isRunning } }
        let output = replies.map(\.output)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(replies.map(\.output), output, "a command went on", line: line)
        XCTAssertEqual(replies.map(\.calls), calls, "a call was answered after the stop", line: line)
        for reply in replies {
            XCTAssertTrue(reply.toldWhy, "nobody is told why", line: line)
            XCTAssertEqual(reply.standIn.programs.count, 2, line: line)
        }
    }

    private func expectRunning(_ reply: Reply, line: UInt = #line) async throws {
        try await Task.sleep(for: .seconds(1))
        let (calls, output) = (reply.calls, reply.output)
        await expect("the reply goes on", line: line) { reply.calls > calls && reply.output > output }
        XCTAssertTrue(reply.manager.isProcessing, line: line)
        XCTAssertFalse(reply.toldWhy, line: line)
    }

    private func expect(
        _ what: String, of manager: ConversationManager? = nil, within seconds: TimeInterval = 30,
        line: UInt = #line, _ isTrue: () -> Bool
    ) async {
        let end = Date().addingTimeInterval(seconds)
        while !isTrue(), Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
        let said = manager.map { ": \($0.entries.map(\.text)), working: \($0.isProcessing || $0.admittingTurn)" } ?? ""
        XCTAssertTrue(isTrue(), what + said, line: line)
    }
}

private extension ConversationManager {
    var isToldOfServers: Bool { entries.contains { $0.text.contains("may still be running") } }
    var isToldWhy: Bool { entries.contains { $0.text.contains("no longer trusted") } }
}
