import XCTest
@testable import BurinApp
@testable import BurinCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor
final class LocalAgentAttachManagerTests: XCTestCase {
    func testAttachRequestRejectsBlankSessionIDsAndNormalizesValidIdentity() throws {
        let baseURL = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        XCTAssertNil(LocalAgentConversationAttachRequest(sessionID: " \n ", baseURL: baseURL))

        let request = try XCTUnwrap(LocalAgentConversationAttachRequest(
            sessionID: "  sess-1 \n",
            baseURL: baseURL
        ))
        XCTAssertEqual(request.sessionID, "sess-1")

        let notification = Notification(
            name: .attachLocalAgentSessionToConversation,
            userInfo: [
                LocalAgentConversationAttachRequest.sessionIDKey: "\t",
                LocalAgentConversationAttachRequest.baseURLKey: baseURL
            ]
        )
        XCTAssertNil(LocalAgentConversationAttachRequest(notification: notification))
    }

    func testConnectButtonDisabledWhenBaseURLEmpty() {
        let manager = LocalAgentAttachManager()
        manager.baseURLInput = ""
        XCTAssertFalse(manager.connectButtonEnabled)
    }

    func testConnectButtonEnabledWithValidURL() {
        let manager = LocalAgentAttachManager()
        manager.baseURLInput = "http://127.0.0.1:8787"
        XCTAssertTrue(manager.connectButtonEnabled)
    }

    func testAdoptLocatorOverridesURLAndTokenAndFocusesSession() {
        let manager = LocalAgentAttachManager()
        manager.baseURLInput = "http://example.invalid"
        manager.tokenInput = ""
        let locator = LocalAgentSessionLocator(
            sessionID: "sess-1",
            serverURL: URL(string: "http://127.0.0.1:9999"),
            apiKey: "abc"
        )

        manager.adoptLocator(locator)

        XCTAssertEqual(manager.baseURLInput, "http://127.0.0.1:9999")
        XCTAssertEqual(manager.tokenInput, "abc")
        XCTAssertEqual(manager.focusedSessionID, "sess-1")
    }

    func testConnectingNeverDeletesOrReplacesASavedTokenByItself() async {
        let store = TokenStore(saved: "fixture-old")
        let manager = LocalAgentAttachManager(credentials: store, environment: [:])
        await manager.loadSavedToken()
        XCTAssertEqual(manager.tokenInput, "fixture-old")

        manager.tokenInput = ""
        await manager.saveTypedToken()
        XCTAssertEqual(store.saved, "fixture-old", "An empty field is not a request to delete.")

        manager.tokenInput = "fixture-new"
        await manager.saveTypedToken()
        XCTAssertEqual(store.saved, "fixture-old", "Asked first.")
        await manager.keyGuard.question?.replace()
        manager.keyGuard.question = nil
        XCTAssertEqual(store.saved, "fixture-new")

        manager.adoptLocator(LocalAgentSessionLocator(sessionID: "s", serverURL: nil, apiKey: "fixture-link"))
        await manager.saveTypedToken()
        XCTAssertNil(manager.keyGuard.question, "Nobody typed a link's token.")
        XCTAssertEqual(store.saved, "fixture-new")

        manager.tokenInput = "fixture-new"
        await manager.removeSavedToken()
        XCTAssertNil(store.saved)
        XCTAssertEqual(manager.tokenInput, "")
    }

    func testATokenFromTheEnvironmentIsUsedButNeverStored() async throws {
        let store = TokenStore(saved: "fixture-old")
        let manager = LocalAgentAttachManager(
            credentials: store, environment: [LocalAgentServerSettings.environmentTokenKey: "fixture-environment"]
        )
        await manager.loadSavedToken()
        XCTAssertEqual(manager.tokenInput, "")
        XCTAssertEqual(manager.tokenSource, .environment)
        await manager.saveTypedToken()
        XCTAssertEqual(store.saved, "fixture-old")

        manager.baseURLInput = "http://127.0.0.1:8787"
        let posted = expectation(forNotification: .attachLocalAgentSessionToConversation, object: nil) {
            LocalAgentConversationAttachRequest(notification: $0)?.apiKey == "fixture-environment"
        }
        manager.attachToConversation(session: LocalAgentSession(id: "s", raw: .object(["id": .string("s")])))
        await fulfillment(of: [posted], timeout: 1)
    }

    func testAKeyStoreThatDoesNotAnswerLeavesTheTokenAlone() async {
        let store = TokenStore(saved: "fixture-old", answers: false)
        let manager = LocalAgentAttachManager(credentials: store, environment: [:])
        await manager.loadSavedToken()
        XCTAssertEqual(manager.tokenSource, .unknown)
        manager.tokenInput = "fixture-new"
        await manager.saveTypedToken()
        XCTAssertEqual(store.saved, "fixture-old")
        XCTAssertNil(manager.keyGuard.question)
        XCTAssertFalse(manager.canRemoveSavedToken)
    }

    func testDisconnectClearsObservedState() {
        let manager = LocalAgentAttachManager()
        manager.focusedSessionID = "sess-2"

        manager.disconnect()

        XCTAssertEqual(manager.state, .idle)
        XCTAssertTrue(manager.sessions.isEmpty)
        XCTAssertTrue(manager.events.isEmpty)
        XCTAssertTrue(manager.permissionRequests.isEmpty)
        XCTAssertNil(manager.focusedSessionID)
    }

    func testAttachToConversationPostsSessionRequest() throws {
        let manager = LocalAgentAttachManager()
        manager.baseURLInput = "http://127.0.0.1:8787"
        manager.tokenInput = "secret"
        let expectation = expectation(description: "attach notification")
        let captured = MutexBox<LocalAgentConversationAttachRequest?>(initialState: nil)
        let token = NotificationCenter.default.addObserver(
            forName: .attachLocalAgentSessionToConversation,
            object: nil,
            queue: nil
        ) { notification in
            captured.withLock { $0 = LocalAgentConversationAttachRequest(notification: notification) }
            expectation.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }

        manager.attachToConversation(session: LocalAgentSession(
            id: "sess-1",
            raw: .object(["id": .string("sess-1")])
        ))

        wait(for: [expectation], timeout: 1)
        let request = try XCTUnwrap(captured.withLock { $0 })
        XCTAssertEqual(request.sessionID, "sess-1")
        XCTAssertEqual(request.baseURL.absoluteString, "http://127.0.0.1:8787")
        XCTAssertEqual(request.apiKey, "secret")
        XCTAssertEqual(manager.focusedSessionID, "sess-1")
    }
}

@MainActor
private final class TokenStore: BurinCredentialProviding {
    private(set) var saved: String?
    private let answers: Bool

    init(saved: String?, answers: Bool = true) {
        self.saved = saved
        self.answers = answers
    }

    func listAccounts() async -> [String] { [] }
    func get(_ account: String) async -> String? { answers ? saved : nil }
    func set(_ account: String, value: String) async { saved = value }
    func setAndVerify(_ account: String, value: String) async -> Bool { saved = value; return true }
    func delete(_ account: String) async { saved = nil }
    func didLastReadTimeOut(for account: String) -> Bool { !answers }
}
