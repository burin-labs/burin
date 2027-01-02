import AcceptanceSupport
import XCTest
@testable import BurinCore

/// Save before a turn exists and check both the session store and the model input.
@MainActor
final class SavedMessageIntegrationTests: XCTestCase {
    private var root: URL!
    private var runtime: HarnWorkspaceRuntime!
    private var chat: String?
    private var waiting: String?

    override func setUp() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("saved-message-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try """
        import { agent_loop } from "std/agent/loop"
        pipeline default(harness: Harness) {
          const sent = harness.runtime.prompt_content()
          const brief = if harness.fs.exists("add-brief") { [{type: "text", text: "A brief."}] } else { [] }
          const content = brief + sent
          // Burin's own pipeline opens with the blocks when something is attached.
          const attached = if len(content) > 1 { {initial_user_content: content} } else { {} }
          agent_loop(harness, prompt, nil, {provider: "mock", model: "saved-message"} + attached)
          harness.stdio.println("requests:" + json_stringify(harness.llm.mock_calls()))
        }
        """.write(to: root.appendingPathComponent("chat.harn"), atomically: true, encoding: .utf8)
        runtime = HarnWorkspaceRuntime()
    }

    override func tearDown() async throws {
        runtime?.retire()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testTheTurnGoesOnInTheChatItsMessageWasSavedIn() async throws {
        try await assertModelGets(["one"], sending: "one")
        let saved = try await save("two")
        XCTAssertEqual(saved, chat)
        try await assertModelGets(["one", "two"], sending: "two")
        try await assertModelGets(["one", "two", "three"], sending: "three")
    }

    func testAMessageWhoseTurnNeverCameStaysAheadOfTheNext() async throws {
        try await assertModelGets(["one"], sending: "one")
        _ = try await save("lost")
        try await assertModelGets(["one", "lost", "two"], sending: "two")
    }

    func testTheNextMessageIsSavedWhileTheLastOnesPreparationStillEnds() async throws {
        try await assertModelGets(["one"], sending: "one")
        _ = try await save("lost")
        _ = try await save("two")
        try await assertModelGets(["one", "lost", "two"], sending: "two")
    }

    func testAChangedKeyAnswersTheSavedMessageInANewProcess() async throws {
        try await assertModelGets(["one"], sending: "one")
        _ = try await save("two")
        try await assertModelGets(["one", "two"], sending: "two", environment: ["SAVED_MESSAGE_TEST": "changed"])
    }

    func testAProcessThatEndedAfterTheSaveLosesNothing() async throws {
        try await assertModelGets(["one"], sending: "one")
        _ = try await save("two")
        runtime.retire()
        try await assertModelGets(["one", "two"], sending: "two")
    }

    func testANewChatHoldsItsFirstMessage() async throws {
        let saved = try await save("new")
        XCTAssertNotNil(saved)
        try await assertModelGets(["new"], sending: "new")
    }

    /// Burin's pipeline puts a reading brief before some attachments. Harn then
    /// replaces the saved row, and a phone asks for the message by its id.
    func testAMessageThePipelineAddsToIsFoundOnce() async throws {
        try Data().write(to: root.appendingPathComponent("add-brief"))
        _ = try await save("two")
        _ = try await turn("two")
        let found = try HarnCanonicalSessionStore(projectRoot: root).userMessages(callerID: "message-two")
        XCTAssertEqual(found.count, 1)
        let content = try XCTUnwrap(found.first).content
        XCTAssertTrue("\(content.blocks)".contains("A brief."), "the version the model was given")
    }

    private func save(_ text: String) async throws -> String? {
        let messageID = "message-\(text)"
        let saved = try await HarnSavedMessage.save(
            UserTurnContent(prompt: text), messageID: messageID, sessionID: chat,
            projectRoot: root.path, environment: [:]
        )
        let messages = try HarnCanonicalSessionStore(projectRoot: root).userMessages(callerID: messageID)
        XCTAssertEqual(messages.map(\.content.prompt), [text], "stored before the turn starts")
        XCTAssertEqual(messages.map(\.sessionID), [saved.sessionId])
        chat = saved.sessionId
        waiting = text
        return chat
    }

    private func acquire(_ environment: [String: String]) async throws -> HarnWorkspaceRuntime.Lease {
        let launcher = HarnVMBridge.findRuntimeLauncher()
        _ = try SubprocessIntegrationTestSupport.requireResolved(launcher?.binaryPath, named: "IDE runtime")
        return try await runtime.acquire(
            launcher: XCTUnwrap(launcher),
            config: HarnVMConfig(timeoutSeconds: 60, extraEnvironment: environment.merging(["BURIN_SKIP_KEYCHAIN": "1"]) { $1 }),
            pipelinePath: root.appendingPathComponent("chat.harn").path, projectRoot: root.path, mode: nil
        )
    }

    private func assertModelGets(
        _ expected: [String], sending text: String, environment: [String: String] = [:],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let messages = try await turn(text, environment: environment, file: file, line: line)
        let known = ["one", "two", "three", "lost", "new"]
        let got = messages.filter { $0["role"]?.stringValue == "user" }
            .compactMap { $0["content"]?.stringValue }.filter(known.contains)
        XCTAssertEqual(got, expected, file: file, line: line)
        // `userMessages` counts rows, and looks in every chat of the project.
        let rows = try expected.map { try HarnCanonicalSessionStore(projectRoot: root).userMessages(callerID: "message-\($0)").count }
        XCTAssertEqual(rows, expected.map { _ in 1 }, "each message is stored once", file: file, line: line)
    }

    /// Runs a turn and returns the messages the model was given.
    private func turn(
        _ text: String, environment: [String: String] = [:],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> [ACPValue] {
        let lease = try await acquire(environment)
        defer { runtime.release(lease) }
        let output = MutexBox(initialState: "")
        lease.turn.bridge.onNotification = { _, params in
            if let text = params?["update"]?["content"]?["text"]?.stringValue { output.withLock { $0 += text } }
        }
        let receipt = try await lease.turn.run(.init(
            pipelinePath: root.appendingPathComponent("chat.harn").path, task: text, projectRoot: root.path,
            promptContent: waiting == text ? [] : nil, promptMessageId: "message-\(text)",
            sessionStart: chat.map { .resume($0) } ?? .new
        ))
        waiting = nil
        chat = lease.turn.bridge.sessionId
        XCTAssertEqual(receipt.promptStopReason, "end_turn", file: file, line: line)
        let printed = output.withLock { $0 }
        let requests = try XCTUnwrap(printed.components(separatedBy: "requests:").last)
        let calls = try JSONDecoder().decode([ACPValue].self, from: Data(requests.utf8))
        return try XCTUnwrap(calls.last?["messages"]?.arrayValue)
    }
}
