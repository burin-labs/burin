import Foundation
@testable import BurinCore
import XCTest
import AcceptanceSupport
@testable import BurinApp

/// Esc-Esc rewind through the real per-turn Harn process, host edit tool,
/// workspace checkpoints, and canonical session fork. Only the model response
/// is scripted.
@MainActor
final class NativeRewindAcceptanceTests: XCTestCase {
    func testRealRuntimeRewindRestoresFilesAndForksBeforeTheTurn() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let project = try makeGitProject()
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        var phases = PhaseClock()
        let notes = project.appendingPathComponent("notes.txt")
        let extra = project.appendingPathComponent("extra.txt")

        try script(manager, project: project, edits: [["path": "notes.txt", "content": "after A"]])
        XCTAssertTrue(manager.startTurn("Write notes.txt", images: [], contentBlocks: []))
        try await waitUntil("turn A") { !manager.admittingTurn && !manager.isProcessing }
        phases.mark("turnA")
        XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "after A")

        try script(manager, project: project, edits: [
            ["path": "notes.txt", "content": "after B"], ["path": "extra.txt", "content": "made by B"]
        ])
        XCTAssertTrue(manager.startTurn("Change notes.txt and add extra.txt", images: [], contentBlocks: []))
        try await waitUntil("turn B") { !manager.admittingTurn && !manager.isProcessing }
        phases.mark("turnB")
        XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "after B")
        XCTAssertTrue(FileManager.default.fileExists(atPath: extra.path))

        let users = manager.entries.filter { $0.kind == .userMessage }
        XCTAssertEqual(users.count, 2)
        let turnA = try XCTUnwrap(users.first), turnB = try XCTUnwrap(users.last)
        let store = HarnCanonicalSessionStore(projectRoot: project)
        let original = try XCTUnwrap(store.userMessages(callerID: try XCTUnwrap(turnB.callerMessageId)).first).sessionID
        let originalConversation = try XCTUnwrap(manager.chatHistory.activeConversationId)

        // The session server the fork goes through starts when it is needed.
        await ProjectSessionServer.shared.stopAll()
        phases.reset()
        await manager.prepareTurnRewind(entryId: turnB.id)
        phases.mark("prepare")
        let preview = try XCTUnwrap(manager.pendingTurnRewindPreview, "the rewind preview must open")
        guard case .plan(let plan) = preview.files else {
            return XCTFail("the file plan must be available, got \(preview.files)")
        }
        XCTAssertEqual(Set(plan.entries.map(\.path)), ["notes.txt", "extra.txt"], "\(plan.entries)")
        XCTAssertEqual(plan.entries.first { $0.path == "notes.txt" }?.action, .restore)
        XCTAssertEqual(plan.entries.first { $0.path == "extra.txt" }?.action, .delete)

        phases.reset()
        let applied = await manager.applyPendingTurnRewind(restoreFiles: true)
        phases.mark("apply")
        XCTAssertTrue(applied, "notices: \(manager.entries.suffix(2).map(\.text))")
        XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "after A")
        XCTAssertFalse(FileManager.default.fileExists(atPath: extra.path))

        let fork = try XCTUnwrap(manager.chatHistory.activeConversationId)
        XCTAssertNotEqual(fork, originalConversation)
        let forkSession = try XCTUnwrap(manager.chatHistory.conversation(id: fork)?.history.harnSessionId)
        XCTAssertNotEqual(forkSession, original)
        XCTAssertEqual(manager.entries.filter { $0.kind == .userMessage }.map(\.text), [turnA.text])
        for turn in [turnA, turnB] {
            let saved = try store.userMessages(callerID: try XCTUnwrap(turn.callerMessageId))
            XCTAssertTrue(saved.contains { $0.sessionID == original }, "the original conversation keeps \(turn.text)")
        }

        // The fork inherited file history: its own copy of turn A can rewind files.
        let forkTurnA = try XCTUnwrap(manager.rewindableTurns.first, "the fork's first message must be rewindable")
        phases.reset()
        await manager.prepareTurnRewind(entryId: forkTurnA.id)
        phases.mark("forkPrepare")
        FileHandle.standardError.write(Data("REWIND_PHASE_SECONDS \(phases.report)\n".utf8))
        let forkPreview = try XCTUnwrap(manager.pendingTurnRewindPreview)
        XCTAssertEqual(forkPreview.sessionId, forkSession)
        guard case .plan(let forkPlan) = forkPreview.files else {
            return XCTFail("the fork must carry file history, got \(forkPreview.files)")
        }
        XCTAssertEqual(forkPlan.entries.map(\.path), ["notes.txt"], "\(forkPlan.entries)")
        XCTAssertEqual(forkPlan.entries.first?.action, .delete)
    }

    /// Undo on one step, while the agent waits for an answer: that step's file
    /// goes back, the other step's file and the chat stay.
    func testUndoingAStepTakesBackOnlyItsFiles() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let project = try makeGitProject()
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        let notes = project.appendingPathComponent("notes.txt"), extra = project.appendingPathComponent("extra.txt")
        try script(manager, project: project, edits: [
            ["path": "notes.txt", "content": "kept"], ["path": "extra.txt", "content": "undone"]
        ], thenAsks: true)
        XCTAssertTrue(manager.startTurn("Write notes.txt and extra.txt", images: [], contentBlocks: []))
        try await waitUntil("the question") { manager.pendingPlannerQuestion != nil }
        XCTAssertEqual(try String(contentsOf: extra, encoding: .utf8), "undone")
        let step = try toolCall(writing: "extra.txt", in: manager)
        let undo = try XCTUnwrap(manager.undoFileChanges(of: step), "a step that changed a file offers its undo: \(step)")

        let chat = manager.entries.map(\.text)
        undo()
        try await waitUntil("the result in the chat") { manager.entries.count > chat.count }
        XCTAssertFalse(FileManager.default.fileExists(atPath: extra.path), "\(manager.entries.last?.text ?? "")")
        XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "kept")
        XCTAssertEqual(manager.entries.dropLast().map(\.text), chat)
        XCTAssertTrue(manager.entries.last?.text.contains("extra.txt") == true, "\(manager.entries.last?.text ?? "")")

        // The run ends: the button goes away, and a yes that comes too late changes nothing.
        let other = try toolCall(writing: "notes.txt", in: manager)
        let late = try XCTUnwrap(manager.undoFileChanges(of: other))
        let running = manager.agentTask
        manager.cancelCurrentOperation()
        await running?.value
        try await waitUntil("the end of the run") { !manager.isProcessing && manager.activeVMBridge == nil }
        XCTAssertNil(manager.undoFileChanges(of: other))
        late()
        try await waitUntil("the refusal") { manager.entries.contains { $0.text == L10n.Rewind.undoStepTooLate } }
        XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "kept")
    }

    private func toolCall(writing path: String, in manager: ConversationManager) throws -> ToolCallEntry {
        let calls = toolCalls(of: manager).filter { $0.lifecycle.isTerminal }
        return try XCTUnwrap(calls.last { String(describing: $0.rawInput).contains(path) }, "\(calls.map(\.name))")
    }

    /// What helper agents write is decided on in the same review as the agent's own changes.
    func testTheReviewListsWhatHelperAgentsChanged() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let project = try makeGitProject()
        let manager = try await makeManager(project)
        let review = reviewThatHoldsEdits()
        defer { manager.cancelCurrentOperation() }
        func text(_ name: String) -> String? { try? String(contentsOf: project.appendingPathComponent(name), encoding: .utf8) }
        let readme = try XCTUnwrap(text("README.md"))

        // Only the agent sees the message, and each helper sees only its own task.
        let names = ["one.txt", "README.md"]
        var rows: [[String: Any]] = [
            ["id": "start", "scope": "agent.main", "consume": "once", "match": "*Ask two helpers*", "text": "Two helpers write.",
             "tool_calls": [["name": "dispatch", "arguments": ["tasks": names.map { ["task": "Write \($0)", "targets": [$0]] as [String: Any] }]]]],
            ["id": "end", "scope": "agent.main", "consume": "sticky", "match": "*Ask two helpers*", "text": "Completed.\n\n##DONE##"]
        ]
        for name in names {
            if text(name) != nil {
                rows.append(["id": "read-\(name)", "scope": "agent.main", "consume": "once", "match": "*Write \(name)*", "text": "Reading.",
                             "tool_calls": [["name": "look", "arguments": ["file": name, "intent": "read"]]]])
            }
            rows.append(["id": "write-\(name)", "scope": "agent.main", "consume": "once", "match": "*Write \(name)*", "text": "Writing.",
                         "tool_calls": [["name": "edit", "arguments": ["action": "create", "path": name, "content": "by a helper\n", "overwrite": true] as [String: Any]]]])
            rows.append(["id": "report-\(name)", "scope": "agent.main", "consume": "sticky", "match": "*Write \(name)*",
                         "text": #"{"summary":"Written.","outcome":"changed","reason":""}"#])
        }
        try script(manager, project: project, rows: rows)
        XCTAssertTrue(manager.startTurn("Ask two helpers to write the files", images: [], contentBlocks: []))
        try await waitUntil("the answer") { !manager.admittingTurn && !manager.isProcessing }

        let said = toolCalls(of: manager).map { String(describing: $0) }.joined(separator: "\n")
        XCTAssertEqual(names.map(text), ["by a helper\n", "by a helper\n"], said)
        XCTAssertEqual(Set(review.pendingEdits.map { URL(fileURLWithPath: $0.change.fullPath).lastPathComponent }), Set(names), said)
        review.rejectAll()
        XCTAssertNil(text("one.txt"))
        XCTAssertEqual(text("README.md"), readme)
        XCTAssertFalse(review.hasPendingEdits)
    }

    /// Someone who stops an answer wants to see what it has already changed.
    func testTheReviewListsWhatAStoppedAnswerChanged() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let project = try makeGitProject()
        let manager = try await makeManager(project)
        let review = reviewThatHoldsEdits()
        defer { manager.cancelCurrentOperation() }
        let notes = project.appendingPathComponent("notes.txt")

        try script(manager, project: project, rows: [
            ["id": "write", "scope": "agent.main", "consume": "once", "match": "*", "text": "Writing.",
             "tool_calls": [["name": "edit", "arguments": ["action": "create", "path": "notes.txt", "content": "half\n", "overwrite": true] as [String: Any]]]],
            ["id": "wait", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "Waiting.",
             "tool_calls": [["name": "run", "arguments": ["command": "sleep 60"]]]]
        ])
        XCTAssertTrue(manager.startTurn("Write notes.txt", images: [], contentBlocks: []))
        try await waitUntil("the next step") {
            FileManager.default.fileExists(atPath: notes.path) && toolCalls(of: manager).contains { $0.name == "run" }
        }
        XCTAssertTrue(manager.isProcessing)
        manager.cancelCurrentOperation()
        try await waitUntil("the review", timeout: 20) { review.hasPendingEdits }
        review.rejectAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: notes.path))
    }

    /// By default edits are kept without waiting for a decision.
    private func reviewThatHoldsEdits() -> PendingEditsManager {
        let review = PendingEditsManager.shared
        let style = review.diffReviewStyle
        review.diffReviewStyle = .inline
        review.pendingEdits = []
        addTeardownBlock { @MainActor in
            review.diffReviewStyle = style
            review.pendingEdits = []
        }
        return review
    }

    private func toolCalls(of manager: ConversationManager) -> [ToolCallEntry] {
        manager.transcriptStore.entries.compactMap { if case .toolCall(let call) = $0 { call } else { nil } }
    }

    /// Wall time per phase; assertions between phases are excluded.
    private struct PhaseClock {
        private var start = ContinuousClock.now
        private(set) var report = ""

        mutating func reset() { start = .now }

        mutating func mark(_ name: String) {
            let elapsed = ContinuousClock.now - start
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            report += "\(report.isEmpty ? "" : " ")\(name)=\(String(format: "%.1f", seconds))"
            start = .now
        }
    }

    private func script(_ manager: ConversationManager, project: URL, edits: [[String: String]], thenAsks: Bool = false) throws {
        var rows: [[String: Any]] = []
        for (index, edit) in edits.enumerated() {
            rows.append(["id": "edit-\(index)", "scope": "agent.main", "consume": "once", "match": "*", "text": "Writing \(edit["path"] ?? "").",
                         "tool_calls": [["name": "edit", "arguments": ["action": "create", "path": edit["path"] ?? "", "content": edit["content"] ?? "", "overwrite": true]]]])
        }
        if thenAsks {
            rows.append(["id": "ask", "scope": "agent.main", "consume": "once", "match": "*", "text": "Waiting for your choice.",
                         "tool_calls": [["name": "ask_user", "arguments": ["question": "Keep extra.txt?", "options": ["Keep", "Remove"]]]]])
        }
        rows.append(["id": "done", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "Completed.\n\n##DONE##"])
        try script(manager, project: project, rows: rows)
    }

    private func script(_ manager: ConversationManager, project: URL, rows: [[String: Any]]) throws {
        let rows: [[String: Any]] = [
            ["schemaVersion": 1, "strictScopes": false],
            ["id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "ok"],
            ["id": "completion", "scope": "completion.judge", "consume": "sticky", "match": "*",
             "text": #"{"verdict":"done","detail":"The requested files exist."}"#]
        ] + rows
        let lines = try rows.map { try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), encoding: .utf8)) }
        // Gitignored and written by the test, so it is never an agent-written path.
        let path = project.appendingPathComponent("rewind-fixture.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
        TestbenchRunSettingsStore.shared.configure(projectRoot: project.path)
        TestbenchRunSettingsStore.shared.setMockFixturePath(path.path)
        TestbenchRunSettingsStore.shared.setMode(.mock)
        manager.pendingPlanApproval = true
    }

    private func makeGitProject() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-native-rewind-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "# rewind\n".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try #"{"name":"native-rewind","private":true,"scripts":{"test":"test -s notes.txt"}}"#.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "lockfileVersion: '9.0'\nimporters: {}\n".write(to: root.appendingPathComponent("pnpm-lock.yaml"), atomically: true, encoding: .utf8)
        // Runtime state stays out of git: with `.harn/` visible to git, the session
        // store reported disk I/O errors and corruption mid-turn (#12869).
        try ".harn/\n.burin/\nrewind-fixture.jsonl\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        for arguments in [["init", "-q"], ["add", "-A"], ["-c", "user.email=rewind@burin.test", "-c", "user.name=Rewind", "-c", "commit.gpgsign=false", "commit", "-qm", "base"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = arguments
            git.currentDirectoryURL = root
            try git.run()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0, "git \(arguments)")
        }
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func makeManager(_ project: URL) async throws -> ConversationManager {
        _ = try XCTUnwrap(HarnVMBridge.findBurinRuntimeBinary(),
                         "Native rewind acceptance requires a staged Burin runtime; build it with `./scripts/tui-cargo.sh build -p burin-tui-app --bin burin` and set BURIN_CLI_BINARY to that target's debug/burin.")
        let sandboxRoot = FileManager.default.temporaryDirectory.appendingPathComponent("burin-native-rewind-sandbox-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
        let sandbox = sandboxRoot.appendingPathComponent("sandbox.json")
        try "{}\n".write(to: sandbox, atomically: true, encoding: .utf8)
        let previousSandbox = getenv("BURIN_SANDBOX_CONFIG").map { String(cString: $0) }
        setenv("BURIN_SANDBOX_CONFIG", sandbox.path, 1)
        addTeardownBlock {
            if let previousSandbox { setenv("BURIN_SANDBOX_CONFIG", previousSandbox, 1) } else { unsetenv("BURIN_SANDBOX_CONFIG") }
            try? FileManager.default.removeItem(at: sandboxRoot)
        }
        await NotebookProbe.preserveModelSelection(in: self)
        let previous = try PropertyListSerialization.data(fromPropertyList: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain), format: .binary, options: 0)
        addTeardownBlock {
            let restored = try PropertyListSerialization.propertyList(from: previous, options: [], format: nil) as? [String: Any] ?? [:]
            UserDefaults.standard.setVolatileDomain(restored, forName: UserDefaults.argumentDomain)
        }
        UserDefaults.standard.setVolatileDomain(["burin_approvalMode": ApprovalMode.fullAuto.rawValue], forName: UserDefaults.argumentDomain)
        _ = WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project.path)
        let defaults = try XCTUnwrap(TestUserDefaults.suite("NativeRewindAcceptance-\(UUID())"))
        let manager = ConversationManager(defaults: defaults)
        manager.configure(apiKey: "", projectRoot: project.path)
        await manager.chatHistory.load()
        manager.chatHistory.createConversation(title: "Native rewind acceptance")
        addTeardownBlock { await MainActor.run { manager.workspaceRuntime.retire() } }
        try await NotebookProbe.selectOpenAIModel("gpt-6-luna", for: manager)
        return manager
    }

    private func waitUntil(_ label: String, timeout: TimeInterval = 120, condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition() {
            guard Date() < deadline else { throw NSError(domain: "NativeRewindAcceptance", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(label)"]) }
            try await Task.sleep(for: .milliseconds(50))
        }
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
}
