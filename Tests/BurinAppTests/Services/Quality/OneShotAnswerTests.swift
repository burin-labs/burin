import AcceptanceSupport
@testable import BurinCore
import XCTest
@testable import BurinApp

/// A branch review, a review of the working changes and an inline edit: what
/// leaves for the model, under which limits, and what the person is told when
/// nothing comes back.
@MainActor
final class OneShotAnswerTests: XCTestCase {
    /// Stands in for the program that runs the pipeline. It writes down what it was
    /// given, and answers or fails as told.
    private static let program = """
    #!/usr/bin/python3
    import json, os, sys

    folder = os.environ["BURIN_TEST_FOLDER"]
    answer = os.environ["BURIN_TEST_ANSWER"]

    def send(message):
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}) + "\\n")
        sys.stdout.flush()

    prompt = None
    for line in sys.stdin:
        message = json.loads(line)
        method, number = message.get("method"), message.get("id")
        if method is None:
            if number == 1:
                with open(os.path.join(folder, "runs.txt"), "a") as file:
                    file.write(json.dumps({
                        "input": json.dumps(message, ensure_ascii=False),
                        "boundary": os.environ.get("HARN_INFERENCE_BOUNDARY_JSON"),
                        "provider": os.environ.get("HARN_LLM_PROVIDER"), "model": os.environ.get("HARN_LLM_MODEL")}) + "\\n")
                if answer == "fail":
                    send({"id": prompt, "error": {"code": -32000, "message": "the stand-in model is busy"}})
                else:
                    send({"id": 2, "method": "host/call", "params": {"name": "runtime.set_result", "args": {"text": answer}}})
                    send({"id": prompt, "result": {"stopReason": "end_turn"}})
            continue
        if number is None:
            continue
        if method == "session/prompt":
            prompt = number
            send({"id": 1, "method": "host/call", "params": {"name": "runtime.pipeline_input", "args": {}}})
            continue
        send({"id": number, "result": {"sessionId": "test"} if method == "session/new" else {}})
    """

    private struct Run: Decodable {
        let input: String
        let boundary, provider, model: String?
    }

    private enum Feature: CaseIterable { case branchReview, pairReview, inlineEdit }

    /// Set once `setUp` has made sure that nothing real can be changed.
    private var root: URL!
    private var project: URL { root.appendingPathComponent("project") }

    override func setUp() async throws {
        let settings = PrivacyProfile.configPath()
        guard settings.hasPrefix(NSTemporaryDirectory()), WorkspaceTrustStore.shared.path.hasPrefix(NSTemporaryDirectory()) else {
            throw NSError(domain: "a test would change the real settings", code: 1)
        }
        let saved = try? Data(contentsOf: URL(fileURLWithPath: settings))
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OneShotAnswer-\(UUID().uuidString)").resolvingSymlinksInPath()
        let root = self.root!, project = self.project
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project.path))
        addTeardownBlock {
            WorkspaceTrustStore.shared.forget(projectRoot: project.path)
            try? FileManager.default.removeItem(at: root)
            if let saved {
                try? saved.write(to: URL(fileURLWithPath: settings))
            } else {
                try? FileManager.default.removeItem(atPath: settings)
            }
        }
        await NotebookProbe.preserveModelSelection(in: self)

        // A commit ahead of main, and a change that is not committed. Both hold a protected file.
        try await git(["init", "-q", "-b", "main"])
        try await commit("base")
        try await git(["switch", "-qc", "topic"])
        try write("marker-committed", to: "open.txt")
        try write("marker-secret-committed", to: ".env")
        try await commit("one")
        try write("marker-changed", to: "open.txt")
        try write("marker-secret-changed", to: ".env")
    }

    /// Silence or "looks good" would pass for a review.
    func testWithoutAnAnswerThePersonIsToldWhyAndNothingCountsAsReviewed() async throws {
        try useStandInProgram()
        for feature in Feature.allCases {
            let empty = feature == .inlineEdit
                ? "The model returned no code for open.txt. Nothing was changed." : "The model gave no answer. Nothing was reviewed."
            let failed = feature == .inlineEdit
                ? "Burin could not edit open.txt. Nothing was changed." : "Burin could not review these changes."
            for (answer, message) in [(" \n", empty), ("fail", failed)] {
                setenv("BURIN_TEST_ANSWER", answer, 1)
                let (shown, said) = try await ask(feature)
                XCTAssertNil(shown, "\(feature), \(answer)")
                XCTAssertEqual(said.map(\.message), [message], "\(feature)")
                let reason = said.first?.detail ?? ""
                XCTAssertEqual(reason.contains("the stand-in model is busy"), answer == "fail", "\(feature): \(reason)")
            }
            setenv("BURIN_TEST_ANSWER", "marker-answer", 1)
            let (shown, said) = try await ask(feature)
            XCTAssertEqual(shown, "marker-answer", "control: \(feature) shows an answer")
            XCTAssertEqual(said.map(\.message), [], "\(feature)")
        }
    }

    /// The saved limit and the chosen model go along, as they do with a chat.
    func testEachRunGetsTheSavedLimitAndTheChosenModel() async throws {
        try useStandInProgram()
        setenv("BURIN_TEST_ANSWER", "marker-answer", 1)
        for (reach, provider) in [(.anyHosted, .groq), (.localOnly, .groq), (.localOnly, .ollama)] as [(InferenceReach, LLMProviderType)] {
            let model = try await choose(provider)
            let limit = try PrivacyProfile.update { $0 = PrivacyProfile(inferenceReach: reach) }
            for feature in Feature.allCases {
                _ = try await ask(feature)
                let run = try XCTUnwrap(runs.last)
                XCTAssertEqual(run.boundary, limit.hostBoundaryJSON, "\(feature)")
                XCTAssertEqual(run.model, model.id, "\(feature)")
                XCTAssertEqual(run.provider, model.provider.harnName, "\(feature)")
                XCTAssertTrue(run.input.contains(#""selected_model": "\#(model.id)""#), run.input)
                XCTAssertTrue(run.input.contains(#""selected_provider": "\#(model.provider.harnName)""#), run.input)
                XCTAssertEqual(run.input.contains(#""selected_reasoning_effort": "high""#), provider == .groq, run.input)
            }
        }
        XCTAssertEqual(runs.count, 9)
    }

    /// The pipeline decides from these whether the file is protected.
    func testAnEditInAFolderOfTheProjectGetsTheProjectsRules() async throws {
        try useStandInProgram()
        setenv("BURIN_TEST_ANSWER", "marker-answer", 1)
        for folder in [".burin", "team"] {
            try FileManager.default.createDirectory(at: project.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try write(
            #"{"version": 1, "rules": [{"id": "marker-rule", "action": "deny", "match": {"path": "team/**"}}]}"#,
            to: ".burin/permission-policy.json"
        )
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: project)
        for (file, opened) in [(project, project), (linked, project), (project, linked)] {
            _ = try await ask(.inlineEdit, editing: file.appendingPathComponent("team/plan.txt").path, in: opened)
            let input = try XCTUnwrap(runs.last?.input)
            XCTAssertTrue(input.contains("marker-rule"), input)
            XCTAssertTrue(input.contains(#""filePath": "\#(opened.path)/team/plan.txt""#), input)
        }
        XCTAssertEqual(runs.count, 3)
    }

    /// The person and the model both read which files are missing.
    func testAReviewOfTooMuchNamesWhatItLeftOut() async throws {
        try useStandInProgram()
        setenv("BURIN_TEST_ANSWER", "marker-answer", 1)
        try write(String(repeating: "marker-large\n", count: DiffReview.limit / 10), to: "large.txt")
        try await commit("large")
        try write(String(repeating: "marker-larger\n", count: DiffReview.limit / 10), to: "large.txt")
        try write("marker-later", to: "open.txt")
        for (feature, other) in [(Feature.branchReview, "marker-changed"), (.pairReview, "marker-later")] {
            let (answer, _) = try await ask(feature)
            let shown = try XCTUnwrap(answer)
            XCTAssertTrue(shown.contains("Not reviewed, or only in part: large.txt"), shown)
            XCTAssertTrue(shown.hasSuffix("marker-answer"), shown)
            let input = try XCTUnwrap(runs.last?.input)
            XCTAssertTrue(input.contains("Not reviewed, or only in part: large.txt"), "\(feature)")
            XCTAssertFalse(input.contains("marker-large"), "\(feature)")
            XCTAssertTrue(input.contains(other), "\(feature): the file after the large one still goes along")
        }
    }

    /// With the real program, a made-up key, and a server on this machine in place of the provider.
    func testALocalOnlyChoiceSendsNothingToAnOnlineModel() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        _ = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let (endpoint, receipt) = try startProvider()
        // The confined program reads nothing outside the project, and in here the file is not a change to review.
        let providers = project.appendingPathComponent(".git/providers.toml")
        try "[providers.groq]\nbase_url = \"\(endpoint)/v1\"\nauth_style = \"none\"\n"
            .write(to: providers, atomically: true, encoding: .utf8)
        set("HARN_HOST_PROVIDERS_CONFIG", to: providers.path)
        set("GROQ_API_KEY", to: "made-up-key")
        set("OLLAMA_HOST", to: endpoint)
        func requests() throws -> [String] { try JSONDecoder().decode([String].self, from: Data(contentsOf: receipt)) }

        for (reach, provider) in [(.anyHosted, .groq), (.localOnly, .groq), (.localOnly, .ollama)] as [(InferenceReach, LLMProviderType)] {
            let arrives = reach == .anyHosted || provider == .ollama
            // Ollama is first asked what the model can do; that request carries only the model's name.
            let paths = !arrives ? [] : provider == .ollama ? ["/api/show", "/api/chat"] : ["/v1/chat/completions"]
            let model = try await choose(provider)
            // The list names Groq's models `groq/…`; Groq itself doesn't.
            let name = model.id.hasPrefix("groq/") ? String(model.id.dropFirst(5)) : model.id
            try PrivacyProfile.update { $0 = PrivacyProfile(inferenceReach: reach) }
            for feature in Feature.allCases {
                let what = "\(feature), \(reach), \(provider)"
                let before = try requests()
                let (shown, said) = try await ask(feature)
                let told = said.map { "\($0.message) \($0.detail ?? "")" }.joined()
                XCTAssertEqual(try Array(requests().dropFirst(before.count)), paths, "\(what): \(told)")
                XCTAssertEqual(shown, arrives ? "privacy transport fired" : nil, what)
                XCTAssertEqual(told.contains("inference_boundary.local_only"), !arrives, "\(what): \(told)")
                guard arrives else { continue }
                let sent = try String(contentsOf: receipt.deletingPathExtension().appendingPathExtension("last"), encoding: .utf8)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
                XCTAssertEqual(body["model"] as? String, name, "\(what): \(model.id) was chosen")
                XCTAssertTrue(sent.contains(feature == .branchReview ? "marker-committed" : "marker-changed"), what)
                XCTAssertFalse(sent.contains("marker-secret"), what)
                XCTAssertEqual(sent.contains(#""high""#), provider == .groq, "\(what): the effort chosen by hand")
            }
            let before = try requests()
            let (shown, said) = try await ask(.inlineEdit, editing: project.appendingPathComponent(".env").path)
            XCTAssertEqual(try requests(), before, "an edit in a protected file")
            XCTAssertNil(shown)
            XCTAssertEqual(said.map(\.message), ["Burin could not edit .env. Nothing was changed."])
            XCTAssertTrue(said.first?.detail?.contains("A path rule protects `.env`") == true, said.first?.detail ?? "no reason")
        }
    }

    // MARK: -

    /// What the person sees of an answer, and what they are told.
    private func ask(
        _ feature: Feature, editing file: String? = nil, in opened: URL? = nil
    ) async throws -> (shown: String?, said: [AppNotification]) {
        let before = Set(NotificationManager.shared.notifications.map(\.id))
        let shown: String?
        switch feature {
        case .branchReview:
            let service = CodeReviewService(), git = GitService()
            git.refresh(projectRoot: project.path)
            await TestWait.until("the branch's name") { git.currentBranch == "topic" }
            service.startReview(gitService: git)
            await TestWait.until("the branch review's end") { !service.isReviewing }
            XCTAssertEqual(service.showReviewPanel, service.reviewResult != nil)
            shown = service.reviewResult?.summary
        case .pairReview:
            let service = PairReviewService(), git = GitService()
            git.refresh(projectRoot: project.path)
            service.startReview(gitService: git)
            await TestWait.until("the review's end") { !service.isReviewing }
            XCTAssertEqual(service.showReviewPanel, service.reviewResult != nil)
            shown = service.reviewResult
        case .inlineEdit:
            let documents = OpenDocuments(), split = EditorSplitState(), folder = (opened ?? project).path
            let document = try documents.open(file ?? project.appendingPathComponent("open.txt").path)
            defer { documents.closeAll() }
            let service = InlineEditService(documents: documents, split: split) {
                try await InlineEditService.askModel($0, filePath: $1, openProject: folder)
            }
            service.request(
                .init(instruction: "Change it", code: "marker-changed", range: NSRange(location: 0, length: 14)),
                in: split.focusedPane, of: document
            )
            await TestWait.until("the edit's end") { service.state(in: split.focusedPane, of: document) != .writing }
            if case .ready(let result) = service.state(in: split.focusedPane, of: document) {
                shown = result.editedCode
            } else {
                shown = nil
            }
        }
        return (shown, NotificationManager.shared.notifications.filter { !before.contains($0.id) })
    }

    private var runs: [Run] {
        let text = (try? String(contentsOf: root.appendingPathComponent("runs.txt"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Run.self, from: Data($0.utf8)) }
    }

    /// Chooses a model of the provider by hand, with high effort where there is a choice of effort.
    private func choose(_ provider: LLMProviderType) async throws -> LLMModel {
        let registry = ModelRegistry.shared, models = registry.modelsForProvider(provider)
        let thinking = models.first { registry.catalogEntry(for: $0)?.reasoningEffortLevels.contains("high") == true }
        let model = try XCTUnwrap(thinking ?? models.first, "no model of \(provider)")
        XCTAssertTrue(registry.selectModel(model, reasoningEffort: thinking == nil ? nil : "high"))
        await registry.waitForSelection()
        XCTAssertEqual(registry.effectiveSelectedReasoningEffort, provider == .groq ? "high" : nil)
        XCTAssertEqual(registry.selectedModel.id, model.id)
        return model
    }

    private func useStandInProgram() throws {
        let program = root.appendingPathComponent("harn")
        try Self.program.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        set("BURIN_HARN_BINARY", to: program.path)
        set("BURIN_TEST_FOLDER", to: root.path)
        set("BURIN_TEST_ANSWER", to: "")
    }

    private func startProvider() throws -> (endpoint: String, receipt: URL) {
        let receipt = root.appendingPathComponent("requests.json")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/privacy-model-server.py")
        let server = Process(), output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", fixture.path, receipt.path, String(ProcessInfo.processInfo.processIdentifier)]
        server.standardOutput = output
        try server.run()
        addTeardownBlock {
            server.terminate()
            server.waitUntilExit()
        }
        var address = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) { address.append(byte) }
        let endpoint = try XCTUnwrap(String(data: address, encoding: .utf8))
        XCTAssertTrue(endpoint.hasPrefix("http://127.0.0.1:"), endpoint)
        return (endpoint, receipt)
    }

    private func set(_ name: String, to value: String) {
        let previous = ProcessInfo.processInfo.environment[name]
        setenv(name, value, 1)
        addTeardownBlock {
            if let previous { setenv(name, previous, 1) } else { unsetenv(name) }
        }
    }

    private func write(_ text: String, to name: String) throws {
        try (text + "\n").write(to: project.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func commit(_ message: String) async throws {
        try await git(["add", "-A"])
        try await git(["-c", "user.name=t", "-c", "user.email=t@t.test", "-c", "commit.gpgsign=false", "commit", "-qm", message, "--allow-empty"])
    }

    private func git(_ arguments: [String]) async throws {
        let result = await GitService().runGitWithStatus(arguments, at: project.path)
        XCTAssertEqual(result.exitCode, 0, arguments.joined(separator: " "))
    }
}
