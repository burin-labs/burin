import BurinCore
import XCTest
@testable import BurinApp
import AcceptanceSupport

/// A companion device's sketch must never leak into a later, unrelated
/// prompt. `startTurn` stages images and attachments only for a send that
/// will start a turn.
@MainActor
final class StartTurnStagingTests: XCTestCase {
    func testRefusedTurnStagesNothing() {
        let suite = "StartTurnStagingTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let conversation = ConversationManager(defaults: defaults)
        conversation.provider = nil

        let started = conversation.startTurn(
            "✏️ Sketch from iPad, 1 page, 3 strokes",
            images: [Data([0x89, 0x50, 0x4E, 0x47])],
            contentBlocks: [.dict(["type": .string("resource")])]
        )

        XCTAssertFalse(started)
        XCTAssertTrue(conversation.pendingImages.isEmpty)
        XCTAssertTrue(conversation.pendingPromptContentBlocks.isEmpty)
        XCTAssertEqual(conversation.buildMessageText("next prompt"), "next prompt")
    }

    /// While another send waits on its prompt hooks, a sketch must not start
    /// a turn and overwrite that send's staged inputs.
    func testTurnBeingAdmittedRefusesAnother() {
        let suite = "StartTurnStagingTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let conversation = ConversationManager(defaults: defaults)
        conversation.admittingTurn = true

        XCTAssertFalse(conversation.startTurn("sketch", images: [Data([1])], contentBlocks: []))
        XCTAssertTrue(conversation.pendingImages.isEmpty)
    }

    /// Clearing the conversation mid-admission must release the reservation,
    /// or every later send would be refused.
    func testClearReleasesAdmission() {
        let suite = "StartTurnStagingTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let conversation = ConversationManager(defaults: defaults)
        var answered: Bool?
        conversation.admittingTurn = true
        conversation.pendingTurnAdmission = { answered = $0 }
        // A sketch already moved into the turn's prompt before the clear.
        conversation.pendingPromptImageContent = [.dict(["type": .string("resource")])]

        conversation.clearConversation()

        XCTAssertFalse(conversation.admittingTurn)
        XCTAssertEqual(answered, false)
        XCTAssertTrue(conversation.pendingPromptImageContent.isEmpty, "the next prompt never carries the cleared sketch")
    }

    /// A send owns what was staged when it started: an image the composer
    /// stages while that send's hooks run stays with the composer.
    func testSendKeepsOnlyWhatWasStagedAtStart() {
        let suite = "StartTurnStagingTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let conversation = ConversationManager(defaults: defaults)
        conversation.pendingImages = [Data([1])]
        conversation.pendingPromptContentBlocks = [.dict(["type": .string("resource")])]
        let originalID = UUID()
        conversation.pendingUserMessageID = originalID

        let taken = conversation.takeStagedTurnInputs()
        conversation.pendingImages = [Data([2])]
        let laterID = UUID()
        conversation.pendingUserMessageID = laterID

        XCTAssertEqual(taken.images, [Data([1])])
        XCTAssertEqual(taken.projectRoot, conversation.projectRoot)
        XCTAssertEqual(taken.conversationID, conversation.draftConversationID)
        XCTAssertEqual(taken.contentBlocks.count, 1)
        XCTAssertEqual(taken.userMessageID, originalID)
        XCTAssertEqual(conversation.pendingUserMessageID, laterID)
        XCTAssertEqual(conversation.pendingImages, [Data([2])])
        XCTAssertTrue(conversation.pendingPromptContentBlocks.isEmpty)
    }

    /// Images sent while another send is being admitted are not staged for a
    /// later message; the person is told instead.
    func testImagesDuringAdmissionAreNotStaged() {
        let suite = "StartTurnStagingTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let conversation = ConversationManager(defaults: defaults)
        conversation.admittingTurn = true

        conversation.sendMessageWithImages("look at this", images: [Data([9])])

        XCTAssertTrue(conversation.pendingImages.isEmpty)
        XCTAssertTrue(conversation.entries.contains { $0.text.hasPrefix("Images weren't attached") })
    }

    /// Retry on a sketch turn must re-send the sketch, not only
    /// the bubble's summary, including after a rollback to an earlier sketch,
    /// and must never attach one message's sketch to another.
    func testRetryAndRollbackUseTheAdmittedRowsContent() {
        let suite = "StartTurnStagingTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let conversation = ConversationManager(defaults: defaults)
        let sketch: [HarnValue] = [.dict(["type": .string("resource"), "uri": .string("burin-sketch://s1")])]
        var entry = ChatEntry(kind: .userMessage, text: "Sketch from iPad")
        entry.userTurnContent = UserTurnContent(prompt: "[Loaded Skills]\nKeep evidence.\n\nSketch from iPad", attachments: sketch)
        let sketchNode = conversation.tree.append(entry: entry, parentId: nil)
        let laterNode = conversation.tree.append(entry: ChatEntry(kind: .userMessage, text: "plain follow-up"), parentId: nil)
        conversation.rebuildMessageHistory()
        XCTAssertEqual(conversation.messageHistory.last?["content"] as? String, "plain follow-up")
        XCTAssertNil(conversation.tree.nodes[laterNode]?.entry.userTurnContent)
        conversation.tree.rollbackTo(nodeId: sketchNode)
        XCTAssertNotEqual(conversation.tree.activePath().last?.id, laterNode)
        conversation.rebuildMessageHistory()
        XCTAssertEqual(conversation.tree.nodes[sketchNode]?.entry.userTurnContent, entry.userTurnContent)
        let replay = conversation.messageHistory.last?["content"] as? [[String: Any]]
        XCTAssertEqual(replay?.first?["uri"] as? String, "burin-sketch://s1")
        XCTAssertEqual(replay?.last?["text"] as? String, entry.userTurnContent?.prompt)
    }

    /// A retry sends the newest message, so an older answer must not offer it,
    /// and a caveat or notice under the newest one must not take it away.
    func testOnlyTheNewestAnswerOffersRetry() {
        let suite = "StartTurnStagingTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let conversation = ConversationManager(defaults: defaults)
        conversation.entries = [
            ChatEntry(kind: .userMessage, text: "one"), ChatEntry(kind: .assistantText, text: "first"),
            ChatEntry(kind: .userMessage, text: "two"), ChatEntry(kind: .assistantText, text: "second"),
            .uncheckedFinishNotice()
        ]
        conversation.appendTurnRewindNotice("Files were not changed.")
        XCTAssertEqual(conversation.entries.filter { conversation.canRetry($0) }.map(\.text), ["second"])
        var unsent = ChatEntry(kind: .userMessage, text: "three")
        unsent.isUnsent = true
        conversation.entries += [unsent]
        XCTAssertEqual(conversation.entries.filter { conversation.canRetry($0) }.map(\.text), ["three"])
        conversation.isProcessing = true
        XCTAssertTrue(conversation.entries.filter { conversation.canRetry($0) }.isEmpty)
    }

    func testAssemblyBindsInputBeforeSuspensionAndPreservesLaterComposerDraft() {
        let suite = "StartTurnStagingTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let conversation = ConversationManager(defaults: defaults)
        let original = HarnValue.dict(["type": .string("resource"), "resource": .dict([
            "uri": .string("burin-attachment://first"), "text": .string("original sketch")
        ])])
        conversation.pendingPromptContentBlocks = [original]
        conversation.pendingResourceContent = "original MCP resource"
        let staged = conversation.takeStagedTurnInputs()
        let later = HarnValue.dict(["type": .string("resource"), "resource": .dict([
            "uri": .string("burin-attachment://later"), "text": .string("later sketch")
        ])])
        conversation.pendingPromptContentBlocks = [later]
        conversation.pendingImages = [Data([9])]
        let input = conversation.assemblePrompt("first", staged: staged)
        XCTAssertEqual(input.blocks.first, original.toACPValue())
        XCTAssertEqual(input.prompt, "[Attached MCP Resource]\noriginal MCP resource\n\nfirst")
        XCTAssertEqual(conversation.pendingPromptContentBlocks, [later])
        XCTAssertEqual(conversation.pendingImages, [Data([9])])
        XCTAssertTrue(conversation.pendingPromptImageContent.isEmpty)
    }
}
