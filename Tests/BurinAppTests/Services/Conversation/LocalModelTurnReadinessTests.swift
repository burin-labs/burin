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

    /// With `answer` the model says that to every question; without, nothing.
    init(ready: XCTestExpectation, liveModel: String? = nil, answer: String? = nil) throws {
        self.liveModel = liveModel
        self.answer = answer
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
        let index = state.withLock { value in
            value.requests.append(Request(phase: value.phase, method: method, path: path, body: body,
                                          kind: inference ? "inference" : warmup ? "warmup" : "inventory",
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
            if let message, let model = liveModel {
                let text = String(bytes: message, encoding: .utf8) ?? ""
                reply(connection, index: index, status: 200,
                      body: "{\"model\":\"\(model)\",\"message\":\(text),\"done\":true,\"done_reason\":\"stop\"}\n")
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
