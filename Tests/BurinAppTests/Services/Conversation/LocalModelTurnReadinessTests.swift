import Foundation
import Network
import XCTest
import AcceptanceSupport
@testable import BurinApp
@testable import BurinCore

@MainActor
final class LocalModelTurnReadinessTests: XCTestCase {
    func testLiveTurnObservesOnceBeforeItsFirstInferenceRequest() async throws {
        let root = try makeTemporaryDirectory(prefix: "local-model-real-turn")
        try isolateRuntime(root: root)
        XCTAssertEqual(try PrivacyProfile.loadValidated().inferenceReach, .localOnly)
        var receipts = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { receipts.deleteLastPathComponent() }
        receipts.appendPathComponent(".build/local-readiness-proof/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        let modelID = "devstral-small-2:24b"
        for trial in 0..<3 {
            let ready = expectation(description: "loopback ready \(trial)")
            let endpoint = try LocalModelEndpoint(ready: ready, liveModel: modelID)
            defer { endpoint.stop() }
            await fulfillment(of: [ready], timeout: 5)
            setenv("OLLAMA_HOST", try XCTUnwrap(endpoint.baseURL), 1)
            if trial == 0 { await NotebookProbe.preserveModelSelection(in: self) }
            let registry = ModelRegistry.shared
            let model = try XCTUnwrap(registry.model(id: modelID, provider: .ollama))
            XCTAssertTrue(registry.selectModel(model))
            await registry.waitForSelection()
            XCTAssertEqual(registry.selectedProvider, .ollama)
            XCTAssertEqual(registry.selectedModelId, model.id)
            let project = root.appendingPathComponent("project-\(trial)")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let manager = try await makeManager(project: project)
            defer { manager.cancelCurrentOperation(); manager.workspaceRuntime.retire() }
            _ = await BurinSessionReadiness.shared.refresh(projectRoot: project.path)
            let tags = expectation(description: "turn inventory held \(trial)")
            let inference = expectation(description: "live model dispatch reached \(trial)")
            endpoint.beginTurn(tags: tags, inference: inference)
            let started = ProcessInfo.processInfo.systemUptime
            XCTAssertTrue(manager.startTurn("Say hello without using tools.", images: [], contentBlocks: []))
            await fulfillment(of: [tags], timeout: 30)
            let heldModelRequests = endpoint.inferenceCount
            XCTAssertEqual(heldModelRequests, 0, "a held inventory read must block model dispatch")
            endpoint.releaseInventory()
            await fulfillment(of: [inference], timeout: 60)
            let reached = ProcessInfo.processInfo.systemUptime
            XCTAssertEqual(manager.runtimeState.activeTestbenchExecutionPlan?.modelSource, .liveProvider)
            XCTAssertEqual(registry.selectedProvider, .ollama)
            XCTAssertEqual(registry.selectedModelId, model.id)
            try await stopTurn(of: manager)
            let requests = endpoint.requests
            let inventory = requests.filter { $0.phase == "turn" && $0.path == "/api/tags" }
            let inferenceRequests = requests.filter { $0.kind == "inference" }
            for request in inferenceRequests {
                let body = try JSONSerialization.jsonObject(with: Data(request.body.utf8)) as? [String: Any]
                XCTAssertEqual(body?["model"] as? String, modelID)
                XCTAssertNil(request.replied, "the loopback must never answer an inference request")
            }
            let receipt: [String: Any] = [
                "trial": trial, "model": model.id, "modelSource": "liveProvider",
                "inventoryRequests": inventory.count,
                "selectionRequests": requests.filter { $0.phase == "selection" }.count,
                "selectionInventoryRequests": requests.filter { $0.phase == "selection" && $0.path == "/api/tags" }.count,
                "heldModelRequests": heldModelRequests, "inferenceRequests": inferenceRequests.count,
                "warmupRequests": requests.filter { $0.kind == "warmup" }.count,
                "allRequests": requests.count,
                "inventoryPhaseSeconds": (inventory.last?.replied ?? reached) - (inventory.first?.received ?? reached),
                "startTurnToModelSeconds": reached - started,
                "requests": try JSONSerialization.jsonObject(with: JSONEncoder().encode(requests))
            ]
            try record(receipt, at: receipts.appendingPathComponent("trial-\(trial).json"))
            XCTAssertEqual(endpoint.inferenceCount, 1)
            XCTAssertEqual(inventory.count, 1, "the real IDE turn must reuse its inventory observation")
        }
    }

    /// A scripted turn used to have its chat named by the live model.
    func testAScriptedTurnAsksTheLiveModelNothingAndALaterLiveTurnNamesTheChat() async throws {
        let root = try makeTemporaryDirectory(prefix: "scripted-turn")
        try isolateRuntime(root: root)
        let modelID = "devstral-small-2:24b"
        let ready = expectation(description: "loopback ready")
        let endpoint = try LocalModelEndpoint(ready: ready, liveModel: modelID, answer: #"{"title": "Parser overview"}"#)
        defer { endpoint.stop() }
        await fulfillment(of: [ready], timeout: 5)
        setenv("OLLAMA_HOST", try XCTUnwrap(endpoint.baseURL), 1)
        await NotebookProbe.preserveModelSelection(in: self)
        XCTAssertTrue(ModelRegistry.shared.selectModel(try XCTUnwrap(ModelRegistry.shared.model(id: modelID, provider: .ollama))))
        await ModelRegistry.shared.waitForSelection()

        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let manager = try await makeManager(project: project)
        defer { manager.cancelCurrentOperation(); manager.workspaceRuntime.retire() }
        // A chat only in the list is not the pane's: its turn would begin another one.
        manager.startNewChat()
        let chat = try XCTUnwrap(manager.savedChatID)
        let script = root.appendingPathComponent("reply.jsonl")
        try """
        {"schemaVersion":1,"strictScopes":false}
        {"id":"other","scope":"default","consume":"sticky","match":"*","text":"ok"}
        {"id":"judge","scope":"completion.judge","consume":"sticky","match":"*",\
        "text":"{\\"verdict\\":\\"done\\",\\"detail\\":\\"Checked.\\"}"}
        {"id":"reply","scope":"agent.main","consume":"sticky","match":"*","text":"A scripted answer.\\n\\n##DONE##"}

        """.write(to: script, atomically: true, encoding: .utf8)
        let settings = TestbenchRunSettingsStore.shared
        settings.setMockFixturePath(script.path)
        settings.setMode(.mock)
        XCTAssertTrue(manager.startTurn("Explain how the parser of this project works", images: [], contentBlocks: []))
        await TestWait.until("the scripted answer") {
            !manager.isProcessing && manager.entries.contains { $0.text.contains("A scripted answer.") }
        }
        // What the app starts by itself beside a turn goes through the same runner.
        await askForInlineCompletion(in: project, model: modelID)
        _ = await NotificationSummaryService.summarize(
            event: .turnComplete, projectRoot: project.path, sessionTitle: "", detail: "Done.", model: "auto"
        )
        XCTAssertEqual(endpoint.requests.filter { $0.kind == "inference" }.map(\.path), [])

        // The end of a live turn, without the turn. Its request is the only one:
        // one from the scripted turn would name the chat first.
        settings.setMode(.live)
        manager.entries.append(ChatEntry(kind: .assistantText, text: "A live answer."))
        manager.finalizeAgentRun(ranOn: SessionTitleService.SessionRoute(provider: "ollama", model: modelID))
        await TestWait.until("a name for the chat", lastSeen: "\(endpoint.requests.map(\.path))") {
            manager.chatHistory.conversation(id: chat)?.title == "Parser overview"
        }
        let asked = endpoint.requests.filter { $0.kind == "inference" }
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(asked.allSatisfy { $0.body.contains("A live answer.") }, "the scripted turn asked the live model")

        // The same completion does reach the model now, so the silence above means something.
        await askForInlineCompletion(in: project, model: modelID)
        XCTAssertTrue(endpoint.requests.contains { $0.kind == "inference" && $0.body.contains("let parsed") })
    }

    private func askForInlineCompletion(in project: URL, model: String) async {
        let route = CompletionModelRoute(provider: .ollama, modelID: model)
        let runner = await LightweightPipelineRunner(
            projectRoot: project.path, extraEnvironment: CompletionModelSettings.harnEnvironment(for: route)
        )
        _ = try? await runner.run(pipeline: "oneshot/ghost-text", input: .dict([
            "prefix": .string("let parsed = "), "suffix": .string(""), "language": .string("swift"), "path": .string(""),
            "selected_model": .string(model), "selected_provider": .string(route.providerName)
        ]), timeout: 60)
    }

    /// The button that leaves prepared answers only changes the setting. The
    /// next message is the first thing the model receives.
    func testUseARealModelSendsNothingUntilTheNextMessage() async throws {
        let root = try makeTemporaryDirectory(prefix: "prepared-answers-to-live")
        try isolateRuntime(root: root)
        let modelID = "devstral-small-2:24b"
        let ready = expectation(description: "loopback ready")
        let endpoint = try LocalModelEndpoint(ready: ready, liveModel: modelID)
        defer { endpoint.stop() }
        await fulfillment(of: [ready], timeout: 5)
        setenv("OLLAMA_HOST", try XCTUnwrap(endpoint.baseURL), 1)
        await NotebookProbe.preserveModelSelection(in: self)
        XCTAssertTrue(ModelRegistry.shared.selectModel(try XCTUnwrap(ModelRegistry.shared.model(id: modelID, provider: .ollama))))
        await ModelRegistry.shared.waitForSelection()
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let answers = root.appendingPathComponent("answers.jsonl")
        try "{}\n".write(to: answers, atomically: true, encoding: .utf8)
        let manager = try await makeManager(project: project)
        defer { manager.cancelCurrentOperation(); manager.workspaceRuntime.retire() }
        let store = TestbenchRunSettingsStore.shared
        store.setMode(.mock)
        store.setMockFixturePath(answers.path)
        let panel = LLMPanelView(conversation: manager, harnSidebarStore: HarnOrchestratorSidebarStore())
        let button = try XCTUnwrap(panel.statusBanner?.action, "a chat on prepared answers offers a real model")

        button.perform()
        XCTAssertEqual(store.settings.mode, .live)
        // The same check the button starts, and time for anything it might send.
        _ = await BurinSessionReadiness.shared.refresh(projectRoot: project.path, modelSource: .liveProvider)
        try await Task.sleep(for: .seconds(1))
        // Asking a local server which models it has is a GET. Nothing may carry content.
        XCTAssertEqual(endpoint.requests.filter { $0.method != "GET" }.map(\.path), [])
        XCTAssertFalse(manager.isProcessing)
        XCTAssertTrue(manager.entries.isEmpty)

        // The same server does see the next message, so the silence above means something.
        let tags = expectation(description: "turn inventory")
        let inference = expectation(description: "the message reached the model")
        endpoint.beginTurn(tags: tags, inference: inference)
        XCTAssertTrue(manager.startTurn("Say hello without using tools.", images: [], contentBlocks: []))
        await fulfillment(of: [tags], timeout: 30)
        endpoint.releaseInventory()
        await fulfillment(of: [inference], timeout: 60)
        try await stopTurn(of: manager)
    }

    /// Burin used to run the message on another local model instead.
    func testALlamaServerThatIsNotRunningKeepsTheChosenModelAndOffersAnother() async throws {
        let root = try makeTemporaryDirectory(prefix: "llama-server-off")
        try isolateRuntime(root: root)
        setenv("LLAMACPP_BASE_URL", "http://127.0.0.1:1", 1)
        unsetenv("BURIN_AUTO_START_LLAMACPP")
        await NotebookProbe.preserveModelSelection(in: self)
        let registry = ModelRegistry.shared
        let model = try XCTUnwrap(registry.model(id: "qwen3.6-35b-a3b-ud-q4-k-xl", provider: .llamacpp))
        XCTAssertTrue(registry.selectModel(model))
        await registry.waitForSelection()
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let manager = try await makeManager(project: project)
        defer { manager.cancelCurrentOperation(); manager.workspaceRuntime.retire() }

        XCTAssertTrue(manager.startTurn("Say hello without using tools.", images: [], contentBlocks: []))
        // A message is accepted before its turn counts as running.
        await TestWait.until("the end of the turn", lastSeen: "\(manager.entries.map(\.text))") {
            !manager.admittingTurn && !manager.isProcessing
        }

        XCTAssertEqual(registry.selectedModel, model)
        let stop = try XCTUnwrap(manager.entries.last)
        XCTAssertEqual(stop.stoppedModel, model, stop.text)
        XCTAssertTrue(manager.offersRetry(at: stop), stop.text)
    }

    /// In a trusted folder Harn records files for rewind, by message id.
    func testARetryReachesTheModelInATrustedFolder() async throws {
        try await assertRetryReachesTheModel(.trusted)
    }

    func testARetryReachesTheModelInAnUntrustedFolder() async throws {
        try await assertRetryReachesTheModel(.untrusted)
    }

    /// Once Harn holds an answer, the retry has to take its place.
    func testARetryOfAnAnsweredMessageSendsItOnceInATrustedFolder() async throws {
        try await assertRetryReachesTheModel(.trusted, answer: "Hello.\n\n##DONE##")
    }

    func testARetryOfAnAnsweredMessageSendsItOnceInAnUntrustedFolder() async throws {
        try await assertRetryReachesTheModel(.untrusted, answer: "Hello.\n\n##DONE##")
    }

    /// Retry must still replace the answer after a restart.
    func testARetryAfterARestartSendsTheMessageOnce() async throws {
        try await assertRetryReachesTheModel(.trusted, answer: "Hello.\n\n##DONE##", before: .restart)
    }

    /// A reopened chat shows a message before Harn has said where it stands.
    func testARetryAfterARestartWithoutAHistoryPositionSendsTheMessageOnce() async throws {
        try await assertRetryReachesTheModel(.untrusted, answer: "Hello.\n\n##DONE##", before: .restartWithoutPosition)
    }

    /// Cutting at a guessed place would lose messages, so the retry stops instead.
    func testARetryOfAMessageHarnDoesNotHoldStopsAndSaysSo() async throws {
        try await assertRetryReachesTheModel(.trusted, answer: "Hello.\n\n##DONE##", before: .unknownID)
    }

    private enum BeforeRetry { case nothing, restart, restartWithoutPosition, unknownID }

    /// Without `answer` the first run is stopped before the model says anything.
    private func assertRetryReachesTheModel(
        _ trust: WorkspaceTrustLevel, answer: String? = nil,
        before: BeforeRetry = .nothing
    ) async throws {
        let root = try makeTemporaryDirectory(prefix: "retry-after-stop")
        try isolateRuntime(root: root)
        // Naming the chat streams too. It would count as the agent asking again.
        try SessionTitleSettings.update { $0.mode = .off }
        let modelID = "devstral-small-2:24b"
        let ready = expectation(description: "loopback ready")
        let endpoint = try LocalModelEndpoint(
            ready: ready, liveModel: modelID, answer: answer ?? "Hello.", holdAgentResponse: answer == nil
        )
        defer { endpoint.stop() }
        await fulfillment(of: [ready], timeout: 5)
        setenv("OLLAMA_HOST", try XCTUnwrap(endpoint.baseURL), 1)
        await NotebookProbe.preserveModelSelection(in: self)
        XCTAssertTrue(ModelRegistry.shared.selectModel(try XCTUnwrap(ModelRegistry.shared.model(id: modelID, provider: .ollama))))
        await ModelRegistry.shared.waitForSelection()
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let manager = try await makeManager(project: project)
        _ = WorkspaceTrustStore.shared.setTrustLevel(trust, forProjectRoot: project.path)
        defer { manager.cancelCurrentOperation(); manager.workspaceRuntime.retire() }
        endpoint.releaseInventory()

        let message = "Say hello without using tools."
        XCTAssertTrue(manager.startTurn(message, images: [], contentBlocks: []))
        guard await requestArrives(1, at: endpoint, for: manager) else { return XCTFail("the first message: \(texts(manager))") }
        if answer != nil {
            await TestWait.until("the first answer") { !manager.isProcessing }
            XCTAssertTrue(texts(manager).contains { $0.contains("Hello.") }, "the first answer: \(texts(manager))")
        }
        await stopAndWait(manager)

        let earlier = endpoint.agentRequests.count
        let bubble = try XCTUnwrap(manager.entries.last { $0.kind == .userMessage })
        switch before {
        case .nothing: break
        case .restart: manager.workspaceRuntime.retire()
        case .restartWithoutPosition:
            manager.workspaceRuntime.retire()
            XCTAssertNotNil(bubble.callerMessageId)
            manager.tree.updateEntry(id: bubble.id) { $0.historyAnchor = nil }
        case .unknownID:
            return await assertRetryOfAnUnknownMessageStops(bubble, in: manager, at: endpoint)
        }
        manager.retryLastResponse()
        let retried = await requestArrives(earlier + 1, at: endpoint, for: manager)
        XCTAssertTrue(retried, "the retry ended without asking the model. The chat shows: \(texts(manager))")
        if retried {
            let asked = endpoint.agentRequests.map(\.body)
            for request in [asked[0], asked[earlier]] {
                XCTAssertEqual(request.components(separatedBy: message).count - 1, 1, "model: \(outline(request))")
            }
        }
        XCTAssertFalse(texts(manager).contains { $0.contains(L10n.Chat.messageNotInHistory) }, "the chat shows: \(texts(manager))")
        if answer != nil { await manager.agentTask?.value }
        await stopAndWait(manager)
        XCTAssertEqual(manager.entries.filter { $0.kind == .userMessage }.map(\.text), [message])

        // Whether the chat still works afterwards.
        let asked = endpoint.agentRequests.count
        XCTAssertTrue(manager.startTurn("Now say goodbye.", images: [], contentBlocks: []))
        let next = await requestArrives(asked + 1, at: endpoint, for: manager)
        XCTAssertTrue(next, "the next message did not reach the model either. The chat shows: \(texts(manager))")
        await stopAndWait(manager)

        let resent = try XCTUnwrap(manager.tree.nodes[bubble.id]?.entry)
        if answer != nil {
            XCTAssertNotNil(resent.historyAnchor, "the message must stay one that can be rewound")
            XCTAssertNotEqual(resent.callerMessageId, bubble.callerMessageId)
            XCTAssertTrue(texts(manager).contains { $0.contains("Hello.") }, "the first answer stays in the chat")
        }
        let rows = try await reopenedChat(of: manager, endingWith: "Now say goodbye.")
        XCTAssertEqual(rows.filter { $0.kind == "user" }.map(\.text), [message, "Now say goodbye."])
        guard answer != nil else { return }
        // The chat may not show an answer that the model doesn't know, or hide one that it does.
        let shown = rows.filter { $0.kind == "assistant" && $0.text.contains("Hello.") }.count
        // A turn may also ask small side questions. The longest request carries the history.
        let requests = endpoint.agentRequests[asked...].map { outline($0.body) }
        let told = requests.max { $0.count < $1.count } ?? []
        let known = told.filter { $0.hasPrefix("assistant: ") && $0.contains("Hello.") }.count
        XCTAssertEqual(shown, known, "chat: \(rows.map(\.text)), model: \(told)")
        XCTAssertEqual(known, 1)
    }

    private func assertRetryOfAnUnknownMessageStops(
        _ bubble: ChatEntry, in manager: ConversationManager, at endpoint: LocalModelEndpoint
    ) async {
        let earlier = endpoint.agentRequests.count
        XCTAssertNotNil(bubble.historyAnchor)
        manager.tree.updateEntry(id: bubble.id) { $0.callerMessageId = "unknown" }
        manager.retryLastResponse()
        await manager.agentTask?.value
        XCTAssertEqual(endpoint.agentRequests.count, earlier, "the model must not be asked")
        let reason = L10n.Chat.messageNotInHistory
        await TestWait.until("the reason in the chat") { self.texts(manager).contains { $0.contains(reason) } }
        XCTAssertTrue(texts(manager).contains { $0.contains(reason) }, "the chat shows: \(texts(manager))")
    }

    /// The saved rows up to the person's message `last`, after quitting: Harn's
    /// processes are gone, and a new chat list knows only what Harn has stored.
    private func reopenedChat(of manager: ConversationManager, endingWith last: String) async throws -> ArraySlice<SavedMessage> {
        let session = try XCTUnwrap(manager.representedSessionID)
        manager.workspaceRuntime.retire()
        await ProjectSessionServer.shared.stopAll()
        let history = ChatHistoryService(projectRoot: manager.projectRoot)
        await history.load()
        let chat = try XCTUnwrap(history.conversations.first { $0.canonicalSessionID == session }?.id)
        history.hydrateChats([chat])
        func rows() -> [SavedMessage] { history.conversation(id: chat)?.messages ?? [] }
        func end() -> Int? { rows().lastIndex { $0.kind == "user" && $0.text == last } }
        await TestWait.until("the saved chat") { end() != nil && !history.hydratingChats.contains(chat) }
        return rows()[...(try XCTUnwrap(end()))]
    }

    /// Waits until the agent itself has asked the model `count` times.
    private func requestArrives(_ count: Int, at endpoint: LocalModelEndpoint, for manager: ConversationManager) async -> Bool {
        await TestWait.until("request \(count) or the end of the run") {
            // A new message is not "processing" until its hooks have run.
            endpoint.agentRequests.count >= count || !(manager.isProcessing || manager.admittingTurn)
        }
        return endpoint.agentRequests.count >= count
    }

    private func stopAndWait(_ manager: ConversationManager) async {
        let running = manager.agentTask
        if manager.isProcessing || manager.admittingTurn { manager.cancelCurrentOperation() }
        await running?.value
    }

    /// Who said what in a model request, without the long instructions.
    private func outline(_ body: String) -> [String] {
        let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        return (json?["messages"] as? [[String: Any]] ?? []).map {
            "\($0["role"] ?? "?"): \(String(describing: $0["content"] ?? "").prefix(120))"
        }
    }

    private func texts(_ manager: ConversationManager) -> [String] { manager.entries.map(\.text) }

    private func stopTurn(of manager: ConversationManager) async throws {
        let bridge = try XCTUnwrap(manager.activeVMBridge)
        let running = try XCTUnwrap(manager.agentTask)
        manager.cancelCurrentOperation()
        manager.workspaceRuntime.retire()
        let settled = MutexBox(initialState: false)
        Task { await running.value; settled.withLock { $0 = true } }
        let deadline = Date().addingTimeInterval(30)
        while bridge.isRunning || bridge.isPromptRequestPending || !settled.withLock({ $0 }) {
            guard Date() < deadline else { return XCTFail("cancelled loopback turn retained its runtime") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func makeManager(project: URL) async throws -> ConversationManager {
        _ = WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project.path)
        let manager = ConversationManager(defaults: try XCTUnwrap(TestUserDefaults.suite("LocalModelTurn-\(UUID())")))
        manager.configure(apiKey: "", projectRoot: project.path)
        await manager.chatHistory.load()
        manager.chatHistory.createConversation(title: "Local readiness")
        TestbenchRunSettingsStore.shared.configure(projectRoot: project.path)
        TestbenchRunSettingsStore.shared.setMode(.live)
        return manager
    }

    private func record(_ receipt: [String: Any], at url: URL) throws {
        var receipt = receipt
        receipt["receiptPath"] = url.path
        let data = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
        try data.write(to: url)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = url.lastPathComponent
        attachment.lifetime = .keepAlways
        add(attachment)
        let summaryData = try JSONSerialization.data(withJSONObject: receipt.filter { $0.key != "requests" }, options: [.sortedKeys])
        FileHandle.standardOutput.write(Data("LOCAL_TURN_READINESS ".utf8) + summaryData + Data("\n".utf8))
    }

    private func isolateRuntime(root: URL) throws {
        let keys = ["BURIN_HOME", "HARN_STATE_DIR", "OLLAMA_HOST", "BURIN_LLM_MOCK_PATH", "HARN_LLM_MOCK_PATH", "BURIN_SKIP_KEYCHAIN",
                    "LLAMACPP_BASE_URL", "BURIN_AUTO_START_LLAMACPP"]
        let previous = keys.map { ($0, getenv($0).map { String(cString: $0) }) }
        addTeardownBlock {
            for (key, value) in previous {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        setenv("BURIN_HOME", root.appendingPathComponent("home").path, 1)
        setenv("HARN_STATE_DIR", root.appendingPathComponent("state").path, 1)
        setenv("BURIN_SKIP_KEYCHAIN", "1", 1)
        unsetenv("BURIN_LLM_MOCK_PATH")
        unsetenv("HARN_LLM_MOCK_PATH")
        try PrivacyProfile.update { $0.inferenceReach = .localOnly }
    }
}

final class LocalModelEndpoint: @unchecked Sendable {
    struct Request: Codable {
        let phase: String
        let method: String
        let path: String
        let body: String
        let kind: String
        /// Only the agent streams. Its helpers, such as the one that sorts a
        /// message by task, wait for a whole answer.
        let isStreamed: Bool
        let received: Double
        var replied: Double?
    }

    private struct State {
        var tags = 0
        var nextTags: XCTestExpectation?
        var pending: (NWConnection, Int)?
        var warmup: (NWConnection, Int)?
        var nextWarmup: XCTestExpectation?
        var inference: XCTestExpectation?
        var phase = "selection"
        var inventoryReleased = false
        var requests: [Request] = []
        var connections: [NWConnection] = []
    }
    private let state = MutexBox<State>(initialState: State())
    private let listener: NWListener
    private let liveModel: String?
    private let answer: String?
    private let holdAgentResponse: Bool

    /// A held agent response still lets preparatory requests finish.
    init(ready: XCTestExpectation, liveModel: String? = nil, answer: String? = nil, holdAgentResponse: Bool = false) throws {
        self.liveModel = liveModel
        self.answer = answer
        self.holdAgentResponse = holdAgentResponse
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.state.withLock { $0.connections.append(connection) }
            connection.start(queue: .global())
            self.receive(connection)
        }
        listener.start(queue: .global())
    }

    private func receive(_ connection: NWConnection, accumulated: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, let data, error == nil else { connection.cancel(); return }
            let bytes = accumulated + data
            guard let headerEnd = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if !complete { self.receive(connection, accumulated: bytes) } else { connection.cancel() }
                return
            }
            guard let header = String(bytes: bytes[..<headerEnd.lowerBound], encoding: .utf8) else {
                connection.cancel(); return
            }
            let length = header.components(separatedBy: "\r\n").first {
                $0.lowercased().hasPrefix("content-length:")
            }.flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard bytes.count >= headerEnd.upperBound + length else {
                if !complete { self.receive(connection, accumulated: bytes) } else { connection.cancel() }
                return
            }
            let parts = header.components(separatedBy: "\r\n")[0].split(separator: " ")
            guard parts.count >= 2 else { connection.cancel(); return }
            guard let body = String(bytes: bytes[headerEnd.upperBound...], encoding: .utf8) else {
                connection.cancel(); return
            }
            self.handle(connection, method: String(parts[0]), path: String(parts[1]), body: body)
        }
    }

    private func handle(_ connection: NWConnection, method: String, path: String, body: String) {
        let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        let warmup = method == "POST" && path == "/api/generate"
            && json?["prompt"] as? String == "" && json?["messages"] == nil
        let inference = method == "POST" && !warmup
            && ["/api/chat", "/v1/chat/completions", "/api/generate"].contains(path)
        let isStreamed = inference && json?["stream"] as? Bool == true
        let index = state.withLock { value in
            value.requests.append(Request(phase: value.phase, method: method, path: path, body: body,
                                          kind: inference ? "inference" : warmup ? "warmup" : "inventory",
                                          isStreamed: isStreamed,
                                          received: ProcessInfo.processInfo.systemUptime))
            return value.requests.count - 1
        }
        if method == "GET", path == "/api/tags" {
            let result = state.withLock { value in
                value.tags += 1
                let signal = value.nextTags
                value.nextTags = nil
                let auto = liveModel != nil && (value.phase == "selection" || value.inventoryReleased)
                if !auto { value.pending = (connection, index) }
                return (signal, auto)
            }
            result.0?.fulfill()
            if result.1 { inventoryReply(connection, index: index) }
        } else if warmup {
            let signal = state.withLock { value in value.warmup = (connection, index); return value.nextWarmup }
            signal?.fulfill()
            if liveModel != nil { reply(connection, index: index, status: 200, body: #"{"done":true}"#) }
        } else if inference {
            state.withLock { $0.inference }?.fulfill()
            let message = answer.flatMap { try? JSONEncoder().encode(["role": "assistant", "content": $0]) }
            guard let message, let model = liveModel else { return }
            let text = String(bytes: message, encoding: .utf8) ?? ""
            if path != "/v1/chat/completions" {
                reply(connection, index: index, status: 200,
                      body: "{\"model\":\"\(model)\",\"message\":\(text),\"done\":true,\"done_reason\":\"stop\"}\n")
            } else if isStreamed {
                guard !holdAgentResponse else { return }
                stream(connection, index: index, model: model, message: text)
            } else {
                let choice = "{\"index\":0,\"message\":\(text),\"finish_reason\":\"stop\"}"
                reply(connection, index: index, status: 200, body: "{\"model\":\"\(model)\",\"choices\":[\(choice)]}")
            }
        } else if liveModel != nil, method == "GET", path == "/api/ps" {
            reply(connection, index: index, status: 200, body: #"{"models":[]}"#)
        } else {
            connection.cancel()
        }
    }

    private func inventoryReply(_ connection: NWConnection, index: Int) {
        let model = liveModel ?? ""
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(150)) { [self] in
            reply(connection, index: index, status: 200, body: "{\"models\":[{\"name\":\"\(model)\"}]}")
        }
    }

    private func stream(_ connection: NWConnection, index: Int, model: String, message: String) {
        func part(_ choices: String) -> String {
            "data: {\"object\":\"chat.completion.chunk\",\"model\":\"\(model)\",\"choices\":[\(choices)]}\n\n"
        }
        let body = part("{\"index\":0,\"delta\":\(message),\"finish_reason\":null}")
            + part("{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}") + "data: [DONE]\n\n"
        state.withLock { $0.requests[index].replied = ProcessInfo.processInfo.systemUptime }
        let text = "HTTP/1.1 200 Fixture\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" + body
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private func reply(_ connection: NWConnection, index: Int, status: Int, body: String) {
        state.withLock { $0.requests[index].replied = ProcessInfo.processInfo.systemUptime }
        let response = "HTTP/1.1 \(status) Fixture\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    var baseURL: String? { listener.port.map { "http://127.0.0.1:\($0.rawValue)" } }
    var tagsCount: Int { state.withLock { $0.tags } }
    var requests: [Request] { state.withLock { $0.requests } }
    var inferenceCount: Int {
        requests.filter { $0.kind == "inference" }.count
    }
    /// What the agent itself asked, with the history of the chat.
    var agentRequests: [Request] { requests.filter(\.isStreamed) }
    func beginTurn(tags: XCTestExpectation, inference: XCTestExpectation) {
        state.withLock { $0.phase = "turn"; $0.nextTags = tags; $0.inference = inference }
    }
    func releaseInventory() {
        let pending = state.withLock { value in value.inventoryReleased = true; let pending = value.pending; value.pending = nil; return pending }
        if let pending { inventoryReply(pending.0, index: pending.1) }
    }
    func expectTags(_ signal: XCTestExpectation) { state.withLock { $0.nextTags = signal } }
    func expectWarmup(_ signal: XCTestExpectation) { state.withLock { $0.nextWarmup = signal } }
    func finishWarmup() { state.withLock { $0.warmup?.0.cancel(); $0.warmup = nil } }
    func respond(status: Int, body: String) {
        let pending = state.withLock { value in let pending = value.pending; value.pending = nil; return pending }
        if let pending { reply(pending.0, index: pending.1, status: status, body: body) }
    }
    func stop() { state.withLock { $0.connections.forEach { $0.cancel() } }; listener.cancel() }
}
