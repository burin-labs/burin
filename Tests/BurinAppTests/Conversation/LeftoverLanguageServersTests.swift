import AcceptanceSupport
import XCTest
@testable import BurinCore
@testable import BurinApp

/// A project whose files belong to a stand-in language server. The stand-in
/// notes its process number when it starts, so what is left over is counted by
/// number and not by name.
@MainActor
private final class StandInLanguageServer {
    let project: URL
    private let folder: URL
    private var source: URL { project.appendingPathComponent("main.vendor") }

    init(in project: URL) throws {
        self.project = project
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("stand-in-\(UUID().uuidString)")
        for needed in [folder, project.appendingPathComponent(".burin")] {
            try FileManager.default.createDirectory(at: needed, withIntermediateDirectories: true)
        }
        let server = folder.appendingPathComponent("server.py")
        try Self.script.write(to: server, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        try "func greet() {}\n".write(to: source, atomically: true, encoding: .utf8)
        try JSONEncoder().encode([LSPLanguageConfig(
            languageId: "vendor", serverName: "Stand-in", candidates: [.init(server.path)],
            arguments: [], fileExtensions: ["vendor"]
        )]).write(to: project.appendingPathComponent(".burin/lsp-servers.json"))
        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project.path))
    }

    /// A turn may use a language server only while the editor has one.
    func openInEditor() async throws {
        LSPManager.shared.configure(projectRoot: project.path)
        await LSPManager.shared.openDocument(path: source.path, content: "func greet() {}\n")
        XCTAssertEqual(started.count, 1)
        XCTAssertEqual(LSPManager.shared.activeServers["vendor"], true)
    }

    func close() {
        LSPManager.shared.stopAll()
        Task { await LSPManager.shared.closeDocument(path: source.path) }
        running.forEach { kill($0, SIGKILL) }
        try? FileManager.default.removeItem(at: folder)
    }

    var started: [Int32] { lines("started.txt").compactMap { Int32($0) } }
    var running: [Int32] { started.filter { kill($0, 0) == 0 } }
    var held: [String] { lines("held.txt") }

    /// Waits for servers to end, and says how many are left.
    func left(expecting count: Int) async -> Int {
        let deadline = Date().addingTimeInterval(20)
        while running.count != count, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        return running.count
    }

    /// The server waits with its answer to `request` until `letGo`.
    func hold(_ request: String) throws { try Data().write(to: folder.appendingPathComponent(request)) }
    func letGo(_ request: String) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(request)) }

    /// A scripted reply that looks up references once. A new file for each turn,
    /// so that no turn goes on with the script of the one before.
    func reply(_ text: String) throws -> URL {
        let lookup: [String: Any] = ["symbol": "greet", "path": "main.vendor", "line": 1, "col": 6]
        let rows: [[String: Any]] = [
            ["schemaVersion": 1, "strictScopes": false],
            ["id": "other", "scope": "default", "consume": "sticky", "match": "*", "text": "ok"],
            ["id": "judge", "scope": "completion.judge", "consume": "sticky", "match": "*",
             "text": #"{"verdict":"done","detail":"Checked."}"#],
            ["id": "lookup", "scope": "agent.main", "consume": "once", "match": "*", "text": "Looking.",
             "tool_calls": [["name": "find_references", "arguments": lookup]]],
            ["id": "reply", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "\(text)\n\n##DONE##"]
        ]
        let file = folder.appendingPathComponent("\(UUID().uuidString).jsonl")
        var script = Data()
        for row in rows { script += try JSONSerialization.data(withJSONObject: row) + Data("\n".utf8) }
        try script.write(to: file)
        return file
    }

    private func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    private static let script = """
    #!/usr/bin/env python3
    import json, os, sys, time

    folder = os.path.dirname(os.path.abspath(__file__))

    def note(name, text):
        with open(os.path.join(folder, name), "a") as file:
            file.write(str(text) + "\\n")

    note("started.txt", os.getpid())
    while True:
        length = 0
        while True:
            line = sys.stdin.buffer.readline()
            if not line:
                sys.exit()
            if not line.strip():
                break
            if line.lower().startswith(b"content-length:"):
                length = int(line.split(b":")[1])
        message = json.loads(sys.stdin.buffer.read(length))
        method = message.get("method", "")
        if method == "exit":
            sys.exit()
        if "id" not in message:
            continue
        hold = os.path.join(folder, method.split("/")[-1])
        if os.path.exists(hold):
            note("held.txt", method.split("/")[-1])
        while os.path.exists(hold):
            time.sleep(0.02)
        result = {"capabilities": {}} if method == "initialize" else None
        body = json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}).encode()
        sys.stdout.buffer.write(b"Content-Length: %d\\r\\n\\r\\n" % len(body) + body)
        sys.stdout.buffer.flush()
    """
}

@MainActor
final class LeftoverLanguageServersTests: XCTestCase {
    /// The environment and the host are built as for a turn, without the Harn
    /// process. Real turns are below.
    func testNoServerOutlivesItsTurn() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("leftover-servers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let next = root.appendingPathComponent("next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let standIn = try StandInLanguageServer(in: root.appendingPathComponent("project"))
        defer { standIn.close() }
        try await standIn.openInEditor()
        let suite = "LeftoverServers-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let manager = ConversationManager(
            defaults: try XCTUnwrap(TestUserDefaults.suite(suite)), workspaceSideEffectsEnabled: false
        )
        manager.configure(apiKey: "", projectRoot: standIn.project.path)

        for turn in 1...3 {
            await lookUpTwice(for: manager)
            XCTAssertEqual(standIn.started.count, 1 + turn, "one server for a turn, however often it asks")
        }
        let left = await standIn.left(expecting: 1)
        XCTAssertEqual(left, 1, "only the editor's server is left after three turns")

        LSPManager.shared.configure(projectRoot: next.path)
        let leftAfterSwitch = await standIn.left(expecting: 0)
        XCTAssertEqual(leftAfterSwitch, 0, "the editor's server ends with its project")
    }

    private func lookUpTwice(for manager: ConversationManager) async {
        let delegate = MinimalAgentDelegate()
        let host = HarnHostServer(
            context: AgentContext(projectRoot: manager.projectRoot, task: "test"),
            environment: IDEAgentEnvironment(from: manager),
            delegate: delegate, pipelineBridge: HarnPipelineBridge(agentDelegate: delegate)
        )
        for _ in 1...2 {
            let answer = await host.handleLSPRequest(
                method: "references", params: .object(["path": .string("main.vendor"), "line": .int(1), "col": .int(6)])
            )
            XCTAssertEqual(answer.objectValue?["success"]?.boolValue, true)
        }
    }
}

// MARK: - Real turns

extension TwoProjectsTests {
    func testNoLanguageServerOutlivesARealTurn() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha")
        let standIn = try StandInLanguageServer(in: pane.folder)
        defer { standIn.close() }
        try await standIn.openInEditor()

        for turn in 1...3 {
            try startLookup("Question \(turn)", in: pane, with: standIn)
            try await waitUntil("turn \(turn) to end") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
            XCTAssertEqual(standIn.started.count, 1 + turn, "the turn must have asked a server")
        }
        let left = await standIn.left(expecting: 1)
        XCTAssertEqual(left, 1, "only the editor's server is left after three turns")
    }

    /// Stop can come while the server still starts, or while it looks.
    func testNoLanguageServerOutlivesAStoppedTurn() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha")
        let standIn = try StandInLanguageServer(in: pane.folder)
        defer { standIn.close() }
        try await standIn.openInEditor()

        for (number, request) in ["initialize", "references"].enumerated() {
            try standIn.hold(request)
            try startLookup("Question about \(request)", in: pane, with: standIn)
            try await waitUntil("the server to get \(request)") { standIn.held.last == request }
            XCTAssertEqual(standIn.started.count, 2 + number)
            pane.manager.cancelCurrentOperation()
            try await waitUntil("the turn to stop") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
            try standIn.letGo(request)
            let left = await standIn.left(expecting: 1)
            XCTAssertEqual(left, 1, "only the editor's server is left after a stop during \(request)")
        }
    }

    private func startLookup(_ question: String, in pane: Pane, with standIn: StandInLanguageServer) throws {
        let settings = TestbenchRunSettingsStore.shared
        settings.configure(projectRoot: pane.manager.projectRoot)
        settings.setMockFixturePath(try standIn.reply(Self.reply).path)
        settings.setMode(.mock)
        XCTAssertTrue(pane.manager.startTurn(question, images: [], contentBlocks: []))
    }
}
