import Combine
import XCTest
@testable import BurinApp

@MainActor
final class GitHubServiceTests: XCTestCase {
    private var folder: URL!
    private var service: GitHubService!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("GitHub-\(UUID().uuidString)")
        service = makeService()
        FakeGitHub.requests = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeService() -> GitHubService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeGitHub.self]
        return GitHubService(session: URLSession(configuration: configuration), token: Just("not-a-token").eraseToAnyPublisher())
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
        XCTAssertEqual(service.pullRequests.map(\.repository), ["example/second", "example/second"])
    }

    /// Two windows, each with a project whose pull request 7 is open.
    func testWhatAWindowWritesGoesToItsOwnPullRequest() async throws {
        let windows = [EditorServices(gitHubService: service), EditorServices(gitHubService: makeService())]
        for (window, name) in zip(windows, ["first", "second"]) {
            try await openPullRequest(in: window.gitHubService, of: name)
        }
        let first = windows[0].gitHubService
        XCTAssertEqual(first.repositoryFullName, "example/first")
        let review = try XCTUnwrap(first.review)
        review.body = "Good"
        review.comments = [DraftReviewComment(path: "main.go", line: 3, body: "Why?", side: "RIGHT")]

        for event in [ReviewEvent.comment, .approve, .requestChanges] {
            review.body = "Good"
            let sending = Task { await first.submit(review, as: event) }
            let sent = try await expectWrite("https://api.github.com/repos/example/first/pulls/7/reviews")
            XCTAssertEqual(sent["event"] as? String, event.rawValue)
            XCTAssertEqual(sent["body"] as? String, "Good")
            let isSent = await sending.value
            XCTAssertTrue(isSent)
            XCTAssertEqual(review.body, "")
        }

        let replying = Task { await first.replyToComment(review.pullRequest, commentId: 42, body: "Because") }
        let sent = try await expectWrite("https://api.github.com/repos/example/first/pulls/7/comments/42/replies")
        XCTAssertEqual(sent["body"] as? String, "Because")
        let isSent = await replying.value
        XCTAssertTrue(isSent)
    }

    /// Even when the same window has gone on to another project meanwhile.
    func testAReviewStillGoesToItsOwnRepositoryAfterTheProjectIsLeft() async throws {
        try await openPullRequest(in: service, of: "first")
        let review = try XCTUnwrap(service.review)
        try await openPullRequest(in: service, of: "second")
        let sending = Task { await service.submit(review, as: .approve) }
        _ = try await expectWrite("https://api.github.com/repos/example/first/pulls/7/reviews")
        _ = await sending.value
    }

    func testAReviewStaysWithItsPullRequest() async throws {
        try await openPullRequest(in: service, of: "first")
        let pullRequests = service.pullRequests
        XCTAssertEqual(pullRequests.map(\.number), [7, 8])
        let review = try XCTUnwrap(service.review)
        review.body = "Half a review"
        review.comments = [DraftReviewComment(path: "main.go", line: 3, body: "Why?", side: "RIGHT")]

        service.open(pullRequests[1])
        XCTAssertEqual(service.review?.pullRequest.number, 8)
        XCTAssertEqual(service.review?.body, "")
        XCTAssertEqual(service.review?.comments.count, 0)
    }

    private func openPullRequest(in service: GitHubService, of name: String) async throws {
        await service.detectRepo(projectRoot: try project(name, remote: "example/\(name)"))
        let listing = Task { await service.fetchPRs() }
        try await nextRequest().answer(200, list("example/\(name)"))
        await listing.value
        service.open(try XCTUnwrap(service.pullRequests.first))
    }

    /// Answers the next request, which must be a write to `address`, and returns what it wrote.
    private func expectWrite(_ address: String, line: UInt = #line) async throws -> [String: Any] {
        let sent = try await nextRequest()
        XCTAssertEqual(sent.request.httpMethod, "POST", line: line)
        XCTAssertEqual(sent.request.url?.absoluteString, address, line: line)
        defer { sent.answer(200, "{}") }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any], line: line)
    }

    private func nextRequest() async throws -> FakeGitHub {
        for _ in 0..<3000 {
            if let request = FakeGitHub.takeRequest() { return request }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw URLError(.timedOut)
    }

    private func list(_ repository: String) -> String {
        "[" + [7, 8].map { number in
            """
            {"id": \(number), "number": \(number), "title": "A change", "state": "open", "user": {"id": 1, "login": "someone", "avatar_url": ""},
             "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z",
             "head": {"ref": "change", "sha": "abc"}, "base": {"ref": "main", "sha": "def", "repo": {"full_name": "\(repository)"}}}
            """
        }.joined(separator: ",") + "]"
    }

    private func project(_ name: String, remote: String?) throws -> String {
        let root = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: root.path) { return root.path }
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

    /// URLSession hands the body over as a stream.
    var body: Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
        return data
    }

    func answer(_ status: Int, _ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
