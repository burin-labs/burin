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
    /// The list asked for last. An answer to any other comes too late.
    private var listing: UUID?
    private let session: URLSession
    private var tokenChanges: AnyCancellable?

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

    /// Every pull request starts with an empty review.
    func open(_ pullRequest: GitHubPR?) { review = pullRequest.map(PullRequestReview.init) }

    func detectRepo(projectRoot: String) async {
        if self.projectRoot != projectRoot { leave(self.projectRoot) }
        self.projectRoot = projectRoot
        let output = await runGit(["remote", "get-url", "origin"], at: projectRoot)
        guard self.projectRoot == projectRoot else { return }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Parse SSH: git@github.com:owner/repo.git
        if trimmed.hasPrefix("git@github.com:") {
            let path = String(trimmed.dropFirst("git@github.com:".count))
            parseOwnerRepo(from: path)
            return
        }

        // Parse HTTPS: https://github.com/owner/repo.git
        if let url = URL(string: trimmed) {
            let components = url.pathComponents.filter { $0 != "/" }
            if components.count >= 2 {
                repositoryFullName = "\(components[0])/\(components[1].replacingOccurrences(of: ".git", with: ""))"
            }
            return
        }

        // Fallback: try splitting on github.com
        if trimmed.contains("github.com") {
            let parts = trimmed.components(separatedBy: "github.com")
            if let tail = parts.last {
                let cleaned = tail.trimmingCharacters(in: CharacterSet(charactersIn: "/:"))
                parseOwnerRepo(from: cleaned)
            }
        }
    }

    private func parseOwnerRepo(from path: String) {
        let cleaned = path.replacingOccurrences(of: ".git", with: "")
        let parts = cleaned.components(separatedBy: "/")
        if parts.count >= 2 {
            repositoryFullName = "\(parts[0])/\(parts[1])"
        }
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

    func fetchPRDetail(of pr: GitHubPR) async -> GitHubPR? {
        await fetch(path: "/repos/\(pr.repository)/pulls/\(pr.number)")
    }

    func fetchPRFiles(of pr: GitHubPR) async -> [GitHubPRFile] {
        let queryItems = [URLQueryItem(name: "per_page", value: "100")]
        return await fetch(path: "/repos/\(pr.repository)/pulls/\(pr.number)/files", queryItems: queryItems) ?? []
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
            let data = try await request(path: path, queryItems: queryItems)
            return try decoder.decode(T.self, from: data)
        } catch {
            report(error, from: asked)
            return nil
        }
    }

    // MARK: - Review actions

    /// Empties the review once GitHub has it.
    func submit(_ review: PullRequestReview, as event: ReviewEvent) async -> Bool {
        let pr = review.pullRequest
        let path = "/repos/\(pr.repository)/pulls/\(pr.number)/reviews"

        var payload: [String: Any] = [
            "body": review.body,
            "event": event.rawValue
        ]

        if !review.comments.isEmpty {
            payload["comments"] = review.comments.map { comment in
                [
                    "path": comment.path,
                    "line": comment.line,
                    "body": comment.body,
                    "side": comment.side
                ] as [String: Any]
            }
        }

        let asked = projectRoot
        do {
            _ = try await request(path: path, method: "POST", body: payload)
            (review.body, review.comments) = ("", [])
            return true
        } catch {
            report(error, from: asked)
            return false
        }
    }

    func replyToComment(_ pr: GitHubPR, commentId: Int, body: String) async -> Bool {
        let path = "/repos/\(pr.repository)/pulls/\(pr.number)/comments/\(commentId)/replies"
        let payload: [String: Any] = ["body": body]

        let asked = projectRoot
        do {
            _ = try await request(path: path, method: "POST", body: payload)
            return true
        } catch {
            report(error, from: asked)
            return false
        }
    }

    /// A project that was left since shows its errors to nobody.
    private func report(_ error: Error, from project: String?) {
        if project == projectRoot, !Task.isCancelled { self.error = error.localizedDescription }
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
    let pullRequest: GitHubPR
    @Published var body = ""
    @Published var comments: [DraftReviewComment] = []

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
