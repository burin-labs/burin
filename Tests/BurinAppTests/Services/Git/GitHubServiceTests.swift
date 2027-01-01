import XCTest
@testable import BurinApp

@MainActor
final class GitHubServiceTests: XCTestCase {
    private var folder: URL!
    private var service: GitHubService!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("GitHub-\(UUID().uuidString)")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeGitHub.self]
        service = GitHubService(session: URLSession(configuration: configuration))
        FakeGitHub.requests = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Otherwise its panel lists the other project's pull requests.
    func testAProjectWithoutARemoteForgetsTheOneBefore() async throws {
        await service.detectRepo(projectRoot: try project("first", remote: "example/first"))
        XCTAssertEqual(service.repositoryFullName, "example/first")
        await service.detectRepo(projectRoot: try project("second", remote: nil))
        XCTAssertNil(service.repositoryFullName)
    }

    func testAListForTheProjectLeftStaysOutOfTheNext() async throws {
        let (first, second) = (try project("first", remote: "example/first"), try project("second", remote: "example/second"))
        for status in [200, 500] {
            await service.detectRepo(projectRoot: first)
            let listing = Task { await service.fetchPRs() }
            let late = try await nextRequest()
            XCTAssertEqual(late.request.url?.path, "/repos/example/first/pulls")
            await service.detectRepo(projectRoot: second)
            XCTAssertFalse(service.isLoading)

            late.answer(status, list("example/first"))
            await listing.value
            XCTAssertEqual(service.pullRequests.map(\.repository), [])
            XCTAssertNil(service.error)
        }
        let listing = Task { await service.fetchPRs() }
        try await nextRequest().answer(200, list("example/second"))
        await listing.value
        XCTAssertEqual(service.pullRequests.map(\.repository), ["example/second"])
    }

    /// Both projects have a pull request 7. The one on screen gets the review.
    func testAReviewGoesToItsOwnRepository() async throws {
        await service.detectRepo(projectRoot: try project("first", remote: "example/first"))
        let listing = Task { await service.fetchPRs() }
        try await nextRequest().answer(200, list("example/first"))
        await listing.value
        let pullRequest = try XCTUnwrap(service.pullRequests.first)

        await service.detectRepo(projectRoot: try project("second", remote: "example/second"))
        let review = Task { await service.submitReview(pullRequest, body: "Good", event: .approve, comments: []) }
        let sent = try await nextRequest()
        XCTAssertEqual(sent.request.url?.path, "/repos/example/first/pulls/7/reviews")
        sent.answer(200, "{}")
        let isSent = await review.value
        XCTAssertTrue(isSent)
    }

    private func nextRequest() async throws -> FakeGitHub {
        for _ in 0..<3000 {
            if let request = FakeGitHub.takeRequest() { return request }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw URLError(.timedOut)
    }

    private func list(_ repository: String) -> String {
        """
        [{"id": 1, "number": 7, "title": "A change", "state": "open", "user": {"id": 1, "login": "someone", "avatar_url": ""},
          "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z",
          "head": {"ref": "change", "sha": "abc"}, "base": {"ref": "main", "sha": "def", "repo": {"full_name": "\(repository)"}}}]
        """
    }

    private func project(_ name: String, remote: String?) throws -> String {
        let root = folder.appendingPathComponent(name)
        let git = root.appendingPathComponent(".git")
        for name in ["objects", "refs"] {
            try FileManager.default.createDirectory(at: git.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try "ref: refs/heads/main\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let config = remote.map { "[remote \"origin\"]\n\turl = https://github.com/\($0).git\n" } ?? ""
        try ("[core]\n\trepositoryformatversion = 0\n" + config)
            .write(to: git.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        return root.path
    }
}

/// Holds each request until the test answers it. Nothing leaves this Mac.
private final class FakeGitHub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var waiting: [FakeGitHub] = []

    static var requests: [FakeGitHub] {
        get { lock.withLock { waiting } }
        set { lock.withLock { waiting = newValue } }
    }

    static func takeRequest() -> FakeGitHub? {
        lock.withLock { waiting.isEmpty ? nil : waiting.removeFirst() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.lock.withLock { Self.waiting.append(self) } }
    override func stopLoading() {}

    func answer(_ status: Int, _ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
