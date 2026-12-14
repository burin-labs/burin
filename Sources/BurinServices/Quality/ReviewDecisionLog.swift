//
//  ReviewDecisionLog.swift
//  burin
//
//  Persists the human's per-edit accept/reject/edit decisions from the unified
//  agent-edit review surface. Each turn the reviewer acts on, we append a
//  structured record to `<projectRoot>/.burin/review-decisions.jsonl`. This is
//  the load-bearing quality signal behind graduated autonomy: the trust graph
//  and the activation funnel read this log to learn which agent edits a human
//  kept versus reverted, without the review UI needing to know either consumer.
//

import Foundation
import BurinCore

public actor ReviewDecisionLog {
    public static let shared = ReviewDecisionLog()

    /// How the reviewer resolved a single pending edit.
    public enum Decision: String, Codable, Sendable {
        /// Every hunk accepted, applied verbatim.
        case accepted
        /// Every hunk rejected, change reverted.
        case rejected
        /// A subset of hunks accepted (selective merge).
        case partial
        /// The reviewer hand-edited the proposed content before accepting.
        case edited
    }

    /// How many hunks went each way for one resolved edit.
    public struct HunkTally: Codable, Equatable, Sendable {
        public let accepted: Int
        public let rejected: Int
        public let total: Int

        public init(accepted: Int, rejected: Int, total: Int) {
            self.accepted = accepted
            self.rejected = rejected
            self.total = total
        }
    }

    public struct Record: Codable, Equatable, Sendable {
        public let filePath: String
        public let toolName: String
        public let decision: Decision
        public let acceptedHunks: Int
        public let rejectedHunks: Int
        public let totalHunks: Int
        public let timestamp: Date
    }

    private let fileName = "review-decisions.jsonl"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init() {
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    public func record(
        filePath: String,
        toolName: String,
        decision: Decision,
        tally: HunkTally,
        timestamp: Date = Date()
    ) {
        guard let projectRoot = ProjectArtifactStore.resolveProjectRoot(forFile: filePath) else { return }
        let record = Record(
            filePath: ProjectArtifactStore.relativePath(filePath, projectRoot: projectRoot),
            toolName: toolName,
            decision: decision,
            acceptedHunks: tally.accepted,
            rejectedHunks: tally.rejected,
            totalHunks: tally.total,
            timestamp: timestamp
        )
        guard let data = try? encoder.encode(record),
              let line = String(data: data, encoding: .utf8) else { return }
        ProjectArtifactStore.appendJSONLine(line, fileName: fileName, projectRoot: projectRoot)
    }

    /// Read back the most recent decisions for a project. Used by tests and by
    /// downstream trust-graph / funnel consumers.
    public func recentDecisions(projectRoot: String, limit: Int = 50) -> [Record] {
        let url = BurinGitignoreManager.projectBurinDirectoryURL(projectRoot: projectRoot).appendingPathComponent(fileName)
        guard let content = try? String(contentsOf: url, encoding: .utf8), !content.isEmpty else {
            return []
        }
        return content
            .split(separator: "\n")
            .suffix(limit)
            .compactMap { line in
                guard let data = String(line).data(using: .utf8) else { return nil }
                return try? decoder.decode(Record.self, from: data)
            }
    }
}
