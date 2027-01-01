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

    /// The same folder can get another remote, or lose it.
    func testAProjectsRemoteIsReadAgain() async throws {
        let root = try project("first", remote: "example/first")
        await service.detectRepo(projectRoot: root)
        let listing = Task { await service.fetchPRs() }
        try await nextRequest().answer(200, list("example/first"))
        await listing.value

        try writeRemote("https://github.com/example/moved", in: root)
        await service.detectRepo(projectRoot: root)
        XCTAssertEqual(service.repositoryFullName, "example/moved")
        XCTAssertEqual(service.pullRequests.count, 0)
        try writeRemote(nil, in: root)
        await service.detectRepo(projectRoot: root)
        XCTAssertNil(service.repositoryFullName)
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

        for event in [ReviewEvent.comment, .approve, .requestChanges] {
            review.body = "Good"
            review.comments = [comment(on: "abc")]
            let sending = Task { await first.submit(review, as: event) }
            let sent = try await expectWrite("https://api.github.com/repos/example/first/pulls/7/reviews")
            XCTAssertEqual(sent["event"] as? String, event.rawValue)
            XCTAssertEqual(sent["body"] as? String, "Good")
            XCTAssertEqual(sent["commit_id"] as? String, "abc")
            XCTAssertEqual((sent["comments"] as? [[String: Any]])?.first?["line"] as? Int, 3)
            let isSent = await sending.value
            XCTAssertTrue(isSent)
            XCTAssertFalse(review.hasText)
        }

        review.replies = [42: "Because"]
        let replying = Task { await first.reply(to: 42, in: review) }
        let sent = try await expectWrite("https://api.github.com/repos/example/first/pulls/7/comments/42/replies")
        XCTAssertEqual(sent["body"] as? String, "Because")
        let isSent = await replying.value
        XCTAssertTrue(isSent)
        XCTAssertFalse(review.hasText)
    }

    /// Even when the same window has gone on to another project meanwhile.
    func testAReviewStillGoesToItsOwnRepositoryAfterTheProjectIsLeft() async throws {
        try await openPullRequest(in: service, of: "first")
        let review = try XCTUnwrap(service.review)
        review.body = "Good"
        try await openPullRequest(in: service, of: "second")
        let sending = Task { await service.submit(review, as: .approve) }
        _ = try await expectWrite("https://api.github.com/repos/example/first/pulls/7/reviews")
        _ = await sending.value
    }

    /// Approving the newest commit would approve what nobody here has read.
    func testAReviewIsOfTheCommitOnScreen() async throws {
        // Somebody pushes between the list and the files, and again while the files load.
        try await openPullRequest(in: service, of: "first", heads: ["two", "three", "three"])
        let review = try XCTUnwrap(service.review)
        XCTAssertEqual(review.pullRequest.headSha, "three")
        XCTAssertEqual(review.files?.map(\.filename), ["three.go"])

        let checking = Task { await service.fetchPRChecks(of: review.pullRequest) }
        let checks = try await nextRequest()
        XCTAssertEqual(checks.request.url?.path, "/repos/example/first/commits/three/check-runs")
        checks.answer(200, #"{"total_count": 0, "check_runs": []}"#)
        _ = await checking.value

        let sending = Task { await service.submit(review, as: .approve) }
        let sent = try await expectWrite("https://api.github.com/repos/example/first/pulls/7/reviews")
        XCTAssertEqual(sent["commit_id"] as? String, "three")
        _ = await sending.value
    }

    func testNothingIsSentBeforeTheFilesAreOnScreen() async throws {
        try await openPullRequest(in: service, of: "first")
        let pullRequest = try XCTUnwrap(service.pullRequests.last)
        service.open(pullRequest)
        let review = try XCTUnwrap(service.review)
        let loading = Task { await service.load(review) }
        try await nextRequest().answer(500, "")
        await loading.value
        XCTAssertNotNil(review.loadingError)
        XCTAssertFalse(review.canSubmit)
        let isSent = await service.submit(review, as: .approve)
        XCTAssertFalse(isSent)
        XCTAssertEqual(FakeGitHub.requests.count, 0)
    }

    func testEveryPageOfFilesIsLoadedBeforeApproving() async throws {
        try await openPullRequest(in: service, of: "first")
        let review = try XCTUnwrap(service.review)
        let loading = Task { await service.load(review) }
        try await nextRequest().answer(200, pullRequest(7, "example/first", head: "abc", files: 150))
        for (page, count) in [("1", 100), ("2", 50)] {
            let request = try await nextRequest()
            XCTAssertEqual(request.request.url?.query, "per_page=100&page=\(page)")
            request.answer(200, files(count, "page\(page)"))
        }
        try await nextRequest().answer(200, pullRequest(7, "example/first", head: "abc", files: 150))
        await loading.value
        XCTAssertEqual(review.files?.count, 150)
        XCTAssertEqual(review.missingFiles, 0)
        XCTAssertTrue(review.canSubmit(.approve))
    }

    /// GitHub lists 3000 files at most.
    func testAPullRequestWithMissingFilesCanOnlyBeCommentedOn() async throws {
        try await openPullRequest(in: service, of: "first")
        let review = try XCTUnwrap(service.review)
        let loading = Task { await service.load(review) }
        try await nextRequest().answer(200, pullRequest(7, "example/first", head: "abc", files: 3012))
        for page in 1...30 { try await nextRequest().answer(200, files(100, "page\(page)")) }
        let detail = try await nextRequest()
        XCTAssertEqual(detail.request.url?.path, "/repos/example/first/pulls/7")
        detail.answer(200, pullRequest(7, "example/first", head: "abc", files: 3012))
        await loading.value
        XCTAssertEqual(review.missingFiles, 12)

        let isApproved = await service.submit(review, as: .approve)
        XCTAssertFalse(isApproved)
        XCTAssertEqual(FakeGitHub.requests.count, 0)
        for event in [ReviewEvent.comment, .requestChanges] {
            let sending = Task { await service.submit(review, as: event) }
            let sent = try await expectWrite("https://api.github.com/repos/example/first/pulls/7/reviews")
            XCTAssertEqual(sent["event"] as? String, event.rawValue)
            let isSent = await sending.value
            XCTAssertTrue(isSent)
        }
    }

    func testADraftWaitsForItsPullRequest() async throws {
        try await openPullRequest(in: service, of: "first")
        let pullRequests = service.pullRequests
        let review = try XCTUnwrap(service.review)
        review.body = "Half a review"
        review.comments = [comment(on: "abc")]
        review.replies = [42: "Half a reply"]
        review.unfinishedComment = DraftReviewComment(path: "main.go", line: 5, body: "Half a comm", side: "RIGHT", commit: "abc")

        service.open(pullRequests[1])
        XCTAssertEqual(service.review?.pullRequest.number, 8)
        XCTAssertEqual(service.review?.hasText, false)
        service.open(nil)
        // The other project has a pull request 7 too.
        try await openPullRequest(in: service, of: "second")
        XCTAssertEqual(service.review?.hasText, false)

        try await openPullRequest(in: service, of: "first", heads: ["abc", "abc"])
        let back = try XCTUnwrap(service.review)
        XCTAssertEqual(back.body, "Half a review")
        XCTAssertEqual(back.comments.map(\.body), ["Why?"])
        XCTAssertEqual(back.replies, [42: "Half a reply"])
        XCTAssertEqual(back.unfinishedComment?.body, "Half a comm")
        XCTAssertFalse(back.commentsMayHaveMoved)

        service.open(nil)
        try await openPullRequest(in: service, of: "first", heads: ["newer", "newer"])
        XCTAssertEqual(service.review?.body, "Half a review")
        XCTAssertEqual(service.review?.pullRequest.headSha, "newer")
        XCTAssertEqual(service.review?.commentsMayHaveMoved, true)
    }

    func testWhatIsBeingSentGoesOnce() async throws {
        try await openPullRequest(in: service, of: "first")
        let review = try XCTUnwrap(service.review)
        (review.body, review.replies) = ("Good", [42: "Because"])
        for send in [{ await self.service.submit(review, as: .approve) }, { await self.service.reply(to: 42, in: review) }] {
            let sending = Task { await send() }
            let sent = try await nextRequest()
            XCTAssertTrue(review.isSending)
            XCTAssertFalse(review.canSubmit)
            let reviewAgain = await service.submit(review, as: .approve)
            let replyAgain = await service.reply(to: 42, in: review)
            XCTAssertFalse(reviewAgain || replyAgain)
            XCTAssertEqual(FakeGitHub.requests.count, 0)

            sent.answer(500, "")
            let isSent = await sending.value
            XCTAssertFalse(isSent)
            XCTAssertNotNil(review.sendingError)
            XCTAssertTrue(review.canSubmit)
        }
        XCTAssertEqual(review.body, "Good")
        XCTAssertEqual(review.replies, [42: "Because"])
    }

    private func comment(on commit: String) -> DraftReviewComment {
        DraftReviewComment(path: "main.go", line: 3, body: "Why?", side: "RIGHT", commit: commit)
    }

    /// Opens pull request 7. `heads` are its newest commits each time GitHub is asked.
    private func openPullRequest(in service: GitHubService, of name: String, heads: [String] = ["abc", "abc"]) async throws {
        await service.detectRepo(projectRoot: try project(name, remote: "example/\(name)"))
        let listing = Task { await service.fetchPRs() }
        try await nextRequest().answer(200, list("example/\(name)"))
        await listing.value
        service.open(try XCTUnwrap(service.pullRequests.first))
        let review = try XCTUnwrap(service.review)
        XCTAssertFalse(review.canSubmit)
        let loading = Task { await service.load(review) }
        for (index, head) in heads.enumerated() {
            if index > 0 {
                let files = try await nextRequest()
                XCTAssertEqual(files.request.url?.path, "/repos/example/\(name)/pulls/7/files")
                files.answer(200, #"[{"sha": "1", "filename": "\#(head).go", "status": "modified", "additions": 1, "deletions": 0}]"#)
            }
            let detail = try await nextRequest()
            XCTAssertEqual(detail.request.url?.path, "/repos/example/\(name)/pulls/7")
            detail.answer(200, pullRequest(7, "example/\(name)", head: head))
        }
        await loading.value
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
        "[" + [7, 8].map { pullRequest($0, repository, head: "abc") }.joined(separator: ",") + "]"
    }

    private func files(_ count: Int, _ name: String) -> String {
        "[" + (1...count).map {
            #"{"sha": "1", "filename": "\#(name)-\#($0).go", "status": "modified", "additions": 1, "deletions": 0}"#
        }.joined(separator: ",") + "]"
    }

    private func pullRequest(_ number: Int, _ repository: String, head: String, files: Int = 1) -> String {
        """
        {"id": \(number), "number": \(number), "changed_files": \(files), "title": "A change", "state": "open", "user": {"id": 1, "login": "someone", "avatar_url": ""},
         "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z",
         "head": {"ref": "change", "sha": "\(head)"}, "base": {"ref": "main", "sha": "def", "repo": {"full_name": "\(repository)"}}}
        """
    }

    private func project(_ name: String, remote: String?) throws -> String {
        let root = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: root.path) { return root.path }
        let git = root.appendingPathComponent(".git")
        for name in ["objects", "refs"] {
            try FileManager.default.createDirectory(at: git.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try "ref: refs/heads/main\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        try writeRemote(remote.map { "https://github.com/\($0).git" }, in: root.path)
        return root.path
    }

    private func writeRemote(_ address: String?, in root: String) throws {
        let remote = address.map { "[remote \"origin\"]\n\turl = \($0)\n" } ?? ""
        try ("[core]\n\trepositoryformatversion = 0\n" + remote)
            .write(toFile: root + "/.git/config", atomically: true, encoding: .utf8)
    }
}

/// Holds each request until the test answers it. Nothing leaves this Mac.
private final class FakeGitHub: URLProtocol {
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
