//
//  GitHubService.swift
//  burin
//
//  GitHub API service for pull request review integration.
//

import BurinCore
import Combine
import Foundation

// MARK: - GitHub service

/// One window's pull requests: those of the project open in it.
@MainActor
final class GitHubService: ObservableObject {
    @Published var pullRequests: [GitHubPR] = []
    @Published var isLoading = false
    @Published var error: String?
    @Published private(set) var isAuthenticated = false
    /// The pull request on screen, with the review being written for it.
    @Published private(set) var review: PullRequestReview?
    @Published private(set) var projectRoot: String?

    private var token: String = ""
    /// `owner/name` of the open project.
    @Published private(set) var repositoryFullName: String?
    /// The reviews begun and not sent, by repository and number. Leaving a pull
    /// request or its project keeps them.
    private var drafts: [String: PullRequestReview] = [:]
    /// The list asked for last. An answer to any other comes too late.
    private var listing: UUID?
    private let session: URLSession
    private var tokenChanges: AnyCancellable?

    /// GitHub lists no more files than this.
    private static let mostFiles = 3000

    private let baseURL = "https://api.github.com"

    private lazy var decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init(session: URLSession = .shared, token: AnyPublisher<String, Never> = SecretsManager.shared.$githubToken.eraseToAnyPublisher()) {
        self.session = session
        tokenChanges = token.sink { [weak self] token in
            self?.token = token
            self?.isAuthenticated = !token.isEmpty
        }
    }

    // MARK: - The project and its pull requests

    /// Does nothing once another project is open.
    func leave(_ project: String?) {
        guard projectRoot == project else { return }
        (projectRoot, repositoryFullName, review) = (nil, nil, nil)
        pullRequests = []
        (listing, isLoading, error) = (nil, false, nil)
    }

    /// Brings back the review begun for it earlier, if there is one.
    func open(_ pullRequest: GitHubPR?) {
        drafts = drafts.filter { $0.value.hasText }
        review = pullRequest.map { pullRequest in
            let name = "\(pullRequest.repository)#\(pullRequest.number)"
            let opened = drafts[name] ?? PullRequestReview(pullRequest)
            opened.files = nil
            drafts[name] = opened
            return opened
        }
    }

    func detectRepo(projectRoot: String) async {
        if self.projectRoot != projectRoot { leave(self.projectRoot) }
        self.projectRoot = projectRoot
        let before = repositoryFullName
        repositoryFullName = nil
        let address = await runGit(["remote", "get-url", "origin"], at: projectRoot)
        guard self.projectRoot == projectRoot else { return }
        repositoryFullName = GitHubRemote.repository(ofAddress: address)
        if repositoryFullName != before { (pullRequests, listing, isLoading) = ([], nil, false) }
    }

    // MARK: - Pull requests

    func fetchPRs(state: PRState = .open, author: String? = nil, label: String? = nil) async {
        guard let repository = repositoryFullName else {
            error = "No GitHub repository detected"
            return
        }

        let mine = UUID()
        listing = mine
        isLoading = true
        error = nil

        var queryItems = [
            URLQueryItem(name: "state", value: state.rawValue),
            URLQueryItem(name: "per_page", value: "30"),
            URLQueryItem(name: "sort", value: "updated"),
            URLQueryItem(name: "direction", value: "desc")
        ]

        if let label {
            queryItems.append(URLQueryItem(name: "labels", value: label))
        }

        let path = "/repos/\(repository)/pulls"
        do {
            let data = try await request(path: path, queryItems: queryItems)
            var prs = try decoder.decode([GitHubPR].self, from: data)

            // Filter by author client-side (GitHub API doesn't support author filter on list)
            if let author, !author.isEmpty {
                prs = prs.filter { $0.user.login.lowercased() == author.lowercased() }
            }

            guard listing == mine else { return }
            pullRequests = prs
        } catch {
            guard listing == mine else { return }
            if !Task.isCancelled { self.error = error.localizedDescription }
        }

        isLoading = false
    }

    /// Gets the newest version of the pull request and all its files for `review`.
    func load(_ review: PullRequestReview) async {
        let mine = UUID()
        (review.loading, review.loadingError) = (mine, nil)
        let pr = review.pullRequest
        let path = "/repos/\(pr.repository)/pulls/\(pr.number)"
        do {
            var newest: GitHubPR = try await get(path: path)
            while true {
                guard let count = newest.changedFiles else { throw GitHubError.invalidResponse }
                var files: [GitHubPRFile] = []
                var page = 1
                while true {
                    let more: [GitHubPRFile] = try await get(path: path + "/files", queryItems: [
                        URLQueryItem(name: "per_page", value: "100"), URLQueryItem(name: "page", value: String(page))
                    ])
                    files += more
                    page += 1
                    if more.isEmpty || files.count >= min(count, Self.mostFiles) { break }
                }
                // GitHub doesn't say which commit the files are of.
                let asked = newest
                newest = try await get(path: path)
                guard review.loading == mine else { return }
                guard newest.headSha == asked.headSha else { continue }
                (review.pullRequest, review.files) = (newest, files)
                break
            }
        } catch {
            guard review.loading == mine else { return }
            if !Task.isCancelled { review.loadingError = error.localizedDescription }
        }
        review.loading = nil
    }

    func fetchPRReviews(of pr: GitHubPR) async -> [GitHubReview] {
        await fetch(path: "/repos/\(pr.repository)/pulls/\(pr.number)/reviews") ?? []
    }

    func fetchPRComments(of pr: GitHubPR) async -> [GitHubReviewComment] {
        let queryItems = [URLQueryItem(name: "per_page", value: "100")]
        return await fetch(path: "/repos/\(pr.repository)/pulls/\(pr.number)/comments", queryItems: queryItems) ?? []
    }

    func fetchPRChecks(of pr: GitHubPR) async -> [GitHubCheckRun] {
        let response: GitHubCheckRunsResponse? = await fetch(path: "/repos/\(pr.repository)/commits/\(pr.headSha)/check-runs")
        return response?.checkRuns ?? []
    }

    private func fetch<T: Decodable>(path: String, queryItems: [URLQueryItem] = []) async -> T? {
        let asked = projectRoot
        do {
            return try await get(path: path, queryItems: queryItems)
        } catch {
            // A project that was left since shows its errors to nobody.
            if asked == projectRoot, !Task.isCancelled { self.error = error.localizedDescription }
            return nil
        }
    }

    private func get<T: Decodable>(path: String, queryItems: [URLQueryItem] = []) async throws -> T {
        try decoder.decode(T.self, from: await request(path: path, queryItems: queryItems))
    }

    // MARK: - Review actions

    /// Empties the review once GitHub has it.
    func submit(_ review: PullRequestReview, as event: ReviewEvent) async -> Bool {
        guard review.canSubmit(event) else { return false }
        let payload: [String: Any] = [
            // Otherwise GitHub takes the newest commit, which nobody may have read.
            "commit_id": review.pullRequest.headSha,
            "body": review.body,
            "event": event.rawValue,
            "comments": review.comments.map { comment in
                ["path": comment.path, "line": comment.line, "body": comment.body, "side": comment.side] as [String: Any]
            }
        ]
        guard await send(payload, to: "reviews", for: review) else { return false }
        (review.body, review.comments) = ("", [])
        return true
    }

    /// Sends the reply written in `review` to one of its pull request's comments.
    func reply(to commentId: Int, in review: PullRequestReview) async -> Bool {
        guard !review.isSending, let body = review.replies[commentId], !body.isEmpty,
              await send(["body": body], to: "comments/\(commentId)/replies", for: review) else { return false }
        review.replies[commentId] = nil
        if review.replyingTo == commentId { review.replyingTo = nil }
        return true
    }

    private func send(_ payload: [String: Any], to place: String, for review: PullRequestReview) async -> Bool {
        (review.isSending, review.sendingError) = (true, nil)
        defer { review.isSending = false }
        let pr = review.pullRequest
        do {
            _ = try await request(path: "/repos/\(pr.repository)/pulls/\(pr.number)/\(place)", method: "POST", body: payload)
            return true
        } catch {
            review.sendingError = error.localizedDescription
            return false
        }
    }

    // MARK: - Networking

    private func request(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        body: [String: Any]? = nil
    ) async throws -> Data {
        var components = URLComponents(string: baseURL + path)
        if !queryItems.isEmpty {
            components?.queryItems = queryItems
        }

        guard let url = components?.url else {
            throw GitHubError.invalidURL
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        if let body {
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: urlRequest)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw GitHubError.apiError(statusCode: httpResponse.statusCode, message: message)
        }

        return data
    }

    // MARK: - Git helper

    private func runGit(_ arguments: [String], at workingDirectory: String) async -> String {
        guard await Task.detached(priority: .userInitiated, operation: { ProjectGit.isAvailable }).value else { return "" }
        let result = await GitService.runGit(arguments, at: workingDirectory)
        return result.stdout
    }
}

/// A review being written. It can't be sent to any pull request but its own.
@MainActor
final class PullRequestReview: ObservableObject {
    /// The version its files are of, once they are here.
    @Published fileprivate(set) var pullRequest: GitHubPR
    @Published fileprivate(set) var files: [GitHubPRFile]?
    @Published fileprivate(set) var loading: UUID?
    @Published fileprivate(set) var loadingError: String?

    @Published var body = ""
    @Published var comments: [DraftReviewComment] = []
    /// The line comment being written, not yet one of `comments`.
    @Published var unfinishedComment: DraftReviewComment?
    /// By the comment they answer.
    @Published var replies: [Int: String] = [:]
    @Published var replyingTo: Int?
    /// What is being sent must not change, nor go out twice.
    @Published fileprivate(set) var isSending = false
    @Published fileprivate(set) var sendingError: String?

    /// How many changed files GitHub didn't list.
    var missingFiles: Int { files.map { max(0, (pullRequest.changedFiles ?? 0) - $0.count) } ?? 0 }
    var canSubmit: Bool { files != nil && !isSending }
    /// Approving takes every file on screen.
    func canSubmit(_ event: ReviewEvent) -> Bool { canSubmit && (event != .approve || missingFiles == 0) }
    var hasText: Bool {
        !body.isEmpty || !comments.isEmpty || unfinishedComment?.body.isEmpty == false || replies.contains { !$0.value.isEmpty }
    }
    /// Somebody pushed since they were written.
    var commentsMayHaveMoved: Bool { comments.contains { $0.commit != pullRequest.headSha } }

    init(_ pullRequest: GitHubPR) { self.pullRequest = pullRequest }
}

// MARK: - Errors

enum GitHubError: LocalizedError {
    case invalidURL
    case invalidResponse
    case apiError(statusCode: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "Invalid GitHub API URL")
        case .invalidResponse:
            return String(localized: "Invalid response from GitHub")
        case .apiError(let statusCode, let message):
            return String(localized: "GitHub API error (\(statusCode)): \(message)")
        }
    }
}
