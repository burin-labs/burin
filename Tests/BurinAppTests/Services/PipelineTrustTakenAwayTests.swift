import AcceptanceSupport
@testable import BurinCore
import XCTest
@testable import BurinApp

/// A folder loses its trust while Burin runs a pipeline in it for a feature of
/// its own, such as a review or an edit in one file.
@MainActor
final class PipelineTrustTakenAwayTests: XCTestCase {
    /// Stands in for the program that runs the pipeline. It starts a command that
    /// writes all the time, and ignores being told to stop. Once `ask` is there, it
    /// asks for a change. Once `finish` is there, it gives its result.
    private static let model = """
    #!/usr/bin/python3
    import json, os, signal, subprocess, sys, threading, time

    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    folder = os.environ["BURIN_TEST_FOLDER"]

    def path(name):
        return os.path.join(folder, name)

    def note(name, text):
        with open(path(name), "a") as file:
            file.write(str(text) + "\\n")

    def send(message):
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}) + "\\n")
        sys.stdout.flush()

    def wait(name):
        while not os.path.exists(path(name)):
            time.sleep(0.02)

    def work(request):
        wait("ask")
        send({"id": 1, "method": "fs/write_text_file", "params": {
            "sessionId": "test", "path": os.path.join(os.environ["BURIN_TEST_PROJECT"], "late.txt"), "content": "text"}})
        note("asked.txt", 1)
        wait("finish")
        send({"id": 3, "method": "host/call", "params": {"name": "runtime.set_result", "args": {"text": os.environ.get("BURIN_TEST_ANSWER", "done")}}})
        send({"id": request, "result": {"stopReason": "end_turn"}})

    for line in sys.stdin:
        message = json.loads(line)
        method, number = message.get("method"), message.get("id")
        if method is None or number is None:
            continue
        if method == "session/prompt":
            note("pipeline.txt", sys.argv[-1])
            program = subprocess.Popen(
                ["/bin/sh", "-c", "trap '' TERM HUP INT; while \(StandInProgram.testIsRunning); do sleep 0.05; done"],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, start_new_session=True)
            threading.Thread(target=program.wait, daemon=True).start()
            note("programs.txt", os.getpid())
            note("programs.txt", program.pid)
            threading.Thread(target=work, args=(number,), daemon=True).start()
            continue
        send({"id": number, "result": {"sessionId": "test"} if method == "session/new" else {}})
    time.sleep(60)
    """

    /// Set once `setUp` has made sure that nothing real can be changed.
    private var scratch: URL!
    private var runs: [String] = []
    private let record = URL(fileURLWithPath: WorkspaceTrustStore.shared.path)
    /// As the terminal app has one of its own.
    private let terminal = WorkspaceTrustStore(filePath: WorkspaceTrustStore.shared.path)
    private var project: URL { scratch.appendingPathComponent("project") }
    private var inside: URL { project.appendingPathComponent("sub") }

    override func setUp() async throws {
        guard record.path.hasPrefix(NSTemporaryDirectory()) else {
            throw NSError(domain: "a test would change the real record of trusted folders", code: 1)
        }
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("PipelineTrust-\(UUID().uuidString)").resolvingSymlinksInPath()
        let own = project.appendingPathComponent(".burin/pipelines")
        for folder in [own, inside] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try "pipeline default(harness: Harness) { }\n"
            .write(to: own.appendingPathComponent("code-review.harn"), atomically: true, encoding: .utf8)
        let program = scratch.appendingPathComponent("harn")
        try Self.model.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let previous = getenv("BURIN_HARN_BINARY").map { String(cString: $0) }
        setenv("BURIN_HARN_BINARY", program.path, 1)
        addTeardownBlock {
            if let previous { setenv("BURIN_HARN_BINARY", previous, 1) } else { unsetenv("BURIN_HARN_BINARY") }
        }
        _ = FolderTrustWatcher.shared
    }

    override func tearDown() async throws {
        // Also called when `setUp` refused. Then nothing here is the test's own.
        guard let scratch else { return }
        for run in runs { programs(of: run).forEach { kill($0, SIGKILL) } }
        for name in ["BURIN_TEST_FOLDER", "BURIN_TEST_PROJECT", "BURIN_TEST_ANSWER"] { unsetenv(name) }
        try? FileManager.default.removeItem(at: record)
        try? FileManager.default.removeItem(at: scratch)
    }

    /// The project's own pipeline runs, as the project is trusted.
    func testAReviewEndsWhenItsProjectIsNoLongerTrusted() async throws {
        try await expectEnded("review", in: project, usesOwnPipeline: true)
    }

    /// An edit in a single file gives the file's folder, which has no trust of its own.
    func testAnEditInsideAProjectEndsWhenTheProjectIsNoLongerTrusted() async throws {
        try await expectEnded("edit", in: inside, usesOwnPipeline: false)
    }

    /// The person gave an instruction and waits, so silence would look like a fault.
    func testAnEditThatEndsSaysWhyAndOffersNothing() async throws {
        let said = try await requestEdit("edit", in: "lost.txt") {
            self.terminal.setTrustLevel(.untrusted, forProjectRoot: self.project.path)
        }
        XCTAssertEqual(said, ["Burin stopped this edit because the folder is no longer trusted."])
    }

    /// Someone may have asked to delete the code. Burin does not offer that on an empty answer.
    func testAnEmptyAnswerSaysThatNothingWasChanged() async throws {
        setenv("BURIN_TEST_ANSWER", "```\n\n```", 1)
        let said = try await requestEdit("empty", in: "empty.txt") {}
        XCTAssertEqual(said, ["The model returned no code for empty.txt. Nothing was changed."])
    }

    /// What the person is told.
    private func requestEdit(_ name: String, in file: String, _ meanwhile: () -> Void) async throws -> [String] {
        terminal.setTrustLevel(.trusted, forProjectRoot: project.path)
        try prepare(name, in: inside)
        let before = Set(NotificationManager.shared.notifications.map(\.id))
        let url = inside.appendingPathComponent(file)
        try "text".write(to: url, atomically: true, encoding: .utf8)
        let documents = OpenDocuments(), split = EditorSplitState()
        let document = try documents.open(url.path)
        defer { documents.closeAll() }
        let service = InlineEditService(documents: documents, split: split) {
            try await InlineEditService.askModel($0, filePath: $1, openProject: self.project.path)
        }
        service.request(
            .init(instruction: "Remove it", code: "text", range: NSRange(location: 0, length: 4)),
            in: split.focusedPane, of: document
        )
        await expect("the edit starts") { self.programs(of: name).count == 2 }
        meanwhile()
        try make("ask", for: name)
        try make("finish", for: name)
        await expect("the edit ends") { service.state(in: split.focusedPane, of: document) != .writing }
        XCTAssertNil(service.state(in: split.focusedPane, of: document))
        XCTAssertEqual(document.content, "text")
        return NotificationManager.shared.notifications.filter { !before.contains($0.id) }.map(\.message)
    }

    /// A cell may run for a while, so it has to say why it ended.
    func testANotebookCellEndsWithTheReasonWhenItsProjectIsNoLongerTrusted() async throws {
        terminal.setTrustLevel(.trusted, forProjectRoot: project.path)
        let manager = ConversationManager()
        manager.configure(apiKey: "", projectRoot: project.path)
        let runner = HarnNotebookRunner()
        await runner.configure(from: manager)
        let notebook = HarnNotebook()
        notebook.cells = [NotebookCell(source: "log(1)")]
        try prepare("cell", in: project)
        runner.runCell(notebook: notebook, cellId: notebook.cells[0].id)
        await expect("the cell starts a command") { self.programs(of: "cell").count == 2 }
        let programs = programs(of: "cell")

        terminal.setTrustLevel(.untrusted, forProjectRoot: project.path)
        await expect("the cell ends") { notebook.cells[0].status == .error && !notebook.isRunning }
        XCTAssertTrue(notebook.cells[0].output.contains("no longer trusted"), notebook.cells[0].output)
        await expect("its programs end") { programs.allSatisfy { kill($0, 0) != 0 } }
    }

    /// An inner run may change things only as long as the one that started it goes on.
    func testAnInnerRunChangesNothingOnceItsParentWasStopped() async throws {
        for losesTrust in [false, true] {
            let name = "inner-\(losesTrust)"
            terminal.setTrustLevel(.trusted, forProjectRoot: project.path)
            try prepare(name, in: project)
            let isParentRunning = MutexBox(initialState: true)
            let host = HarnHostServer(
                context: AgentContext(projectRoot: project.path, task: "test"),
                environment: MinimalAgentEnvironment(projectRoot: project.path),
                delegate: MinimalAgentDelegate(), pipelineBridge: HarnPipelineBridge(agentDelegate: nil)
            )
            let isWanted: @Sendable () -> Bool = { isParentRunning.withLock { $0 } }
            let inner = Task.detached {
                await HostRequest.$isWanted.withValue(isWanted) {
                    await host.handleRunPipeline([.string("oneshot/code-review")])
                }
            }
            await expect("the inner run starts a command") { self.programs(of: name).count == 2 }

            if losesTrust { terminal.setTrustLevel(.untrusted, forProjectRoot: project.path) }
            isParentRunning.withLock { $0 = false }
            try make("ask", for: name)
            await expect("it asks for more") { !self.read("asked.txt", of: name).isEmpty }
            try make("finish", for: name)
            _ = await inner.value
            expectNothingLate(name, in: project)
        }
    }

    /// It has Burin's own pipeline and no access to lose.
    func testARunThatBeganWithoutTrustGoesOn() async throws {
        terminal.setTrustLevel(.untrusted, forProjectRoot: project.path)
        let run = try await start("review", in: project)
        XCTAssertFalse(pipeline(of: "review").hasPrefix(project.path))
        terminal.setTrustLevel(.trusted, forProjectRoot: project.path)
        try await Task.sleep(for: .milliseconds(300))
        terminal.setTrustLevel(.untrusted, forProjectRoot: project.path)
        try await Task.sleep(for: .milliseconds(500))
        try make("ask", for: "review")
        try make("finish", for: "review")
        let result = try await run.value
        XCTAssertEqual(result, "done")
    }

    private func expectEnded(_ name: String, in folder: URL, usesOwnPipeline: Bool) async throws {
        terminal.setTrustLevel(.trusted, forProjectRoot: project.path)
        let run = try await start(name, in: folder)
        XCTAssertEqual(pipeline(of: name).contains("/.burin/pipelines/"), usesOwnPipeline, pipeline(of: name))
        let programs = programs(of: name)
        XCTAssertTrue(programs.allSatisfy { kill($0, 0) == 0 })

        terminal.setTrustLevel(.untrusted, forProjectRoot: project.path)
        await expect("its command ends") { kill(programs[1], 0) != 0 }
        try make("ask", for: name)
        await expect("it asks for more") { !self.read("asked.txt", of: name).isEmpty }
        try make("finish", for: name)
        do {
            let result = try await run.value
            XCTFail("the run went on: \(result ?? "no result")")
        } catch HarnVMError.trustTakenAway {
        } catch { XCTFail("\(error)") }
        await expect("its program ends") { kill(programs[0], 0) != 0 }
        expectNothingLate(name, in: folder)
    }

    private func expectNothingLate(_ name: String, in folder: URL, line: UInt = #line) {
        let file = folder.appendingPathComponent("late.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "a file was written", line: line)
    }

    /// The stand-in finds its folder in the environment.
    private func prepare(_ name: String, in folder: URL) throws {
        let notes = scratch.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        runs.append(name)
        setenv("BURIN_TEST_FOLDER", notes.path, 1)
        setenv("BURIN_TEST_PROJECT", folder.path, 1)
    }

    private func start(_ name: String, in folder: URL) async throws -> Task<String?, any Error> {
        try prepare(name, in: folder)
        let run = Task.detached {
            // An edit has no executor of its own, so its calls take another way to the files.
            try await LightweightPipelineRunner(
                projectRoot: folder.path, toolExecutor: name == "edit" ? nil : CoreToolExecutor(projectRoot: folder.path)
            ).run(pipeline: name == "edit" ? "oneshot/inline-edit" : "oneshot/code-review", timeout: 60)
        }
        await expect("the run starts a command") { self.programs(of: name).count == 2 }
        guard programs(of: name).count == 2 else {
            run.cancel()
            throw NSError(domain: "the run did not start: \(await run.result)", code: 1)
        }
        return run
    }

    private func make(_ file: String, for run: String) throws {
        try Data().write(to: scratch.appendingPathComponent(run).appendingPathComponent(file))
    }

    private func read(_ file: String, of run: String) -> [String] {
        ((try? String(contentsOf: scratch.appendingPathComponent(run).appendingPathComponent(file), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// Its own program, and the command that started.
    private func programs(of run: String) -> [Int32] { read("programs.txt", of: run).compactMap { Int32($0) } }
    private func pipeline(of run: String) -> String { read("pipeline.txt", of: run).first ?? "" }

    private func expect(_ what: String, line: UInt = #line, _ isTrue: () -> Bool) async {
        let end = Date().addingTimeInterval(20)
        while !isTrue(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(isTrue(), what, line: line)
    }
}
