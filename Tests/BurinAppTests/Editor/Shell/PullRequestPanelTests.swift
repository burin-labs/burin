import AcceptanceSupport
import BurinCore
import Combine
import XCTest
@testable import BurinApp

@MainActor
final class PullRequestPanelTests: XCTestCase {
    private var windows: [MountedEditorWindow] = []

    override func tearDown() async throws {
        windows.reversed().forEach { $0.close() }
        windows = []
    }

    /// Both windows show a pull request 7, each of its own project.
    func testReviewWithAIAsksTheChatOfItsOwnWindow() throws {
        AccessibilityProbe.enable(for: self)
        var asked: [[String]] = [[], []]
        for (index, repository) in ["example/first", "example/second"].enumerated() {
            let service = GitHubService(session: .stubbed, token: Just("not-a-token").eraseToAnyPublisher())
            let window = try MountedEditorWindow(files: ["main.go": "package main\n"], services: EditorServices(
                gitHubService: service, sessionReadiness: BurinSessionReadiness(readiness: SessionReadiness(checks: []))
            ))
            windows.append(window)
            let conversation = window.services.conversation
            TestWait.until("the project") { conversation.projectRoot == window.directory.path && conversation.openingWorkspace == nil }
            conversation.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
            // Takes the message in place of an agent.
            conversation.pendingChatDebugLaunch = { asked[index].append($0) }
            press(L10n.LLMPanel.pullRequests, in: window)
            service.open(try pullRequest(of: repository))
        }

        let button = { self.buttons("Review with AI", in: self.windows[0]).first }
        windows[0].services.conversation.isProcessing = true
        TestWait.until("the button off while the chat works") { button()?.isAccessibilityEnabled() == false }
        windows[0].services.conversation.isProcessing = false
        TestWait.until("the button on again") { button()?.isAccessibilityEnabled() == true }
        press("Review with AI", in: windows[0])
        TestWait.until("the question in the chat") { asked != [[], []] }
        windows[1].settle(0.5)
        XCTAssertEqual(asked.map(\.count), [1, 0])
        XCTAssertTrue(asked[0].first?.contains("gh pr diff 7 --repo example/first") == true, "\(asked)")
        TestWait.until("the chat in place of the pull request") { self.buttons("Review with AI", in: self.windows[0]).isEmpty }
        XCTAssertFalse(buttons("Review with AI", in: windows[1]).isEmpty)
    }

    func testReviewWithAISaysWhyItCannotStart() throws {
        let conversation = ConversationManager()
        conversation.provider = nil
        XCTAssertEqual(conversation.reviewWithAIObstacle(.ready), L10n.PullRequests.chooseModel)
        conversation.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        XCTAssertNil(conversation.reviewWithAIObstacle(.ready))
        let blocked = ReadinessReport(findings: [
            ReadinessFinding(check: .modelAccess, outcome: .blocked(ReadinessConcern(cause: .modelSupplyUnavailable, summary: "No model", remedy: "Connect one")))
        ])
        XCTAssertEqual(conversation.reviewWithAIObstacle(blocked), blocked.blockingMessage)
        XCTAssertNotNil(blocked.blockingMessage)

        conversation.isProcessing = true
        XCTAssertEqual(conversation.reviewWithAIObstacle(.ready), L10n.PullRequests.chatIsBusy)
        XCTAssertFalse(conversation.startReviewWithAITurn(of: try pullRequest(of: "example/first")))
    }

    private func press(_ label: String, in window: MountedEditorWindow) {
        TestWait.until(label) { !self.buttons(label, in: window).isEmpty }
        _ = buttons(label, in: window).first?.accessibilityPerformPress()
    }

    private func buttons(_ label: String, in window: MountedEditorWindow) -> [NSAccessibilityProtocol] {
        window.hosting.layoutSubtreeIfNeeded()
        return AccessibilityProbe.elements(label, in: window.hosting)
    }

    private func pullRequest(of repository: String) throws -> GitHubPR {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(GitHubPR.self, from: Data("""
        {"id": 1, "number": 7, "title": "A change", "state": "open", "user": {"id": 1, "login": "someone", "avatar_url": ""},
         "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z",
         "head": {"ref": "change", "sha": "abc"}, "base": {"ref": "main", "sha": "def", "repo": {"full_name": "\(repository)"}}}
        """.utf8))
    }
}

private extension URLSession {
    /// Fails every request, and none leaves this Mac.
    static var stubbed: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Refusal.self]
        return URLSession(configuration: configuration)
    }

    private final class Refusal: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
        override func stopLoading() {}
    }
}
