import Foundation
import XCTest
@testable import BurinCore

final class HarnHistoryAnchorTests: XCTestCase {
    func testIdenticalAnswersRetainSeparateCanonicalIdentitiesAndUserDeliveryBindsByID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-anchor-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = HistoryAnchorRecorder()
        let context = AgentContext(projectRoot: root.path, task: "test")
        context.hostCallbacks = HostCallbackRegistry()
        let host = HarnHostServer(
            context: context, environment: MinimalAgentEnvironment(projectRoot: root.path),
            delegate: recorder, pipelineBridge: HarnPipelineBridge(agentDelegate: recorder, startTime: Date())
        )
        for source in ["first-publication", "second-publication"] {
            host.handleNotification(method: "session/update", params: .object([
                "sessionId": .string("parent"), "update": .object([
                    "sessionUpdate": .string("agent_message_chunk"),
                    "content": .object(["type": .string("text"), "text": .string("Same answer")]),
                    "historySourceEventId": .string(source)
                ])
            ]))
        }
        host.appendAssistantMessageChunk("Host callback text")
        host.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("parent"), "update": .object([
                "sessionUpdate": .string("user_message"), "messageId": .string("optimistic-bubble"),
                "content": .array([.object(["type": .string("text"), "text": .string("User request")])]),
                "historySourceEventId": .string("saved-user-message")
            ])
        ]))
        let bindings = recorder.state.withLock { $0 }
        XCTAssertEqual(bindings.assistant.map { $0.1.sourceEventId }, ["first-publication", "second-publication"])
        XCTAssertEqual(Set(bindings.assistant.map { $0.0 }).count, 2)
        XCTAssertEqual(Set(bindings.textNodes).count, 3,
                       "text without saved history must not extend an anchored answer")
        XCTAssertEqual(bindings.user.map { $0.0 }, ["optimistic-bubble"])
        XCTAssertEqual(bindings.user.map { $0.1 }, [HarnHistoryAnchor(sessionId: "parent", sourceEventId: "saved-user-message")])
    }
}

private final class HistoryAnchorRecorder: AgentDelegate {
    struct State {
        var assistant: [(UUID, HarnHistoryAnchor)] = []
        var user: [(String, HarnHistoryAnchor)] = []
        var textNodes: [UUID] = []
    }
    let state = MutexBox(initialState: State())
    func agentDidReceiveTextDelta(_ text: String, nodeId: UUID) {
        state.withLock { $0.textNodes.append(nodeId) }
    }
    func agentDidBindHistoryAnchor(_ anchor: HarnHistoryAnchor, nodeId: UUID) {
        state.withLock { $0.assistant.append((nodeId, anchor)) }
    }
    func agentDidBindUserHistoryAnchor(_ anchor: HarnHistoryAnchor, messageId: String) {
        state.withLock { $0.user.append((messageId, anchor)) }
    }
}
