import BurinCore
import AcceptanceSupport
import Dispatch
import XCTest
@testable import BurinApp

/// A turn that ends without a reply must still say why in the panel after the
/// run, when the trace card has replaced every activity-stream row (bc#9981).
@MainActor
final class IDEAgentDelegateTurnOutcomeTests: XCTestCase {
    func testTerminalNoticeReachesThePanelAfterTheDelegateOwnerReturns() async throws {
        let tree = ConversationTree()
        enqueueReleasedOutcome(tree: tree, failed: true)
        await drainMainQueue()
        let entry = try XCTUnwrap(tree.activePath().last?.entry)
        XCTAssertEqual(entry.text, "Error: Provider readiness refused the turn.")
        XCTAssertTrue(LLMPanelView.panelShows(entry, isProcessing: false, hasPipelineTrace: true, debugMode: false))
    }

    /// A finish nothing checked ends with the one caveat line after the reply,
    /// visible once the trace card is up, and only on that turn.
    func testAnUncheckedFinishEndsWithOneCaveatLine() async throws {
        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)
        delegate.noteUncheckedFinish()
        delegate.agentDidComplete(summary: nil)
        await drainMainQueue()
        let entry = try XCTUnwrap(tree.activePath().last?.entry)
        XCTAssertEqual(entry.text, "Not checked by tests")
        XCTAssertTrue(entry.isUncheckedFinishNotice)
        XCTAssertFalse(entry.isAssistantReply)
        XCTAssertTrue(LLMPanelView.panelShows(entry, isProcessing: false, hasPipelineTrace: true, debugMode: false))

        delegate.agentDidComplete(summary: nil)
        await drainMainQueue()
        XCTAssertEqual(tree.activePath().count, 1, "the next turn starts without the caveat")
    }

    /// A reply can end normally with the goal unmet. The line under it says
    /// so, once, and an ordinary question gets no line.
    func testTheGoalResultFollowsTheReplyItBelongsTo() async throws {
        let counts = HarnACPValue.object(["met_count": .int(1), "required_count": .int(3)])
        let rows: [(kind: String, reason: String, requirements: HarnACPValue, text: String?, quiet: Bool)] = [
            ("achieved", "goal_assessed", .null, "Goal met.", true),
            ("partially_achieved", "requirements_unmet", counts, "Goal partly met: 1 of 3 requirements.", false),
            ("not_achieved", "requirements_unmet", counts, "Goal not met: 1 of 3 requirements.", false),
            ("not_achieved", "completion_not_accepted", .null, "Goal not met.", false),
            ("unknown", "pending_effects", counts, "Burin could not tell whether the goal was met.", false),
            ("unknown", "unassessed", .null, nil, true),
            ("unknown", "no_declared_requirements", .null, nil, true)
        ]
        for row in rows {
            let tree = ConversationTree()
            let delegate = IDEAgentDelegate(tree: tree)
            delegate.noteGoalResult(.object([
                "kind": .string(row.kind), "reason": .string(row.reason), "requirements": row.requirements
            ]))
            delegate.agentDidComplete(summary: nil)
            delegate.agentDidComplete(summary: nil)
            await drainMainQueue()
            let entries = tree.activePath().map(\.entry)
            XCTAssertEqual(entries.map(\.text), row.text.map { [$0] } ?? [], row.kind)
            for entry in entries {
                XCTAssertTrue(entry.isClosingNotice)
                XCTAssertEqual(entry.notice?.level == .info, row.quiet)
                XCTAssertTrue(LLMPanelView.panelShows(
                    entry, isProcessing: false, hasPipelineTrace: true, debugMode: false
                ))
            }
        }
    }

    func testReleasedDelegateCannotPublishIntoAReplacementTurn() async throws {
        let defaults = try XCTUnwrap(TestUserDefaults.suite("ReleasedDelegate-\(UUID())"))
        let manager = ConversationManager(defaults: defaults)
        let tree = ConversationTree()
        enqueueReleasedOutcome(tree: tree, manager: manager, failed: true)
        manager.executionGeneration = UUID()
        await drainMainQueue()
        XCTAssertTrue(tree.activePath().isEmpty)
    }

    private func enqueueReleasedOutcome(tree: ConversationTree, manager: ConversationManager? = nil, failed: Bool) {
        let delegate = IDEAgentDelegate(tree: tree, manager: manager)
        if failed {
            delegate.agentDidFail(error: "Provider readiness refused the turn.")
        } else {
            delegate.agentDidCancel()
        }
    }

    func testFailedTurnNoticeStaysInThePanelAfterTheRun() async throws {
        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)
        // The notice the 2026-10-02 session produced and never showed.
        let notice = "The model provider is unavailable. Check the connection or switch models, then retry."

        delegate.agentDidFail(error: notice)
        await drainMainQueue()

        let entry = try XCTUnwrap(tree.activePath().last?.entry)
        XCTAssertEqual(entry.text, "Error: \(notice)")
        XCTAssertTrue(
            LLMPanelView.panelShows(entry, isProcessing: false, hasPipelineTrace: true, debugMode: false),
            "the panel must keep the failure notice once the trace card is up"
        )
        XCTAssertTrue(entry.notice?.isVisible(at: .minimal) ?? true, "no density may hide why a turn failed")
        XCTAssertFalse(entry.isAssistantReply, "a failure notice is not the model's reply")
    }

    func testASpendingStopKeepsItsWayToTheLimitInTheChat() async throws {
        let tree = ConversationTree()
        IDEAgentDelegate(tree: tree).agentDidFail(HarnTurnFailure(message: "Stopped at a session limit.", remedy: .spendingLimit))
        await drainMainQueue()
        let entry = try XCTUnwrap(tree.activePath().last?.entry)
        XCTAssertEqual(entry.notice?.remedy, .spendingLimit)
    }

    /// A stop adds no transcript line: the reply ends where it stopped.
    func testCancelledTurnAddsNoTranscriptLine() async {
        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)

        delegate.agentDidCancel()
        await drainMainQueue()

        XCTAssertTrue(tree.activePath().isEmpty)
    }

    /// A reloaded conversation must not turn an old failure line into a
    /// model reply for the dispatcher summary.
    func testFailureNoticeSurvivesSaveAndReload() throws {
        let service = ChatHistoryService(projectRoot: nil)
        let id = service.createConversation(title: "Turn outcome reload")
        defer { service.deleteConversation(id: id) }
        let failure = ChatEntry.turnOutcomeNotice("Error: The model provider is unavailable.", level: .error)

        service.saveEntriesImmediately([failure], for: id)
        let saved = try XCTUnwrap(service.conversations.first { $0.id == id }?.messages.first)
        let decoded = try JSONDecoder().decode(SavedMessage.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(decoded.noticeLevel, "error")
        let restored = try XCTUnwrap(service.restoreEntries(for: id).first)

        XCTAssertEqual(restored.notice?.level, .error)
        XCTAssertFalse(restored.isAssistantReply)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
