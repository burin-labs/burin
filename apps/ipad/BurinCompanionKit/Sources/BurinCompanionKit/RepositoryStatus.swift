import Foundation

public struct CompanionRepositoryRequest: Codable, Sendable, Equatable {
    public var id: UUID
    public var target: CompanionTarget
    public init(target: CompanionTarget, id: UUID = UUID()) { self.target = target; self.id = id }
}

/// Read from the verified repository and its current commit, never from a
/// model's account of what it opened or checked.
public struct CompanionRepositoryStatus: Codable, Sendable, Equatable {
    public struct PullRequest: Codable, Sendable, Equatable, Identifiable {
        public var id: String { url }
        public var url: String
        public var title: String
        public var state: String
        public var headSHA: String
        public var isDraft: Bool
    }
    public struct Checks: Codable, Sendable, Equatable {
        public var state: String
        public var observed: Int
        public var pending: Int
        public var failingNames: [String]
        public var incomplete: Bool
    }
    public var requestID: UUID
    public var target: CompanionTarget
    public var repository: String?
    public var headSHA: String?
    public var branch: String?
    public var dirty: Bool?
    public var pullRequests: [PullRequest]
    public var checks: Checks?
    public var error: String?
    public var observedAt: Date

    public init(requestID: UUID, target: CompanionTarget, repository: String? = nil, headSHA: String? = nil, branch: String? = nil, dirty: Bool? = nil, pullRequests: [PullRequest] = [], checks: Checks? = nil, error: String? = nil, observedAt: Date = Date()) {
        self.requestID = requestID; self.target = target; self.repository = repository; self.headSHA = headSHA
        self.branch = branch; self.dirty = dirty; self.pullRequests = pullRequests; self.checks = checks
        self.error = error; self.observedAt = observedAt
    }
}
