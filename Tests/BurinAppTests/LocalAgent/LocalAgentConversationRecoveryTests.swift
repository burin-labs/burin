import Foundation
import XCTest
@testable import BurinApp
@testable import BurinCore
import AcceptanceSupport

@MainActor
final class LocalAgentConversationRecoveryTests: XCTestCase {
    func testReplayAndTaskListFailuresRetainTheirReasonOnDisk() async throws {
        for endpoint in ["events", "tasks"] {
            try await withConversation { manager, cache in
                let entered = expectation(description: "Reached \(endpoint) endpoint")
                let http = GatedAttachHTTPClient(endpoint: endpoint, entered: entered)
                let request = try attachRequest()
                let client = LocalAgentServerClient(baseURL: request.baseURL, httpClient: http)
                await manager.attachLocalAgentSession(request, client: client)
                await fulfillment(of: [entered], timeout: 5)
                let handle = try XCTUnwrap(manager.activeLocalAgentSession)
                let task = try XCTUnwrap(manager.activeLocalAgentAttachTask)

                await http.release(status: 503)
                await task.value

                XCTAssertNil(manager.activeLocalAgentSession)
                let entry = try XCTUnwrap(HarnSessionRegistry.shared.entries.first { $0.id == handle.registryID })
                XCTAssertEqual(entry.state, .failed)
                let reason = try XCTUnwrap(entry.failureReason)
                XCTAssertTrue(reason.contains("HTTP 503"))
                let failure = try XCTUnwrap(manager.entries.first { $0.text == reason })
                XCTAssertEqual(try XCTUnwrap(failure.notice).level, .error)
                XCTAssertFalse(failure.isAssistantReply)
                XCTAssertTrue(LLMPanelView.panelShows(
                    failure, isProcessing: false, hasPipelineTrace: true, debugMode: false
                ))
                cache.flush()
                let record = try XCTUnwrap(cache.load().records.first { $0.id == handle.registryID.uuidString })
                XCTAssertEqual(record.state, "failed")
                XCTAssertEqual(record.failureReason, reason)
                let paths = await http.paths
                XCTAssertEqual(paths.count, endpoint == "events" ? 1 : 2)
            }
        }
    }

    func testLateFailureAndReplayCannotDetachAReplacementOfTheSameSession() async throws {
        for status in [503, 200] {
            try await withConversation { manager, _ in
                let request = try attachRequest()
                let oldEntered = expectation(description: "Old replay reached")
                let oldHTTP = GatedAttachHTTPClient(endpoint: "events", entered: oldEntered, replayText: "Obsolete replay")
                await manager.attachLocalAgentSession(request, client: LocalAgentServerClient(
                    baseURL: request.baseURL, httpClient: oldHTTP
                ))
                await fulfillment(of: [oldEntered], timeout: 5)
                let old = try XCTUnwrap(manager.activeLocalAgentSession)
                let oldTask = try XCTUnwrap(manager.activeLocalAgentAttachTask)

                let newEntered = expectation(description: "Replacement replay reached")
                let newHTTP = GatedAttachHTTPClient(endpoint: "events", entered: newEntered)
                await manager.attachLocalAgentSession(request, client: LocalAgentServerClient(
                    baseURL: request.baseURL, httpClient: newHTTP
                ))
                await fulfillment(of: [newEntered], timeout: 5)
                let replacement = try XCTUnwrap(manager.activeLocalAgentSession)
                let replacementTask = try XCTUnwrap(manager.activeLocalAgentAttachTask)
                let entryCount = manager.entries.count
                let transcriptCount = manager.transcriptStore.count
                XCTAssertNotEqual(old.registryID, replacement.registryID)

                await oldHTTP.release(status: status)
                await oldTask.value

                XCTAssertEqual(manager.activeLocalAgentSession?.registryID, replacement.registryID)
                XCTAssertEqual(manager.currentHarnRegistrySessionId, replacement.registryID)
                XCTAssertEqual(manager.entries.count, entryCount)
                XCTAssertEqual(manager.transcriptStore.count, transcriptCount, "A late replay must not enter the canonical transcript")
                XCTAssertEqual(HarnSessionRegistry.shared.entries.first { $0.id == replacement.registryID }?.state, .running)
                XCTAssertEqual(HarnSessionRegistry.shared.entries.first { $0.id == old.registryID }?.state, .finished)
                let paths = await oldHTTP.paths
                XCTAssertEqual(paths.count, 1, "An obsolete replay must not continue to the task-list endpoint")

                manager.detachLocalAgentSession()
                await newHTTP.release(status: 200)
                await replacementTask.value
                XCTAssertNil(manager.activeLocalAgentSession)
                let finished = try XCTUnwrap(HarnSessionRegistry.shared.entries.first { $0.id == replacement.registryID })
                XCTAssertEqual(finished.state, .finished)
                XCTAssertNil(finished.failureReason)
            }
        }
    }

    private func attachRequest() throws -> LocalAgentConversationAttachRequest {
        let url = try XCTUnwrap(URL(string: "http://attach-test.invalid"))
        return try XCTUnwrap(LocalAgentConversationAttachRequest(
            sessionID: "same-session", baseURL: url
        ))
    }

    private func withConversation(
        _ body: (ConversationManager, PersistentSessionRegistry) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("attach-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "attach-recovery-\(UUID())"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        manager.projectRoot = directory.path
        let registry = HarnSessionRegistry.shared
        let previousCache = registry.persistentCache
        let previousIDs = Set(registry.entries.map(\.id))
        let cache = PersistentSessionRegistry(storeURL: directory.appendingPathComponent("registry.json"))
        registry.persistentCache = cache
        defer {
            manager.detachLocalAgentSession()
            for id in registry.entries.map(\.id) where !previousIDs.contains(id) {
                registry.remove(id: id)
            }
            cache.flush()
            registry.persistentCache = previousCache
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try await body(manager, cache)
    }
}

private actor GatedAttachHTTPClient: HarnAgentsHTTPClient {
    let endpoint: String
    let entered: XCTestExpectation
    let replayText: String?
    private var continuation: CheckedContinuation<Int, Never>?
    private(set) var paths: [String] = []

    init(endpoint: String, entered: XCTestExpectation, replayText: String? = nil) {
        self.endpoint = endpoint
        self.entered = entered
        self.replayText = replayText
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        paths.append(url.path)
        guard url.path.hasSuffix("/events") || url.path.hasSuffix("/tasks") else {
            throw LocalAgentServerError.transport("Unexpected fixture endpoint")
        }
        let status: Int
        if url.path.hasSuffix("/\(endpoint)") {
            status = await withCheckedContinuation {
                continuation = $0
                entered.fulfill()
            }
        } else {
            status = 200
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        let data: Data
        if status == 200, url.path.hasSuffix("/events"), let replayText {
            data = try JSONSerialization.data(withJSONObject: ["data": [[
                "id": "obsolete-event", "type": "agent_message_chunk",
                "session_id": "same-session", "content": replayText
            ]]])
        } else {
            data = Data((status == 200 ? "{\"data\":[]}" : "attach endpoint unavailable").utf8)
        }
        return (data, response)
    }

    func release(status: Int) {
        continuation?.resume(returning: status)
        continuation = nil
    }
}
