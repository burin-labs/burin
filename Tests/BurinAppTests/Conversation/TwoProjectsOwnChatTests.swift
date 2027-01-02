import AcceptanceSupport
import CryptoKit
import XCTest
@testable import BurinCore
@testable import BurinApp

// MARK: - A goal belongs to its chat

extension TwoProjectsTests {
    /// The person types a goal while a reply arrives and leaves the chat. Harn
    /// writes the goal when the turn ends, and the pane shows another chat then.
    func testAGoalHeldDuringAReplyGoesToTheChatItWasTypedIn() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for opensNewChat in [false, true] {
            let pane = try await open("set-\(opensNewChat)")
            let other = try await chat("The other chat", in: pane)
            let first = try await chat("The first chat", in: pane)
            let session = try XCTUnwrap(pane.manager.representedSessionID)
            holdGoal("/goal set Ship it", in: pane)
            if opensNewChat { pane.panel.newChat() } else { pane.panel.switchToChat(other) }
            try await waitUntil("the goal to be written") { try self.sessions(holding: "Ship it", in: pane) != [] }
            await settle(3)
            XCTAssertEqual(try sessions(holding: "Ship it", in: pane), [session])
            XCTAssertNil(pane.manager.activeSessionGoal)
            XCTAssertEqual(lateLines(in: pane), [], "the answer is for the other chat")
            XCTAssertNotEqual(pane.manager.sessionGoalTurnInput().id, session)
            try await assertGoal(nil, in: pane)

            pane.panel.switchToChat(first)
            try await assertGoal("Ship it", in: pane)
            XCTAssertEqual(pane.manager.sessionGoalTurnInput().id, session)
        }
    }

    func testAGoalClearedDuringAReplyIsClearedInItsOwnChatOnly() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for opensNewChat in [false, true] {
            let pane = try await open("clear-\(opensNewChat)")
            let other = try await chat("The other chat", in: pane)
            try await setGoal(in: pane.manager, to: "Keep this")
            let first = try await chat("The first chat", in: pane)
            try await setGoal(in: pane.manager)
            holdGoal("/goal clear", in: pane)
            if opensNewChat { pane.panel.newChat() } else { pane.panel.switchToChat(other) }
            await settle(3)
            if opensNewChat { pane.panel.switchToChat(other) }
            try await assertGoal("Keep this", in: pane)
            pane.panel.switchToChat(first)
            try await assertGoal(nil, in: pane)
        }
    }

    /// Both windows show one project, so they share its list and its selection.
    func testATurnTakesItsGoalFromItsOwnWindowsChat() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let first = try await open("alpha")
        let second = try await open("alpha")
        XCTAssertTrue(first.history === second.history)
        first.panel.newChat()
        await settle()
        // The turn has begun and has no session yet.
        first.manager.ensureSavedConversation()
        let own = try XCTUnwrap(first.manager.savedChatID)
        first.manager.runtimeState.activeExecutionState = .localStarting
        first.manager.isProcessing = true
        second.panel.newChat()
        await settle()
        try await setGoal(in: second.manager, to: "For the other window")

        XCTAssertNotEqual(first.history.activeConversationId, own)
        let input = first.manager.sessionGoalTurnInput()
        XCTAssertEqual(input.id, own.uuidString)
        let answer = await ConversationManager.runSessionGoal(
            projectRoot: first.folder.path, args: ["show"], sessionID: input.id
        )
        XCTAssertFalse(answer?.contains("For the other window") ?? true, answer ?? "no answer")
    }

    /// A window can show a chat while the other one has selected another.
    func testATabActsOnTheChatItsOwnWindowShows() async throws {
        let first = try await open("alpha")
        let second = try await open("alpha")
        let other = try await chat("The other chat", in: second)
        await settle()
        let own = try await chat("The first chat", in: first)
        first.manager.runtimeState.activeExecutionState = .localStarting
        first.manager.isProcessing = true
        second.panel.switchToChat(other)
        await settle()
        XCTAssertEqual(first.history.activeConversationId, other)
        XCTAssertEqual(first.questions, ["The first chat"])
        let titles = try [own, other].map { try XCTUnwrap(first.history.conversation(id: $0)?.title) }
        XCTAssertEqual(try tabsDrawnActive(of: titles, in: first), [titles[0]])
        XCTAssertEqual(try tabsDrawnActive(of: titles, in: second), [titles[1]])

        first.panel.switchToChat(own)
        XCTAssertTrue(first.manager.isProcessing, "a click on the tab shown stops no reply")
        XCTAssertEqual(first.questions, ["The first chat"])
        XCTAssertEqual(first.history.activeConversationId, own)

        second.panel.switchToChat(other)
        first.panel.switchToChat(other)
        XCTAssertEqual(first.manager.savedChatID, other, "the tab the other window selected still opens")
        await settle()
        XCTAssertEqual(try tabsDrawnActive(of: titles, in: first), [titles[1]])
    }

    /// The tabs with a fill behind their title, in a picture of the pane.
    private func tabsDrawnActive(of titles: [String], in pane: Pane) throws -> [String] {
        AccessibilityProbe.enable(for: self)
        let view = try XCTUnwrap(pane.window.contentView)
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        func color(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
            try XCTUnwrap(image.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.deviceRGB))
        }
        return try titles.filter { title in
            let frames = AccessibilityProbe.elements(title, asValue: true, in: view).map { element in
                let frame = view.convert(pane.window.convertFromScreen(element.accessibilityFrame()), from: nil)
                return view.isFlipped ? frame : frame.offsetBy(dx: 0, dy: view.bounds.height - frame.maxY - frame.minY)
            }
            let tab = try XCTUnwrap(frames.first { $0.width > 0 && $0.maxY < 50 }, "no tab for \(title) in \(frames)")
            // Left of the title, inside the tab and then above it.
            return try color(tab.minX - 4, tab.midY) != color(tab.minX - 4, 1)
        }
    }

    /// The first turn of a side chat looks for its goal where it was saved.
    func testASideChatsFirstTurnFindsItsGoal() async throws {
        let side = try await open("alpha").manager
        side.usesChatHistorySessionGoal = false
        side.clearConversation()
        let saved = side.sessionGoalIdentifier()
        side.currentHarnRegistrySessionId = UUID()
        let input = side.sessionGoalTurnInput()
        XCTAssertEqual(input.id, saved)
        XCTAssertEqual(input.key, "pending_session_goal_id")
    }

    func testALateGoalIsNotShownInAnotherChat() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for deletes in [true, false] {
            let pane = try await open("late-\(deletes)")
            let other = try await chat("The other chat", in: pane)
            let first = try await chat("The first chat", in: pane)
            try await setGoal(in: pane.manager)
            let run = pane.manager.sessionGoalRun
            holdsGoal = true
            var asked = 0, late = 0, arrived = 0
            pane.manager.sessionGoalRun = { root, args, session in
                asked += 1
                let answer = await run(root, args, session)
                if answer?.contains("Ship it") == true { late += 1 }
                while self.holdsGoal { try? await Task.sleep(for: .milliseconds(20)) }
                arrived += 1
                return answer
            }
            pane.manager.refreshSessionGoalBanner()
            pane.manager.handleGoalCommand("/goal show")
            // The chat may ask once more by itself: its goal is newer than its first question.
            try await waitUntil("the goal in every answer") { asked >= 2 && late == asked }
            // Only the answers asked for before count from here on.
            pane.manager.sessionGoalRun = { _, _, _ in nil }
            if deletes {
                pane.history.deleteConversation(id: first)
                try await waitUntil("the chat to go") { pane.history.conversation(id: first) == nil }
            } else {
                pane.panel.switchToChat(other)
            }
            holdsGoal = false
            try await waitUntil("the late answers") { arrived == asked }
            await settle(1)
            XCTAssertNil(pane.manager.activeSessionGoal)
            XCTAssertEqual(lateLines(in: pane), [], "the answer is for the other chat")
        }
    }

    /// What the app added to the chat on screen. Its stored reply is from the app too.
    private func lateLines(in pane: Pane) -> [String] {
        pane.manager.entries.filter { $0.origin == .system && $0.text != Self.reply }.map(\.text)
    }

    /// Harn has not written the goal yet when its chat is deleted.
    func testAGoalStillBeingWrittenDoesNotBringADeletedChatBack() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for leavesFirst in [false, true] {
            let pane = try await open("write-\(leavesFirst)")
            let other = try await chat("The other chat", in: pane)
            let first = try await chat("The first chat", in: pane)
            let session = try XCTUnwrap(pane.manager.representedSessionID)
            let run = pane.manager.sessionGoalRun
            holdsGoal = true
            pane.manager.sessionGoalRun = { root, args, id in
                while self.holdsGoal, args.first == "set" { try? await Task.sleep(for: .milliseconds(20)) }
                return await run(root, args, id)
            }
            pane.manager.handleGoalCommand("/goal set Ship it")
            await settle()
            if leavesFirst { pane.panel.switchToChat(other) }
            pane.history.deleteConversation(id: first)
            await settle(2)
            holdsGoal = false
            try await waitUntil("the chat to go") { pane.history.conversation(id: first) == nil }
            try await assertGone([session], from: pane)
            XCTAssertEqual(try sessions(holding: "Ship it", in: pane), [])
        }
    }

    /// The same with a real turn, which the switch stops while it holds the session.
    func testAGoalHeldDuringARealTurnIsSavedWhenThePersonSwitches() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let pane = try await open("alpha")
        let other = try await chat("The other chat", in: pane)
        let otherSession = try XCTUnwrap(pane.manager.representedSessionID)
        try await send("The first chat", in: pane)
        pane.panel.newChat()
        await settle()
        try await send("The second chat", in: pane)
        let session = try XCTUnwrap(pane.manager.representedSessionID)
        let second = try XCTUnwrap(pane.manager.savedChatID)
        XCTAssertTrue(pane.manager.startTurn("Go on", images: [], contentBlocks: []))
        try await waitUntil("the turn to reach the store") { try self.sessions(holding: "Go on", in: pane) == [session] }
        XCTAssertTrue(pane.manager.canSteerActiveRun, "the switch must come during the turn")
        pane.manager.handleGoalCommand("/goal set Ship it")
        XCTAssertFalse(pane.manager.deferredSessionGoalCommands.isEmpty, "the command must wait for the turn")
        pane.panel.switchToChat(other)
        await settle(6)
        XCTAssertFalse(try sessions(holding: "Ship it", in: pane).contains(otherSession))
        try await assertGoal(nil, in: pane)
        pane.panel.switchToChat(second)
        try await assertGoal("Ship it", in: pane)
    }

    /// Types a goal command while a turn holds the chat's session.
    private func holdGoal(_ command: String, in pane: Pane) {
        pane.manager.runtimeState.activeExecutionState = .local
        pane.manager.isProcessing = true
        // Without a running agent the same words cannot also steer one.
        pane.manager.handleGoalCommand(command)
        XCTAssertFalse(pane.manager.deferredSessionGoalCommands.isEmpty, "the command must wait for the turn")
    }

    /// What Harn has stored for the chat on screen, and what the pane shows.
    private func assertGoal(_ goal: String?, in pane: Pane, line: UInt = #line) async throws {
        let id = pane.manager.sessionGoalIdentifier(createIfNeeded: false)
        let answer = await ConversationManager.runSessionGoal(projectRoot: pane.folder.path, args: ["show"], sessionID: id)
        for text in ["Ship it", "Keep this"] {
            XCTAssertEqual(answer?.contains(text), text == goal, "\(text): \(answer ?? "no answer")", line: line)
        }
        pane.manager.refreshSessionGoalBanner()
        await settle(2)
        XCTAssertEqual(pane.manager.activeSessionGoal?.objective, goal, line: line)
    }
}

// MARK: - A pane's own chat

/// Two windows of one project share the list of chats and the selection. What
/// the person types goes to the chat of the window they type in.
extension TwoProjectsTests {
    func testAGoalInABlankChatStaysOutOfTheOtherWindowsChat() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for hasRow in [false, true] {
            let (blank, other) = try await blankWindowBesideAChat("goal-\(hasRow)", hasRow: hasRow)
            blank.manager.handleGoalCommand("/goal set Ship it")
            try await waitUntil("the goal to be written") { try self.sessions(holding: "Ship it", in: blank) != [] }
            await settle(2)
            XCTAssertFalse(try sessions(holding: "Ship it", in: blank).contains(other.session), "has a row: \(hasRow)")
            XCTAssertFalse(try log(of: other, in: blank).contains("Ship it"), "has a row: \(hasRow)")
        }
    }

    func testAFirstMessageInABlankChatStaysOutOfTheOtherWindowsChat() async throws {
        for hasRow in [false, true] {
            let (blank, other) = try await blankWindowBesideAChat("message-\(hasRow)", hasRow: hasRow)
            blank.manager.ensureSavedConversation()
            let own = try XCTUnwrap(blank.manager.savedChatID)
            XCTAssertNotEqual(own, other.id, "has a row: \(hasRow)")
            XCTAssertNotNil(blank.history.conversation(id: own))
        }
    }

    /// The same with a real turn. The second time the other window selects its
    /// chat while this one's turn is prepared.
    func testAFirstTurnKeepsItsSessionAndLogToItsOwnChat() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for selectsDuringTheTurn in [false, true] {
            let (blank, other) = try await blankWindowBesideAChat("turn-\(selectsDuringTheTurn)", hasRow: false)
            if selectsDuringTheTurn {
                blank.panel.newChat()
                await settle()
            }
            startTurn("First words", in: blank)
            if selectsDuringTheTurn {
                try await waitUntil("the turn to be prepared") { blank.manager.isProcessing }
                panes[panes.count - 1].panel.switchToChat(other.id)
            }
            try await waitUntil("the turn to end") { !blank.manager.isProcessing && !blank.manager.admittingTurn }
            await settle(2)
            let label = "selects during the turn: \(selectsDuringTheTurn)"
            let written = try sessions(holding: "First words", in: blank)
            XCTAssertEqual(written.count, 1, label)
            XCTAssertFalse(written.contains(other.session), label)
            XCTAssertEqual(blank.history.conversation(id: other.id)?.canonicalSessionID, other.session, label)
            XCTAssertEqual(blank.history.conversations.filter { written.contains($0.canonicalSessionID ?? "") }.count, 1, label)
            XCTAssertFalse(try log(of: other, in: blank).contains("First words"), label)
        }
    }

    func testLookingAtABlankChatCreatesNone() async throws {
        let (blank, _) = try await blankWindowBesideAChat("look", hasRow: false)
        let chats = blank.history.conversations.count
        blank.manager.refreshSessionGoalBanner()
        blank.manager.handleGoalCommand("/goal show")
        blank.manager.handleGoalCommand("/goal clear")
        try await waitUntil("both answers") { self.lateLines(in: blank).count == 2 }
        XCTAssertEqual(lateLines(in: blank), ["No active goal.", "No active goal."])
        XCTAssertEqual(blank.history.conversations.count, chats)
        XCTAssertNil(blank.manager.savedChatID)
    }

    private struct OtherChat {
        let id: UUID
        let session: String
    }

    /// The first window shows a blank chat and the second has a stored one selected.
    private func blankWindowBesideAChat(_ name: String, hasRow: Bool) async throws -> (Pane, OtherChat) {
        let blank = try await open(name)
        let second = try await open(name)
        XCTAssertTrue(blank.history === second.history)
        let id = try await chat("The other chat", in: second)
        let other = OtherChat(id: id, session: try XCTUnwrap(second.manager.representedSessionID))
        await settle()
        if hasRow {
            blank.panel.newChat()
            await settle()
            // The person types before the first window follows this.
            second.panel.switchToChat(id)
        } else {
            blank.manager.clearConversation()
        }
        XCTAssertEqual(blank.history.activeConversationId, id)
        XCTAssertTrue(blank.manager.entries.isEmpty)
        return (blank, other)
    }

    /// Everything logged for a chat, under its row or its session.
    private func log(of chat: OtherChat, in pane: Pane) throws -> String {
        let folder = pane.folder.appendingPathComponent(".burin/logs")
        let hash = SHA256.hash(data: Data(chat.session.utf8)).map { String(format: "%02x", $0) }.joined()
        let names = [chat.id.uuidString.lowercased(), chat.session.lowercased(), hash]
        return names.compactMap { try? String(contentsOf: folder.appendingPathComponent("\($0).md"), encoding: .utf8) }.joined()
    }
}

// MARK: - What may not go wrong in silence

extension TwoProjectsTests {
    /// Opening a chat asks for its goal. That answer can come after the person has set one.
    func testAnOlderAnswerDoesNotHideANewGoal() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        for asks in [{ (pane: Pane) in pane.manager.refreshSessionGoalBanner() },
                     { (pane: Pane) in pane.manager.handleGoalCommand("/goal show") }] {
            let pane = try await open("older-\(panes.count)")
            _ = try await chat("The first chat", in: pane)
            // Without a goal nobody is asked.
            try await setGoal(in: pane.manager, to: "Keep this")
            await settle(3)
            let run = pane.manager.sessionGoalRun
            holdsGoal = true
            var hasOldAnswer = false
            pane.manager.sessionGoalRun = { root, args, session in
                let answer = await run(root, args, session)
                if args == ["show"] {
                    hasOldAnswer = true
                    while self.holdsGoal { try? await Task.sleep(for: .milliseconds(20)) }
                }
                return answer
            }
            asks(pane)
            try await waitUntil("the old answer") { hasOldAnswer }
            try await setGoal(in: pane.manager)
            holdsGoal = false
            await settle(3)
            XCTAssertEqual(pane.manager.activeSessionGoal?.objective, "Ship it")
        }
    }

    /// Every showing of the pane asks for the goal. The terminal app or another
    /// window may have set or cleared one since.
    func testHarnStartsOnlyForAChatWithAGoal() async throws {
        let pane = try await open("alpha")
        _ = try await chat("The first chat", in: pane)
        await settle(1)
        let session = try XCTUnwrap(pane.manager.representedSessionID)
        var starts = 0
        pane.manager.sessionGoalRun = { _, _, _ in
            starts += 1
            return #"{"action": "show", "goal": {"objective": "Ship it"}}"#
        }
        for (event, spec) in [(0, nil), (1_001, #"{"objective": "Ship it"}"#), (1_002, "null")] {
            if let spec {
                _ = try sessions("""
                    INSERT INTO session_events (session_id, event_id, kind, custom_kind, payload_json, ts_ms, ts, record_hash)
                    VALUES ('\(session)', \(event), 'custom', 'agent_goal',
                            '{"transcript_event": {"metadata": {"state": {"spec": \(spec)}}}}', 1, '', '')
                    """, in: pane)
            }
            starts = 0
            pane.manager.refreshSessionGoalBanner()
            await settle(1)
            let hasGoal = event == 1_001
            XCTAssertEqual(starts, hasGoal ? 1 : 0, "after event \(event)")
            XCTAssertEqual(pane.manager.activeSessionGoal?.objective, hasGoal ? "Ship it" : nil, "after event \(event)")
        }
    }

    func testAGoalIsRefusedWhileItsChatIsBeingDeleted() async throws {
        let pane = try await open("alpha")
        let old = try await chat("Delete me", in: pane)
        let session = try XCTUnwrap(pane.manager.representedSessionID)
        holdServer(of: pane.history)
        pane.history.deleteConversation(id: old)
        pane.manager.handleGoalCommand("/goal set Ship it")
        XCTAssertEqual(lateLines(in: pane).count, 1, "the person must hear about it")
        await settle(3)
        XCTAssertEqual(try sessions(holding: "Ship it", in: pane), [])
        holdsServer = false
        try await waitUntil("the chat to go") { pane.history.conversation(id: old) == nil }
        try await assertGone([session], from: pane)
    }

    func testAGoalThatCouldNotBeSavedIsReportedAfterASwitch() async throws {
        for deletes in [false, true] {
            let pane = try await open("failed-\(deletes)")
            let other = try await chat("The other chat", in: pane)
            let first = try await chat("The first chat", in: pane)
            let title = try XCTUnwrap(pane.history.conversation(id: first)?.title)
            holdsGoal = true
            pane.manager.sessionGoalRun = { _, _, _ in
                while self.holdsGoal { try? await Task.sleep(for: .milliseconds(20)) }
                return nil
            }
            NotificationManager.shared.notifications = []
            pane.manager.handleGoalCommand("/goal set Ship it")
            pane.panel.switchToChat(other)
            if deletes { pane.history.deleteConversation(id: first) }
            holdsGoal = false
            if deletes { try await waitUntil("the chat to go") { pane.history.conversation(id: first) == nil } }
            await settle(1)
            let reported = NotificationManager.shared.notifications.filter { $0.kind == .error }
            XCTAssertEqual(reported.map(\.detail), deletes ? [] : [title], "a deleted chat has no goal to save")
            XCTAssertEqual(lateLines(in: pane), [])
        }
    }

    func testALateRatingIsNotShownInAnotherChatAndAFailedOneIsReported() async throws {
        for fails in [false, true] {
            let pane = try await open("rating-\(fails)")
            let other = try await chat("The other chat", in: pane)
            let first = try await chat("The first chat", in: pane)
            let title = try XCTUnwrap(pane.history.conversation(id: first)?.title)
            holdServer(of: pane.history)
            if fails {
                pane.history.sessionServer = { _ in
                    while self.holdsServer { try await Task.sleep(for: .milliseconds(20)) }
                    throw CocoaError(.fileReadUnknown)
                }
            }
            NotificationManager.shared.notifications = []
            let ratings = FeedbackService(logPath: pane.folder.appendingPathComponent("ratings.jsonl").path)
            pane.manager.recordFeedback(rating: .good, comment: "", service: ratings)
            pane.panel.switchToChat(other)
            holdsServer = false
            await settle(3)
            XCTAssertEqual(ratings.feedbackLog.count, fails ? 0 : 1)
            XCTAssertEqual(pane.manager.entries.count, 2, "the other chat's question and reply")
            let reported = NotificationManager.shared.notifications.filter { $0.kind == .error }
            XCTAssertEqual(reported.map(\.detail), fails ? [title] : [])
        }
    }
}
