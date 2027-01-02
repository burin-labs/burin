import AcceptanceSupport
import BurinCore
import CSQLite
import XCTest
@testable import BurinApp

/// A sent message is saved before its turn is prepared. Whatever then keeps the
/// turn from starting, the message stays, can be answered later, and doesn't
/// stand in the way of the next one.
extension TwoProjectsTests {
    func testRetryOfAnAnswerReplacesTheMessageOnceAfterReopening() async throws {
        let pane = try await paneWithARunningProcess()
        try await reopenTheChat(in: pane)
        let old = try XCTUnwrap(pane.manager.entries.last { $0.kind == .userMessage })
        let originalID = try XCTUnwrap(old.callerMessageId)
        pane.manager.retryLastResponse()
        try await waitUntil("the new reply") { !pane.manager.isProcessing }
        try assertAnswered(in: pane)
        let latest = try XCTUnwrap(pane.manager.entries.last { $0.kind == .userMessage })
        XCTAssertNotEqual(latest.callerMessageId, originalID)
        XCTAssertEqual(pane.questions, ["An earlier question"])
        try await reopenTheChat(in: pane)
        try assertStoredOnce("An earlier question", in: pane)
        try assertAnswered(in: pane)
        try await assertTheNextMessageWorks(after: ["An earlier question"], in: pane)
    }

    func testASessionHookCanStopTheTurnAndLeaveTheMessageForRetry() async throws {
        let pane = try await paneWithARunningProcess()
        try setHook("echo not-now 1>&2; exit 2", in: pane)
        startTurn("Keep me", in: pane)
        try await waitUntil("the refusal") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
        try assertUnanswered("Keep me", in: pane)

        try await reopenTheChat(in: pane)
        try assertUnanswered("Keep me", in: pane)

        try setHook("true", in: pane)
        pane.manager.retryLastResponse()
        try await waitUntil("the reply") { !pane.manager.isProcessing }
        try assertAnswered(in: pane)
        try await assertTheNextMessageWorks(after: ["An earlier question", "Keep me"], in: pane)
    }

    func testAMessageStoppedBeforeItsTurnIsKept() async throws {
        let pane = try await paneWithARunningProcess()
        // Holds the turn before it starts, until Stop.
        try setHook("sleep 20", in: pane)
        startTurn("Keep me", in: pane)
        try await waitUntil("the save") { pane.manager.entries.contains { $0.text == "Keep me" && $0.callerMessageId != nil } }
        XCTAssertTrue(pane.manager.isProcessing, "stopped while the turn is prepared")
        pane.manager.cancelCurrentOperation()
        try await waitUntil("the stop") { !pane.manager.isProcessing }
        try assertUnanswered("Keep me", in: pane)
        try setHook("true", in: pane)
        try await assertTheNextMessageWorks(after: ["An earlier question", "Keep me"], in: pane)
    }

    func testTheFirstMessageSurvivesAStopBeforeTheRuntimeStarts() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha")
        let marker = pane.folder.appendingPathComponent("session-started")
        try requireInside(pane.folder, marker.path)
        try setHook("touch '\(marker.path)'; sleep 20", in: pane)
        startTurn("Keep me", in: pane)
        try await waitUntil("the session hook") {
            FileManager.default.fileExists(atPath: marker.path)
        }
        XCTAssertTrue(pane.manager.isProcessing)
        try assertStoredOnce("Keep me", in: pane)
        let session = try XCTUnwrap(pane.manager.representedSessionID)
        pane.manager.cancelCurrentOperation()
        pane.manager.workspaceRuntime.retire()
        try assertUnanswered("Keep me", in: pane)
        try await reopenTheChat(in: pane)
        XCTAssertEqual(pane.manager.representedSessionID, session)
        try assertUnanswered("Keep me", in: pane)
        try setHook("true", in: pane)
        pane.manager.retryLastResponse()
        try await waitUntil("the reply") { !pane.manager.isProcessing }
        try assertAnswered(in: pane)
        XCTAssertEqual(pane.manager.representedSessionID, session)
        XCTAssertEqual(pane.questions, ["Keep me"])
        try assertStoredOnce("Keep me", in: pane)
        try await assertTheNextMessageWorks(after: ["Keep me"], in: pane)
    }

    /// Stop arrives while Harn is still writing the message.
    func testStopDuringTheSaveKeepsTheMessage() async throws {
        let pane = try await paneWithARunningProcess()
        let release = try holdTheStore(of: pane)
        startTurn("Keep me", in: pane)
        try await waitUntil("the message on screen") { pane.questions.last == "Keep me" }
        await settle(0.3)
        XCTAssertNil(pane.manager.entries.last { $0.kind == .userMessage }?.callerMessageId, "not saved yet")
        pane.manager.cancelCurrentOperation()
        await settle(0.3)
        release()
        try await waitUntil("the save") { pane.manager.entries.last { $0.kind == .userMessage }?.callerMessageId != nil }
        try assertUnanswered("Keep me", in: pane)
        try await assertTheNextMessageWorks(after: ["An earlier question", "Keep me"], in: pane)
    }

    func testStopDuringARefusedSaveOffersOneRetry() async throws {
        let pane = try await paneWithARunningProcess()
        let release = try holdTheStore(of: pane, beforeRelease: """
            CREATE TRIGGER reject_message BEFORE INSERT ON session_events
            WHEN NEW.actor = 'user' BEGIN SELECT RAISE(ABORT, 'The store refused the message'); END
            """)
        startTurn("Keep me", in: pane)
        try await waitUntil("the message on screen") { pane.questions.last == "Keep me" }
        let sending = try XCTUnwrap(pane.manager.agentTask)
        await settle(0.3)
        pane.manager.cancelCurrentOperation()
        release()
        await sending.value
        XCTAssertEqual(try sessions(holding: "Keep me", in: pane), [])
        let entry = try XCTUnwrap(pane.manager.entries.last { $0.kind == .userMessage })
        XCTAssertEqual(pane.manager.missingReply(to: entry), L10n.Chat.notSent)
        XCTAssertEqual(pane.manager.entries.filter { pane.manager.canRetry($0) }.map(\.id), [entry.id])
        let reset = try holdTheStore(of: pane, beforeRelease: "DROP TRIGGER reject_message")
        reset()
        pane.manager.retryLastResponse()
        try await waitUntil("the reply") { !pane.manager.isProcessing }
        try assertAnswered(in: pane)
        XCTAssertEqual(pane.questions, ["An earlier question", "Keep me"])
        try assertStoredOnce("Keep me", in: pane)
        try await reopenTheChat(in: pane)
        try assertStoredOnce("Keep me", in: pane)
    }

    /// Nothing is left for Retry to answer, so the message has to be sent anew.
    func testASavedMessageWhoseChatIsGoneIsSentAgain() async throws {
        let pane = try await paneWithARunningProcess()
        try setHook("exit 2", in: pane)
        startTurn("Keep me", in: pane)
        try await waitUntil("the refusal") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
        try assertUnanswered("Keep me", in: pane)
        let gone = try XCTUnwrap(pane.manager.representedSessionID)
        try await pane.history.canonicalSessionClient().deleteCanonicalSession(sessionID: gone)
        try setHook("true", in: pane)

        pane.manager.retryLastResponse()
        try await waitUntil("the refusal") { !pane.manager.isProcessing }
        await settle(1)
        XCTAssertEqual(pane.manager.entries.first?.isUnsent, true, "\(pane.manager.entries.map { "\($0.kind) \($0.stream) \($0.text)" })")
        XCTAssertEqual(pane.questions, ["Keep me"], "the rest was deleted")
        try await waitUntil("the turn to end") { !pane.manager.isProcessing }
        pane.manager.retryLastResponse()
        try await waitUntil("the reply") { !pane.manager.isProcessing }
        try assertAnswered(in: pane)
        XCTAssertNotEqual(pane.manager.representedSessionID, gone)
        try await assertTheNextMessageWorks(after: ["Keep me"], in: pane)
    }

    /// The list doesn't know the chat and the store can't say: nothing proves
    /// that it was deleted, so the pane keeps what it shows.
    func testAChatThatCannotBeLookedUpKeepsItsMessages() async throws {
        let pane = try await paneWithARunningProcess()
        let store = HarnCanonicalSessionStore(projectRoot: pane.folder), path = store.databaseURL.path
        try requireInside(pane.folder, path)
        // Runs after the save, so the message is stored when the store closes.
        try setHook("chmod 000 '\(path)'; exit 2", in: pane)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path) }
        let history = pane.history
        let session = try XCTUnwrap(pane.manager.representedSessionID)
        // The row belongs to another session, so linking it to this one fails.
        let row = try XCTUnwrap(history.conversations.firstIndex { $0.canonicalSessionID == session })
        history.conversations[row].history = SavedConversationHistory(
            source: .harnProjection, harnSessionId: "another", workspaceRoot: pane.folder.path
        )
        startTurn("Keep me", in: pane)
        try await waitUntil("the refusal") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
        XCTAssertThrowsError(try store.hasSession(session), "the store can't be read")
        let withoutStore = ChatHistoryService(projectRoot: pane.folder.appendingPathComponent("away").path)
        let isDeleted = await withoutStore.isDeletedFromStore(session)
        XCTAssertFalse(isDeleted, "nor does a store that isn't there")
        XCTAssertEqual(pane.questions, ["An earlier question", "Keep me"])
        XCTAssertEqual(pane.manager.representedSessionID, session)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        try assertUnanswered("Keep me", in: pane)
    }

    /// The one refusal that comes before the save: nothing of it may be stored.
    func testAPromptAHookRefusesIsNotSaved() async throws {
        let pane = try await paneWithARunningProcess()
        try setHook("exit 2", on: .userPromptSubmit, in: pane)
        startTurn("Not for the store", in: pane)
        try await waitUntil("the refusal") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
        await settle(1)
        XCTAssertTrue(pane.manager.entries.contains { $0.text.hasPrefix("[Hook blocked]") }, "the hook was asked")
        XCTAssertEqual(pane.questions, ["An earlier question"])
        XCTAssertEqual(try sessions(holding: "Not for the store", in: pane), [])
        try setHook("true", on: .userPromptSubmit, in: pane)
        try await assertTheNextMessageWorks(after: ["An earlier question"], in: pane)
        XCTAssertEqual(try sessions(holding: "Not for the store", in: pane), [])
    }

    func testAPictureIsStoredOnceWithItsMessage() async throws {
        let pane = try await paneWithARunningProcess()
        let pictures = ["a picture with its reply", "a picture answered later"].map { Data($0.utf8) }
        XCTAssertTrue(pane.manager.startTurn("Look at this", images: [pictures[0]], contentBlocks: []))
        try await waitUntil("the reply") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
        try assertAnswered(in: pane)

        try setHook("exit 2", in: pane)
        XCTAssertTrue(pane.manager.startTurn("Keep me", images: [pictures[1]], contentBlocks: []))
        try await waitUntil("the refusal") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
        try assertUnanswered("Keep me", in: pane)
        try setHook("true", in: pane)
        pane.manager.retryLastResponse()
        try await waitUntil("the reply") { !pane.manager.isProcessing }
        try assertAnswered(in: pane)
        for picture in pictures {
            let rows = try sessions("""
            SELECT event_id FROM session_events WHERE kind = 'message' AND instr(payload_json, '\(picture.base64EncodedString())') > 0
            """, in: pane)
            XCTAssertEqual(rows.count, 1)
        }
        try await assertTheNextMessageWorks(after: ["An earlier question", "Look at this", "Keep me"], in: pane)
    }

    /// Burin puts a reading brief before a drawing, so the turn replaces the
    /// saved row, also in a new process, which knows that row only from the store.
    /// The chat must still show the message once when it's reopened.
    func testADrawingShowsOnceWhenTheChatIsReopened() async throws {
        let pane = try await paneWithARunningProcess()
        try await sendADrawing("Build this", in: pane)
        try scriptTheModel(with: "another-reply", in: pane)
        try await sendADrawing("And this", in: pane)
        XCTAssertEqual(try replacedRows(in: pane), 2, "each turn replaced its saved row")
        let sent = pane.manager.entries.filter { $0.kind == .userMessage }.compactMap(\.callerMessageId)

        try await reopenTheChat(in: pane, comparingTexts: false)
        // The list still holds the chat as it was, so read it from the store.
        let session = try XCTUnwrap(pane.manager.representedSessionID)
        let timeline = try await pane.history.canonicalSessionClient().fetchCanonicalSessionTimeline(sessionID: session)
        let stored = pane.history.savedMessages(from: timeline.nodes)
        XCTAssertEqual(stored.compactMap(\.callerMessageId), sent, "\(stored.map { "\($0.id) \($0.kind)" })")
        try await send("And another", in: pane)
        try assertAnswered(in: pane)
    }

    private func sendADrawing(_ text: String, in pane: Pane) async throws {
        XCTAssertTrue(pane.manager.startTurn(text, images: [], contentBlocks: [Self.drawing]))
        try await waitUntil("the reply") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
        try assertAnswered(in: pane)
    }

    /// A saved message is sent by its id alone. The model must get what it gets
    /// from a message sent in full, also when its turn starts a new process.
    func testTheModelGetsTheWholeOfASavedMessage() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha")
        let record = pane.folder.deletingLastPathComponent().appendingPathComponent("model-calls")
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: true)
        setenv("HARN_LLM_TRANSCRIPT_DIR", record.path, 1)
        setenv("HARN_LLM_TRANSCRIPT_VERBOSE", "1", 1)
        defer {
            unsetenv("HARN_LLM_TRANSCRIPT_DIR")
            unsetenv("HARN_LLM_TRANSCRIPT_VERBOSE")
        }
        pane.manager.loadedSkillPrompts = ["Skill: answer in one line."]
        let picture = Data("a picture".utf8)
        let paste = (1...1500).map { "pasted line \($0)" }.joined(separator: "\n")
        let attached = [Self.drawing, Self.resource("file:///notes.txt", type: "text/plain", text: "An attached file.")]

        // Without a picture every block is text, which a store could flatten.
        for (text, images, blocks) in [
            ("Look closely.\n\(paste)", [picture], attached),
            ("Build this", [], attached),
            (ConversationManager.reviewWithAIPrompt(number: 7, repository: "made/up"), [], [])
        ] {
            func contentTheModelGets(from fixture: String = "reply") async throws -> String {
                let before = try modelCalls(in: record).count
                try scriptTheModel(with: fixture, in: pane)
                XCTAssertTrue(pane.manager.startTurn(text, images: images, contentBlocks: blocks))
                try await waitUntil("the reply") { !pane.manager.isProcessing && !pane.manager.admittingTurn }
                try assertAnswered(in: pane)
                await settle(1)
                let asked = try modelCalls(in: record).dropFirst(before).compactMap { messages in
                    messages.last { $0.contains(blocks.isEmpty ? "made/up" : "burin-sketch") }
                }
                return try XCTUnwrap(asked.last, "the model was asked")
            }
            // The first message is stored even without a running process.
            pane.manager.workspaceRuntime.retire()
            let replaced = try replacedRows(in: pane)
            let first = try await contentTheModelGets()
            let byID = try await contentTheModelGets()
            let inANewProcess = try await contentTheModelGets(from: "another-reply")
            XCTAssertEqual(byID, first)
            XCTAssertEqual(inANewProcess, first)
            guard !blocks.isEmpty else { continue }
            XCTAssertEqual(try replacedRows(in: pane), replaced + 3, "each saved message received a brief")
            // The record also holds the file as it was attached, which no model is sent.
            var parts = ["burinAttachmentBrief", #"An attached file.","type":"text""#, "Skill: answer"]
            if !images.isEmpty { parts += [picture.base64EncodedString(), "pasted line 1500"] }
            for part in parts {
                XCTAssertEqual(first.components(separatedBy: part).count, 2, part)
            }
        }
    }

    /// The turn needs a new process, which has to find the message in the store.
    func testAMessageSurvivesAChangeOfTrust() async throws {
        let pane = try await paneWithARunningProcess()
        _ = WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: pane.folder.path)
        try await send("Keep me", in: pane)
        try assertStoredOnce("Keep me", in: pane)
        try await assertTheNextMessageWorks(after: ["An earlier question", "Keep me"], in: pane)
    }

    // MARK: - Helpers

    private static let drawing = resource("burin-sketch://one", type: "application/vnd.burin.sketch+json", text: "{}")

    private static func resource(_ uri: String, type: String, text: String) -> HarnValue {
        .fromACPValue(.object([
            "type": .string("resource"),
            "resource": .object(["uri": .string(uri), "mimeType": .string(type), "text": .string(text)]),
        ]))
    }

    /// Another script is another environment, so the turn starts a new process.
    private func scriptTheModel(with name: String, in pane: Pane) throws {
        let folder = pane.folder.deletingLastPathComponent()
        let script = folder.appendingPathComponent("\(name).jsonl")
        if !FileManager.default.fileExists(atPath: script.path) {
            try FileManager.default.copyItem(at: folder.appendingPathComponent("reply.jsonl"), to: script)
        }
        let settings = TestbenchRunSettingsStore.shared
        settings.configure(projectRoot: pane.manager.projectRoot)
        settings.setMockFixturePath(script.path)
        settings.setMode(.mock)
    }

    /// The contents of the messages in each model call, as they were sent.
    private func modelCalls(in record: URL) throws -> [[String]] {
        let path = record.appendingPathComponent("llm_transcript.jsonl").path
        guard let lines = FileManager.default.contents(atPath: path)?.split(separator: UInt8(ascii: "\n")) else { return [] }
        return try lines.compactMap { line in
            let event = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            guard let messages = (event?["request_snapshot"] as? [String: Any])?["messages"] as? [[String: Any]] else { return nil }
            return try messages.map { message in
                let content = try JSONSerialization.data(
                    withJSONObject: message["content"] ?? "", options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]
                )
                return String(bytes: content, encoding: .utf8) ?? ""
            }
        }
    }

    private func replacedRows(in pane: Pane) throws -> Int {
        try sessions("SELECT event_id FROM session_events WHERE custom_kind = 'message_removed'", in: pane).count
    }

    /// Start with a chat that has already answered a message.
    private func paneWithARunningProcess() async throws -> Pane {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha")
        try await send("An earlier question", in: pane)
        return pane
    }

    /// As after a restart: what the pane shows comes from the store.
    /// A drawing's message comes back with its brief, so its text differs.
    private func reopenTheChat(in pane: Pane, comparingTexts: Bool = true) async throws {
        let chat = try XCTUnwrap(pane.manager.savedChatID)
        let questions = pane.questions
        pane.panel.newChat()
        await settle()
        await pane.history.loadConversations()
        pane.panel.switchToChat(chat)
        try await waitUntil("the messages on screen") {
            comparingTexts ? pane.questions == questions : pane.questions.count >= questions.count
        }
    }

    /// Only the made-up folder may be touched. A path can be spelled with or
    /// without its links, so both are resolved.
    private func requireInside(_ folder: URL, _ path: String) throws {
        let inside = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard inside.hasPrefix(folder.resolvingSymlinksInPath().path + "/") else {
            XCTFail("\(inside) is not in the made-up folder")
            throw CancellationError()
        }
    }

    /// Nothing can be written until the returned closure runs.
    private func holdTheStore(of pane: Pane, beforeRelease: String? = nil) throws -> () -> Void {
        var database: OpaquePointer?
        let path = HarnCanonicalSessionStore(projectRoot: pane.folder).databaseURL.path
        try requireInside(pane.folder, path)
        XCTAssertEqual(sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        sqlite3_busy_timeout(database, 5000)
        XCTAssertEqual(sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        return {
            if let beforeRelease {
                XCTAssertEqual(sqlite3_exec(database, beforeRelease, nil, nil, nil), SQLITE_OK)
            }
            XCTAssertEqual(sqlite3_exec(database, "COMMIT", nil, nil, nil), SQLITE_OK)
            sqlite3_close(database)
        }
    }

    private func setHook(_ command: String, on event: HookEvent = .sessionStart, in pane: Pane) throws {
        let settings = URL(fileURLWithPath: HooksEngine.projectSettingsPath(projectRoot: pane.folder.path))
        try requireInside(pane.folder, settings.path)
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let hooks = ["hooks": [event.rawValue: [["hooks": [["type": "command", "command": command]]]]]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: settings)
        HooksService.shared.loadHooks(projectRoot: pane.folder.path, workspaceTrust: .trusted)
    }

    private func assertUnanswered(_ text: String, in pane: Pane, line: UInt = #line) throws {
        let entry = try XCTUnwrap(pane.manager.entries.last { $0.kind == .userMessage }, line: line)
        XCTAssertEqual(entry.text, text, line: line)
        XCTAssertEqual(pane.manager.missingReply(to: entry), L10n.Chat.noAnswer, line: line)
        XCTAssertTrue(pane.manager.canRetry(entry), line: line)
        try assertStoredOnce(text, in: pane, line: line)
    }

    private func assertAnswered(in pane: Pane, line: UInt = #line) throws {
        let entry = try XCTUnwrap(pane.manager.entries.last { $0.kind == .userMessage }, line: line)
        XCTAssertNil(pane.manager.missingReply(to: entry), line: line)
        XCTAssertTrue(pane.manager.entries.last { $0.kind == .assistantText }?.text.contains(Self.reply) == true, line: line)
    }

    private func assertTheNextMessageWorks(after earlier: [String], in pane: Pane, line: UInt = #line) async throws {
        try await send("And another", in: pane)
        XCTAssertEqual(pane.questions, earlier + ["And another"], line: line)
        try assertAnswered(in: pane, line: line)
        for question in pane.questions { try assertStoredOnce(question, in: pane, line: line) }
    }

    /// Counts the messages the chat's history holds, as it is read back.
    private func assertStoredOnce(_ text: String, in pane: Pane, line: UInt = #line) throws {
        let session = try XCTUnwrap(pane.manager.representedSessionID, line: line)
        let entry = try XCTUnwrap(pane.manager.entries.last { $0.kind == .userMessage && $0.text == text }, line: line)
        let id = entry.callerMessageId ?? entry.id.uuidString
        let rows = try HarnCanonicalSessionStore(projectRoot: pane.folder).userMessages(callerID: id)
        XCTAssertEqual(rows.count, 1, "\(text) is stored once", line: line)
        XCTAssertEqual(try sessions(holding: text, in: pane), [session], line: line)
    }
}
