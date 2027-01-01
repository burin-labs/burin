//
//  GitHubModels.swift
//  burin
//
//  Data models for the GitHub PR review integration.
//

import Foundation
import BurinCore

// MARK: - Relative time

/// Compact relative-time strings shared by the GitHub PR list and detail
/// views. Both surfaces previously copy-pasted near-identical helpers.
enum GitHubRelativeTime {
    /// "now", "5m ago", "3h ago", "2d ago" — used in PR review/comment threads.
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        let days = hours / 24
        return "\(days)d ago"
    }

    /// Compact form without "ago", extending to months — used in PR list rows.
    static func compact(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 30 { return "\(days)d" }
        return "\(days / 30)mo"
    }
}

// MARK: - PR state

enum PRState: String, CaseIterable, Codable {
    case open
    case closed
    case all
}

// MARK: - Review event

enum ReviewEvent: String, Codable {
    case approve = "APPROVE"
    case requestChanges = "REQUEST_CHANGES"
    case comment = "COMMENT"
}

// MARK: - GitHub user

struct GitHubUser: Identifiable, Codable, Equatable {
    let id: Int
    let login: String
    let avatarUrl: String

    enum CodingKeys: String, SnakeCaseCodingKey { case id, login, avatarUrl }
}

// MARK: - GitHub label

struct GitHubLabel: Identifiable, Codable, Equatable {
    let id: Int
    let name: String
    let color: String
}

// MARK: - GitHub PR

struct GitHubPR: Identifiable, Codable {
    let id: Int
    let number: Int
    let title: String
    let body: String?
    let state: String
    let draft: Bool?
    let merged: Bool?
    let user: GitHubUser
    let headRef: String
    let baseRef: String
    /// `owner/name`. Its requests go here, whatever project is open by then.
    let repository: String
    let headSha: String
    let createdAt: Date
    let updatedAt: Date
    let requestedReviewers: [GitHubUser]?
    let labels: [GitHubLabel]?
    let mergeable: Bool?
    let additions: Int?
    let deletions: Int?
    let changedFiles: Int?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, number, title, body, state, draft, merged, user, createdAt, updatedAt, requestedReviewers,
            labels, mergeable, additions, deletions, changedFiles
    }

    // head/base are nested objects in the GitHub API
    enum HeadBaseKeys: String, CodingKey {
        case head
        case base
    }

    enum RefKeys: String, CodingKey {
        case ref
        case sha
        case repo
    }

    enum RepoKeys: String, CodingKey {
        case fullName = "full_name"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        number = try container.decode(Int.self, forKey: .number)
        title = try container.decode(String.self, forKey: .title)
        body = try container.decodeIfPresent(String.self, forKey: .body)
        state = try container.decode(String.self, forKey: .state)
        draft = try container.decodeIfPresent(Bool.self, forKey: .draft)
        merged = try container.decodeIfPresent(Bool.self, forKey: .merged)
        user = try container.decode(GitHubUser.self, forKey: .user)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        requestedReviewers = try container.decodeIfPresent([GitHubUser].self, forKey: .requestedReviewers)
        labels = try container.decodeIfPresent([GitHubLabel].self, forKey: .labels)
        mergeable = try container.decodeIfPresent(Bool.self, forKey: .mergeable)
        additions = try container.decodeIfPresent(Int.self, forKey: .additions)
        deletions = try container.decodeIfPresent(Int.self, forKey: .deletions)
        changedFiles = try container.decodeIfPresent(Int.self, forKey: .changedFiles)

        let hbContainer = try decoder.container(keyedBy: HeadBaseKeys.self)
        let headContainer = try hbContainer.nestedContainer(keyedBy: RefKeys.self, forKey: .head)
        headRef = try headContainer.decode(String.self, forKey: .ref)
        headSha = try headContainer.decode(String.self, forKey: .sha)
        let baseContainer = try hbContainer.nestedContainer(keyedBy: RefKeys.self, forKey: .base)
        baseRef = try baseContainer.decode(String.self, forKey: .ref)
        repository = try baseContainer.nestedContainer(keyedBy: RepoKeys.self, forKey: .repo)
            .decode(String.self, forKey: .fullName)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(number, forKey: .number)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(body, forKey: .body)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(draft, forKey: .draft)
        try container.encodeIfPresent(merged, forKey: .merged)
        try container.encode(user, forKey: .user)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(requestedReviewers, forKey: .requestedReviewers)
        try container.encodeIfPresent(labels, forKey: .labels)
        try container.encodeIfPresent(mergeable, forKey: .mergeable)
        try container.encodeIfPresent(additions, forKey: .additions)
        try container.encodeIfPresent(deletions, forKey: .deletions)
        try container.encodeIfPresent(changedFiles, forKey: .changedFiles)

        var hbContainer = encoder.container(keyedBy: HeadBaseKeys.self)
        var headContainer = hbContainer.nestedContainer(keyedBy: RefKeys.self, forKey: .head)
        try headContainer.encode(headRef, forKey: .ref)
        try headContainer.encode(headSha, forKey: .sha)
        var baseContainer = hbContainer.nestedContainer(keyedBy: RefKeys.self, forKey: .base)
        try baseContainer.encode(baseRef, forKey: .ref)
        var repoContainer = baseContainer.nestedContainer(keyedBy: RepoKeys.self, forKey: .repo)
        try repoContainer.encode(repository, forKey: .fullName)
    }

    var isDraft: Bool {
        draft ?? false
    }
}

// MARK: - GitHub PR file

struct GitHubPRFile: Identifiable, Codable {
    let sha: String
    let filename: String
    let status: String
    let additions: Int
    let deletions: Int
    let patch: String?

    var id: String {
        sha + filename
    }
}

// MARK: - GitHub review comment

struct GitHubReviewComment: Identifiable, Codable {
    let id: Int
    let body: String
    let path: String?
    let line: Int?
    let side: String?
    let user: GitHubUser
    let createdAt: Date
    let inReplyToId: Int?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, body, path, line, side, user, createdAt, inReplyToId
    }
}

// MARK: - GitHub review

struct GitHubReview: Identifiable, Codable {
    let id: Int
    let user: GitHubUser
    let state: String
    let body: String?
    let submittedAt: Date?

    enum CodingKeys: String, SnakeCaseCodingKey { case id, user, state, body, submittedAt }
}

// MARK: - GitHub check run

struct GitHubCheckRun: Identifiable, Codable {
    let id: Int
    let name: String
    let status: String
    let conclusion: String?
}

// MARK: - Check runs response wrapper

struct GitHubCheckRunsResponse: Codable {
    let totalCount: Int
    let checkRuns: [GitHubCheckRun]

    enum CodingKeys: String, SnakeCaseCodingKey { case totalCount, checkRuns }
}

// MARK: - Draft review comment

struct DraftReviewComment: Identifiable {
    let id = UUID()
    let path: String
    let line: Int
    let body: String
    let side: String
    /// The commit whose line this is.
    let commit: String
}
