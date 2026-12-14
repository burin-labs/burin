import XCTest
@testable import BurinApp

@MainActor
final class ConversationCompressionTests: XCTestCase {

    // MARK: - Context accounting

    func testEstimateTokensSimpleText() {
        let manager = ConversationManager()
        XCTAssertEqual(manager.estimateTokens("Hello World!"), 3)
        XCTAssertEqual(manager.estimateTokens(""), 1)
    }

    func testEstimateMessageTokensTextContent() {
        let manager = ConversationManager()
        let message: [String: Any] = ["role": "user", "content": "Hello World!"]
        XCTAssertEqual(manager.estimateMessageTokens(message), 3)
    }

    func testEstimateMessageTokensBlockContent() {
        let manager = ConversationManager()
        let message: [String: Any] = [
            "role": "assistant",
            "content": [
                ["type": "text", "text": "Here is the result"],
                ["type": "other", "content": "{" + "\"path\": \"src/App.swift\"}"]
            ] as [[String: Any]]
        ]
        XCTAssertGreaterThan(manager.estimateMessageTokens(message), 0)
    }

    func testContextUsageReflectsMessageHistory() {
        let manager = ConversationManager()

        manager.messageHistory.removeAll()
        manager.updateContextUsage()
        XCTAssertEqual(manager.contextUsagePercent, 0.0, accuracy: 0.001)

        manager.messageHistory.append(["role": "user", "content": "Short message for usage accounting"])
        manager.updateContextUsage()
        XCTAssertGreaterThan(manager.contextUsagePercent, 0.0)
        XCTAssertGreaterThan(manager.estimatedTokensUsed, 0)
    }

    func testCompressionIsUITestOnlyNoMutationWhenBelowThreshold() {
        let manager = ConversationManager()

        for i in 0..<6 {
            if i % 2 == 0 {
                manager.messageHistory.append(["role": "user", "content": "Message \(i)"])
            } else {
                manager.messageHistory.append(["role": "assistant", "content": "Reply \(i)"])
            }
        }

        let before = manager.messageHistory.count
        manager.compressHistoryIfNeeded()
        XCTAssertEqual(manager.messageHistory.count, before)
    }
}
