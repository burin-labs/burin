//
//  GitHubService.swift
//  burin
//
//  GitHub API service for pull request review integration.
//

import BurinCore
import Foundation

// MARK: - GitHub service

@MainActor
class GitHubService: ObservableObject {
    static let shared = GitHubService()

    @Published var pullRequests: [GitHubPR] = []
    @Published var isLoading = false
    @Published var error: String?
    @Published var isAuthenticated = false
    @Published private(set) var projectRoot: String?

    private var token: String = ""
    private var owner: String = ""
    private var repo: String = ""

    private let baseURL = "https://api.github.com"

    private lazy var decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // MARK: - Configuration

    func configure(token: String) {
        self.token = token
        isAuthenticated = !token.isEmpty
    }

    func detectRepo(projectRoot: String) async {
        if self.projectRoot != projectRoot {
            (owner, repo) = ("", "")
            pullRequests = []
        }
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
                owner = components[0]
                repo = components[1].replacingOccurrences(of: ".git", with: "")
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
            owner = parts[0]
            repo = parts[1]
        }
    }

    var hasRepo: Bool {
        !owner.isEmpty && !repo.isEmpty
    }

    var repositoryFullName: String? {
        guard hasRepo else { return nil }
        return "\(owner)/\(repo)"
    }

    // MARK: - Pull requests

    func fetchPRs(state: PRState = .open, author: String? = nil, label: String? = nil) async {
        guard hasRepo else {
            error = "No GitHub repository detected"
            return
        }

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

        let path = "/repos/\(owner)/\(repo)/pulls"
        do {
            let data = try await request(path: path, queryItems: queryItems)
            var prs = try decoder.decode([GitHubPR].self, from: data)

            // Filter by author client-side (GitHub API doesn't support author filter on list)
            if let author, !author.isEmpty {
                prs = prs.filter { $0.user.login.lowercased() == author.lowercased() }
            }

            pullRequests = prs
        } catch {
            self.error = error.localizedDescription
        }

        isLoading = false
    }

    func fetchPRDetail(number: Int) async -> GitHubPR? {
        await fetch(path: "/repos/\(owner)/\(repo)/pulls/\(number)")
    }

    func fetchPRFiles(number: Int) async -> [GitHubPRFile] {
        let queryItems = [URLQueryItem(name: "per_page", value: "100")]
        return await fetch(path: "/repos/\(owner)/\(repo)/pulls/\(number)/files", queryItems: queryItems) ?? []
    }

    func fetchPRReviews(number: Int) async -> [GitHubReview] {
        await fetch(path: "/repos/\(owner)/\(repo)/pulls/\(number)/reviews") ?? []
    }

    func fetchPRComments(number: Int) async -> [GitHubReviewComment] {
        let queryItems = [URLQueryItem(name: "per_page", value: "100")]
        return await fetch(path: "/repos/\(owner)/\(repo)/pulls/\(number)/comments", queryItems: queryItems) ?? []
    }

    func fetchPRChecks(number: Int, sha: String) async -> [GitHubCheckRun] {
        let response: GitHubCheckRunsResponse? = await fetch(path: "/repos/\(owner)/\(repo)/commits/\(sha)/check-runs")
        return response?.checkRuns ?? []
    }

    private func fetch<T: Decodable>(path: String, queryItems: [URLQueryItem] = []) async -> T? {
        do {
            let data = try await request(path: path, queryItems: queryItems)
            return try decoder.decode(T.self, from: data)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    // MARK: - Review actions

    func submitReview(prNumber: Int, body: String, event: ReviewEvent, comments: [DraftReviewComment]) async -> Bool {
        let path = "/repos/\(owner)/\(repo)/pulls/\(prNumber)/reviews"

        var payload: [String: Any] = [
            "body": body,
            "event": event.rawValue
        ]

        if !comments.isEmpty {
            payload["comments"] = comments.map { comment in
                [
                    "path": comment.path,
                    "line": comment.line,
                    "body": comment.body,
                    "side": comment.side
                ] as [String: Any]
            }
        }

        do {
            _ = try await request(path: path, method: "POST", body: payload)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func replyToComment(prNumber: Int, commentId: Int, body: String) async -> Bool {
        let path = "/repos/\(owner)/\(repo)/pulls/\(prNumber)/comments/\(commentId)/replies"
        let payload: [String: Any] = ["body": body]

        do {
            _ = try await request(path: path, method: "POST", body: payload)
            return true
        } catch {
            self.error = error.localizedDescription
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

        let (data, response) = try await URLSession.shared.data(for: urlRequest)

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
