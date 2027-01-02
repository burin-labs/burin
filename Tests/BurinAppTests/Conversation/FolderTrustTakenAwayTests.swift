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

        /// Makes it ask for one more thing, and say when the answer came.
        func ask(_ method: String, _ params: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
                .write(to: folder.appendingPathComponent("ask.json"), options: .atomic)
        }
        var hasAsked: Bool { !read("asked.txt").isEmpty }
        var hasAnswer: Bool { !read("answered.txt").isEmpty }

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
                ["/bin/sh", "-c", "trap '' TERM HUP INT; while \(StandInProgram.testIsRunning); do " + loop + " sleep 0.05; done"],
                cwd=folder, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, start_new_session=True)
            threading.Thread(target=program.wait, daemon=True).start()
            note("programs.txt", program.pid)

        def keep_calling(correlation):
            number = 1000
            while True:
                number += 1
                send({"id": number, "method": "host/call", "params": {
                    "sessionId": "test-session", "promptCorrelation": {"messageId": correlation}, "name": "next_call"}})
                ask = os.path.join(folder, "ask.json")
                if os.path.exists(ask):
                    with open(ask) as file:
                        request = json.load(file)
                    os.remove(ask)
                    request["params"].update({
                        "sessionId": "test-session", "promptCorrelation": {"messageId": correlation}})
                    send({"id": 1, **request})
                    note("asked.txt", 1)
                time.sleep(0.1)

        for line in sys.stdin:
            message = json.loads(line)
            method = message.get("method")
            if method is None and message.get("id") == 1:
                note("answered.txt", 1)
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
        private var host: HarnHostServer?

        /// With `files`, what the program asks for is done as in a real reply.
        init(in project: URL, scratch: URL, files: CoreToolExecutor? = nil) throws {
            standIn = try StandIn(in: scratch)
            let pipeline = standIn.folder.appendingPathComponent("test.harn")
            try "pipeline test() { }\n".write(to: pipeline, atomically: true, encoding: .utf8)
            bridge = HarnAgentTurn(
                binaryPath: "/usr/bin/python3",
                config: HarnVMConfig(timeoutSeconds: 120, launchArgumentsPrefix: [standIn.script.path]),
                keepsRuntimeAlive: true
            ).bridge
            if let files {
                let host = HarnHostServer(
                    context: AgentContext(projectRoot: project.path, task: "test"),
                    environment: IDEAgentEnvironment(projectRoot: project.path, toolExecutor: files),
                    delegate: MinimalAgentDelegate(), pipelineBridge: HarnPipelineBridge(agentDelegate: nil)
                )
                host.attach(to: bridge)
                manager.runtimeState.activeTranscriptHost = host
                self.host = host
            }
            // As in the app, nothing but a host that needs it waits for the main thread.
            nonisolated(unsafe) let real = bridge.onRequest
            bridge.onRequest = { @Sendable [weak self] request in
                if let real, request.params?.objectValue?["name"]?.stringValue != "next_call" { return try await real(request) }
                return try await self?.answer() ?? .null
            }
            manager.isProcessing = true
            manager.activeVMBridge = bridge
            prompt = Task { [bridge] in
                try await bridge.start(pipelinePath: pipeline.path, task: "test", projectRoot: project.path)
            }
        }

        /// Like a real host, it asks again when it gets to the call.
        private func answer() throws -> ACPValue {
            guard HostRequest.refusal == nil else { throw HarnVMError.cancelled }
            calls += 1
            return .object([:])
        }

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

    /// Another change of a file, which takes its time.
    private final class SlowWrite: Sendable {
        private let (begun, goOn) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))

        init() {
            DispatchQueue.global().async { [begun, goOn] in
                CoreToolExecutor.fileMutationLock.withLock { _ in
                    begun.signal()
                    _ = goOn.wait(timeout: .now() + 60)
                }
            }
            begun.wait()
        }

        func finish() { goOn.signal() }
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

    func testTighterPrivacyStopsEveryReplyAndLooserPrivacyWaitsForTheNextTurn() async throws {
        let path = PrivacyProfile.configPath()
        XCTAssertTrue(path.hasPrefix(NSTemporaryDirectory()))
        guard path.hasPrefix(NSTemporaryDirectory()) else { return }
        let original = try? Data(contentsOf: URL(fileURLWithPath: path))
        defer {
            if let original {
                try? original.write(to: URL(fileURLWithPath: path), options: .atomic)
            } else {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        try PrivacyProfile.update { $0 = PrivacyProfile(inferenceReach: .hostedOpenWeight, allowTrainingDiscounts: true) }
        let first = try await reply(in: "one")
        try PrivacyProfile.update { $0.inferenceReach = .anyHosted }
        try await expectRunning(first)
        let second = try await reply(in: "two")
        try PrivacyProfile.update { $0.inferenceReach = .hostedOpenWeight }
        await expect("the reply with the wider limit stops", within: 2) { !second.manager.isProcessing }
        XCTAssertTrue(first.manager.isProcessing)
        XCTAssertEqual(second.manager.entries.filter { $0.text.contains("privacy settings changed") }.count, 1)
        await expect("the second reply's tools stop", within: 2) { second.standIn.areProgramsGone }
        try PrivacyProfile.update { $0.allowTrainingDiscounts = false }
        await expect("the first reply stops after discounts are turned off", within: 2) { !first.manager.isProcessing }
        XCTAssertEqual(first.manager.entries.filter { $0.text.contains("privacy settings changed") }.count, 1)
        await expect("the first reply's tools stop", within: 2) { first.standIn.areProgramsGone }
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
        try "#!/bin/sh\ntrap '' TERM HUP INT\necho $$ > '\(waiting.path)'\nwhile [ ! -e '\(goOn.path)' ] && \(StandInProgram.testIsRunning); do sleep 0.05; done\n"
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
        var running: Int32?
        await expect("the hook runs", of: manager) {
            running = (try? String(contentsOf: waiting, encoding: .utf8)).flatMap { Int32($0.dropLast()) }
            return running != nil
        }
        terminal.setTrustLevel(.untrusted, forProjectRoot: project("one").path)
        await expect("the reply stops") { !manager.isProcessing && !manager.admittingTurn }
        XCTAssertTrue(manager.isToldWhy)
        if let running { await expect("the hook ends", within: 2) { kill(running, 0) != 0 } }
        try Data().write(to: goOn)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(standIn.requests, [], "a program ran for a reply that was stopped")
    }

    /// The program asked before the stop, and its turn comes after it.
    func testAChangeThatWaitedIsNotMadeAfterTheStop() async throws {
        let calls: [(String, [String: Any])] = [
            ("fs/write_text_file", ["path": "sub/new.txt", "content": "text"]),
            ("host/call", ["name": "workspace.write_text", "args": ["path": "old.txt", "content": "changed"]]),
            ("host/call", ["name": "workspace.delete", "args": ["path": "old.txt"]]),
            ("host/call", ["name": "workspace.move", "args": ["path": "old.txt", "new_path": "new.txt"]]),
            ("host/call", ["name": "workspace.create_directory", "args": ["path": "sub"]])
        ]
        for (method, params) in calls {
            try await expectNoChange(after: method, params) { reply in
                self.terminal.setTrustLevel(.untrusted, forProjectRoot: self.project("one").path)
                await self.expect("the reply stops") { !reply.manager.isProcessing }
            }
        }
        // The Stop button, which another reply and a closing window use as well.
        for (method, params) in calls {
            try await expectNoChange(after: method, params) { $0.manager.cancelCurrentOperation() }
        }
    }

    private func expectNoChange(
        after method: String, _ params: [String: Any], when stop: @MainActor (Reply) async -> Void
    ) async throws {
        let folder = project("one")
        try "text".write(to: folder.appendingPathComponent("old.txt"), atomically: true, encoding: .utf8)
        let files = CoreToolExecutor(projectRoot: folder.path)
        files.trashHandler = { try FileManager.default.removeItem(at: $0); return nil }
        let reply = try await reply(in: "one", trusting: true, files: files)
        let before = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
        let told = MutexBox(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: .agentFilesChanged, object: nil, queue: nil) { _ in
            told.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let other = SlowWrite()
        try reply.standIn.ask(method, params)
        await expect("the call comes") { reply.standIn.hasAsked }
        try await Task.sleep(for: .milliseconds(300))
        await stop(reply)
        let said = reply.manager.entries.map(\.text)
        other.finish()
        await expect("the call is answered: \(method)") { reply.standIn.hasAnswer || !reply.bridge.isRunning }

        let what = "\(method) \(params) after the stop"
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted(), before, what)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("old.txt"), encoding: .utf8), "text", what)
        XCTAssertEqual(files.changedFiles.map(\.path), [], what)
        XCTAssertEqual(told.withLock { $0 }, 0, "the app was told of a change: \(what)")
        XCTAssertEqual(reply.manager.entries.map(\.text), said, what)
        await reply.end()
    }

    /// A hook is started from the main thread, which may be busy when the call comes.
    func testACallThatWaitedForTheMainThreadStartsNoCommand() async throws {
        let ran = project("one").appendingPathComponent("ran")
        let settings = project("one").appendingPathComponent(".burin/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        {"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "touch '\(ran.path)'"}]}]}}
        """.write(to: settings, atomically: true, encoding: .utf8)
        HooksService.shared.loadHooks(projectRoot: project("one").path, workspaceTrust: .trusted)
        addTeardownBlock { @MainActor in HooksService.shared.loadHooks(projectRoot: "", workspaceTrust: .untrusted) }
        let call: [String: Any] = ["name": "runtime.execute_hook", "args": ["event": "PreToolUse", "tool_name": "run"]]

        let first = try await reply(in: "one", files: CoreToolExecutor(projectRoot: project("one").path))
        try first.standIn.ask("host/call", call)
        await expect("the hook runs in a reply") { FileManager.default.fileExists(atPath: ran.path) }
        try FileManager.default.removeItem(at: ran)

        let second = try await reply(in: "one", files: CoreToolExecutor(projectRoot: project("one").path))
        try second.standIn.ask("host/call", call)
        keepMainThreadBusy(for: 1) { second.standIn.hasAsked }
        terminal.setTrustLevel(.untrusted, forProjectRoot: project("one").path)
        XCTAssertTrue(second.manager.stopIfTrustWasTakenAway())
        await expect("the call is answered") { second.standIn.hasAnswer || !second.bridge.isRunning }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path), "a command was started after the stop")
    }

    // MARK: - Helpers

    private func keepMainThreadBusy(for seconds: TimeInterval, after isTrue: () -> Bool) {
        let end = Date().addingTimeInterval(30)
        while !isTrue(), Date() < end { Thread.sleep(forTimeInterval: 0.01) }
        Thread.sleep(forTimeInterval: seconds)
    }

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

    private func reply(in name: String, trusting: Bool = false, files: CoreToolExecutor? = nil) async throws -> Reply {
        if trusting { terminal.setTrustLevel(.trusted, forProjectRoot: project(name).path) }
        let reply = try Reply(in: project(name), scratch: scratch, files: files)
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
