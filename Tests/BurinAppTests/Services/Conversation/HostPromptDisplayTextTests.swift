import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class HostPromptDisplayTextTests: XCTestCase {
    /// The bubble carries the short action label while the entry keeps the
    /// full prompt the model receives.
    func testHostComposedTurnShowsLabelAndKeepsFullPrompt() async throws {
        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        defer { manager.agentTask?.cancel() }
        let prompt = "Fix this error in calc.py at line 3:\n\nError: boom\n\nRead the file and apply the fix."

        manager.sendMessage(prompt, displayText: "Fix with AI, calc.py:3")

        var entry: ChatEntry?
        for _ in 0..<200 where entry == nil {
            entry = manager.entries.first { $0.kind == .userMessage }
            if entry == nil { try await Task.sleep(nanoseconds: 25_000_000) }
        }
        let user = try XCTUnwrap(entry, "the turn never reached the transcript model")
        XCTAssertEqual(user.displayText, "Fix with AI, calc.py:3")
        XCTAssertEqual(user.text, prompt)
        XCTAssertEqual(user.userTurnContent?.prompt, prompt)
        XCTAssertNil(manager.pendingDisplayText, "the label must not leak into the next turn")
    }

    func testDisplayTextSurvivesHistoryRestore() throws {
        var entry = ChatEntry(kind: .userMessage, text: "full prompt")
        entry.origin = .ideUser
        entry.displayText = "Review PR #7"
        let saved = SavedMessage(
            id: entry.id, kind: "user", text: entry.text, origin: entry.origin.rawValue,
            isToolError: false, timestamp: entry.timestamp, displayText: entry.displayText
        )
        let decoded = try JSONDecoder().decode(SavedMessage.self, from: JSONEncoder().encode(saved))
        let restored = ChatHistoryService(projectRoot: nil).restoreEntries(from: [decoded])
        XCTAssertEqual(restored.first?.displayText, "Review PR #7")
        XCTAssertEqual(restored.first?.text, "full prompt")
    }

    /// Canonical hydration rebuilds rows from Harn's timeline, which has no label;
    /// the rebuilt row must take it from the cached row with the same prompt.
    func testCanonicalRebuildKeepsTheLabelOfAMatchingPrompt() {
        let cached = [
            SavedMessage(id: UUID(), kind: "user", text: "full prompt", origin: "ide_user",
                         isToolError: false, timestamp: Date(), displayText: "Review PR #7"),
            SavedMessage(id: UUID(), kind: "user", text: "typed by the person", origin: "ide_user",
                         isToolError: false, timestamp: Date())
        ]
        let rebuilt = [
            SavedMessage(id: UUID(), kind: "user", text: "typed by the person", origin: "ide_user",
                         isToolError: false, timestamp: Date()),
            SavedMessage(id: UUID(), kind: "user", text: "full prompt", origin: "ide_user",
                         isToolError: false, timestamp: Date()),
            SavedMessage(id: UUID(), kind: "assistant", text: "full prompt", origin: "agent",
                         isToolError: false, timestamp: Date())
        ]

        let result = ChatHistoryService.carryingDisplayText(rebuilt, from: cached)

        XCTAssertNil(result[0].displayText)
        XCTAssertEqual(result[1].displayText, "Review PR #7")
        XCTAssertNil(result[2].displayText, "only user rows take a label")
    }

    /// A labeled action sent while a turn runs is steering input; its bubble
    /// keeps the label too.
    func testSteeringKeepsTheLabel() {
        let manager = ConversationManager()
        manager.sendMidTurnSteering("full prompt", displayText: "Review PR #7")
        let entry = manager.entries.first { $0.kind == .userMessage }
        XCTAssertEqual(entry?.displayText, "Review PR #7")
        XCTAssertEqual(entry?.text, "full prompt")
    }

    /// With no VM and no attached session the attached-agent route falls back
    /// to a normal turn, which must still carry the label.
    func testAttachedRouteFallbackKeepsTheLabel() async throws {
        let manager = ConversationManager()
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        defer { manager.agentTask?.cancel() }

        manager.sendMessageToAttachedLocalAgent("full prompt", displayText: "Explain, calc.py")

        var entry: ChatEntry?
        for _ in 0..<200 where entry == nil {
            entry = manager.entries.first { $0.kind == .userMessage }
            if entry == nil { try await Task.sleep(nanoseconds: 25_000_000) }
        }
        XCTAssertEqual(entry?.displayText, "Explain, calc.py")
    }
}
