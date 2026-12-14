import XCTest
import BurinCore
@testable import BurinApp

/// Conversation persistence, panel preference decoding, and visible mode distinctions.
final class LLMPanelLayoutTests: XCTestCase {
    func testSavedConversationCodableRoundTrip() throws {
        let original = SavedConversation(
            title: "Round trip test",
            messages: [
                SavedMessage(
                    kind: "user",
                    text: "Hello",
                    toolName: nil,
                    toolInput: nil,
                    toolInputJson: nil,
                    toolResult: nil,
                    isToolError: false,
                    timestamp: Date(timeIntervalSince1970: 100)
                ),
                SavedMessage(
                    kind: "assistant",
                    text: "Hi there!",
                    toolName: nil,
                    toolInput: nil,
                    toolInputJson: nil,
                    toolResult: nil,
                    isToolError: false,
                    timestamp: Date(timeIntervalSince1970: 101)
                )
            ],
            tokenCount: 50
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SavedConversation.self, from: data)

        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.title, "Round trip test")
        XCTAssertEqual(decoded.messages.count, 2)
        XCTAssertEqual(decoded.messages[0].kind, "user")
        XCTAssertEqual(decoded.messages[0].text, "Hello")
        XCTAssertEqual(decoded.messages[1].kind, "assistant")
        XCTAssertEqual(decoded.messages[1].text, "Hi there!")
        XCTAssertEqual(decoded.tokenCount, 50)
        XCTAssertEqual(decoded.history, .legacyLocal())
    }

    func testSavedMessageWithToolFields() throws {
        for isToolError in [false, true] {
            let message = SavedMessage(
                kind: "tool",
                text: "Running search...",
                toolName: "search",
                toolInput: "query=hello",
                toolInputJson: "{\"query\":\"hello\"}",
                toolResult: "Found 3 results",
                isToolError: isToolError,
                timestamp: Date(timeIntervalSince1970: 200)
            )
            let data = try JSONEncoder().encode(message)
            let decoded = try JSONDecoder().decode(SavedMessage.self, from: data)

            XCTAssertEqual(decoded.kind, "tool")
            XCTAssertEqual(decoded.text, "Running search...")
            XCTAssertEqual(decoded.toolName, "search")
            XCTAssertEqual(decoded.toolInput, "query=hello")
            XCTAssertEqual(decoded.toolInputJson, "{\"query\":\"hello\"}")
            XCTAssertEqual(decoded.toolResult, "Found 3 results")
            XCTAssertEqual(decoded.isToolError, isToolError)
            XCTAssertEqual(decoded.timestamp, Date(timeIntervalSince1970: 200))
        }
    }

    func testVisibleChatModesCombineAskAndResearch() {
        XCTAssertEqual(ChatMode.visibleCases, [.agent, .plan, .architect, .ask])
        XCTAssertFalse(ChatMode.visibleCases.contains(.research))
    }

    func testChatModeIconsAreUnique() {
        let icons = ChatMode.allCases.map(\.icon)
        XCTAssertEqual(Set(icons).count, icons.count, "Each ChatMode should have a unique icon")
    }

    func testChatModeDescriptionsAreUnique() {
        let descriptions = ChatMode.allCases.map(\.description)
        XCTAssertEqual(Set(descriptions).count, descriptions.count, "Each ChatMode should have a unique description")
    }

    func testLayoutPreferenceLLMPanelCodableRoundTrip() throws {
        var preference = LayoutPreference()
        preference.llmPanelWidth = 450
        preference.llmPanelPosition = .left
        preference.showLLMPanel = false
        preference.lastLLMPanelWidth = 450
        let data = try JSONEncoder().encode(preference)
        let decoded = try JSONDecoder().decode(LayoutPreference.self, from: data)

        XCTAssertEqual(decoded.llmPanelWidth, 450)
        XCTAssertEqual(decoded.llmPanelPosition, .left)
        XCTAssertFalse(decoded.showLLMPanel)
        XCTAssertEqual(decoded.lastLLMPanelWidth, 450)
    }

    func testLayoutPreferenceBackwardsCompatMissingLLMFields() throws {
        let data = Data("{\"fileTreePosition\":\"left\",\"terminalPosition\":\"bottom\"}".utf8)
        let decoded = try JSONDecoder().decode(LayoutPreference.self, from: data)

        XCTAssertEqual(decoded.llmPanelPosition, .right)
        XCTAssertEqual(decoded.llmPanelWidth, 320)
        XCTAssertTrue(decoded.showLLMPanel)
        XCTAssertEqual(decoded.lastLLMPanelWidth, 320)
    }
}
