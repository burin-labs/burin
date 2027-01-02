import BurinCore
import ViewInspector
import XCTest
@testable import BurinApp

/// A stopped run offers the model picker, and itself again once the model is another.
@MainActor
final class OtherModelButtonTests: XCTestCase {
    private let choose = "Choose a model"
    private let retry = L10n.Chat.sendAgain

    func testTheChatOffersAModelAndThenTheRetryUntilTheNextMessage() throws {
        AccessibilityProbe.enable()
        let pane = try MountedAssistantPane(messageCount: 2)
        defer { pane.close() }
        let older = stopped(on: ModelRegistry.shared.selectedModel)
        let newest = stopped(on: ModelRegistry.shared.selectedModel)
        for entry in [message("First"), older, message("Second"), newest] {
            pane.manager.tree.append(entry: entry, parentId: nil)
        }
        pane.settle()
        XCTAssertEqual(buttons(choose, in: pane), 1, "only the newest stop can be retried")
        XCTAssertEqual(buttons(retry, in: pane), 0)

        pane.manager.tree.updateEntry(id: newest.id) { $0.stoppedModel = self.otherModel }
        pane.settle()
        XCTAssertEqual(buttons(choose, in: pane), 0)
        XCTAssertEqual(buttons(retry, in: pane), 1)

        pane.manager.tree.append(entry: message("Third"), parentId: nil)
        pane.settle()
        XCTAssertEqual(buttons(retry, in: pane), 0, "a new message removes the button")
    }

    /// An unsent message has a retry of its own, and one is enough.
    func testAnUnsentMessageNeverHasTwoRetries() throws {
        AccessibilityProbe.enable()
        let pane = try MountedAssistantPane(messageCount: 2)
        defer { pane.close() }
        var unsent = message("First")
        unsent.isUnsent = true
        let notice = stopped(on: ModelRegistry.shared.selectedModel)
        for entry in [unsent, notice] { pane.manager.tree.append(entry: entry, parentId: nil) }
        pane.settle()
        XCTAssertEqual(buttons(choose, in: pane), 1)
        XCTAssertTrue(pane.manager.canRetry(unsent), "the message lost its own retry")

        pane.manager.tree.updateEntry(id: notice.id) { $0.stoppedModel = self.otherModel }
        pane.settle()
        XCTAssertEqual(buttons(choose, in: pane), 0)
        XCTAssertEqual(buttons(retry, in: pane), 1)
    }

    func testAStoredMessageWithoutAnAnswerHasOneRetry() throws {
        AccessibilityProbe.enable()
        let pane = try MountedAssistantPane(messageCount: 2)
        defer { pane.close() }
        var waiting = message("First")
        waiting.callerMessageId = "saved"
        let notice = stopped(on: otherModel)
        for entry in [waiting, notice] { pane.manager.tree.append(entry: entry, parentId: nil) }
        pane.settle()
        XCTAssertEqual(pane.manager.missingReply(to: waiting), L10n.Chat.noAnswer)
        XCTAssertEqual(buttons(retry, in: pane), 1)
        pane.manager.tree.append(entry: message("Second"), parentId: nil)
        pane.settle()
        XCTAssertEqual(buttons(retry, in: pane), 0)
    }

    func testAgentModeOffersTheSame() throws {
        let manager = ConversationManager()
        let entry = stopped(on: ModelRegistry.shared.selectedModel)
        manager.tree.append(entry: message("First"), parentId: nil)
        manager.tree.append(entry: entry, parentId: nil)
        let view = AgentModeView(
            conversation: manager, fileSystem: FileSystemModel(), harnSidebarStore: HarnOrchestratorSidebarStore()
        )
        XCTAssertNoThrow(try view.agentMessageView(entry).inspect().find(button: choose))

        var changed = entry
        changed.stoppedModel = otherModel
        try view.agentMessageView(changed).inspect().find(button: retry).tap()
        XCTAssertTrue(manager.isProcessing, "the retry did not start")
        XCTAssertThrowsError(try view.agentMessageView(changed).inspect().find(button: retry), "offered during the run")
        manager.cancelCurrentOperation()
    }

    private func message(_ text: String) -> ChatEntry {
        ChatEntry(kind: .userMessage, text: text, origin: .ideUser, stream: .conversation)
    }

    private func stopped(on model: LLMModel) -> ChatEntry {
        .turnOutcomeNotice("Error: The model did not answer.", level: .error, remedies: [.otherModel], model: model)
    }

    private var otherModel: LLMModel {
        LLMModel(id: "another-model", name: "Another model", provider: .openai, capabilities: [], contextWindow: 1)
    }

    private func buttons(_ title: String, in pane: MountedAssistantPane) -> Int {
        AccessibilityProbe.elements(title, in: pane.host).count
    }
}
