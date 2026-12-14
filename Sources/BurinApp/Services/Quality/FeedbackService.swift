//
//  FeedbackService.swift
//  burin
//
//  Conversation feedback reporting system. Users can report conversations
//  as good (/good, /g) or bad (/bad, /b) for dogfooding iteration.
//  Ratings stay on this machine: they are appended to the canonical session
//  and a local JSONL log, and nothing is sent to the API backend. Reports
//  meant for Burin support go through `SupportReportService` instead.
//

import Foundation
import os
import BurinCore

private let feedbackLogger = Logger(subsystem: "com.burin.code", category: "Feedback")

// MARK: - Feedback Model

struct ConversationFeedback: Codable {
    let id: UUID
    let conversationId: String
    let rating: FeedbackRating
    let comment: String
    let timestamp: Date
    let modelId: String
    let messageCount: Int
    let tokenEstimate: Int
    let canonicalEventId: Int?

    init(
        conversationId: String,
        rating: FeedbackRating,
        comment: String = "",
        modelId: String = "",
        messageCount: Int = 0,
        tokenEstimate: Int = 0,
        canonicalEventId: Int? = nil
    ) {
        self.id = UUID()
        self.conversationId = conversationId
        self.rating = rating
        self.comment = CredentialSecretValueRedactor.redactValues(in: comment)
        self.timestamp = Date()
        self.modelId = modelId
        self.messageCount = messageCount
        self.tokenEstimate = tokenEstimate
        self.canonicalEventId = canonicalEventId
    }
}

enum FeedbackRating: String, Codable {
    case good
    case bad
}

// MARK: - Feedback Service

@MainActor
final class FeedbackService: ObservableObject {
    static let shared = FeedbackService()

    @Published private(set) var feedbackLog: [ConversationFeedback] = []

    /// Default path to the JSONL feedback log in the user's `~/.burin` directory.
    static func defaultLogPath() -> String {
        BurinPlatformPaths.burinFile("feedback.jsonl")
    }

    /// Path to the JSONL feedback log this service reads and appends to.
    let logPath: String

    /// Creates a feedback service backed by `logPath`, defaulting to the
    /// user's real `~/.burin/feedback.jsonl`. Tests inject a temporary path so
    /// they never read or write the developer's dogfooding corpus.
    init(logPath: String? = nil) {
        self.logPath = logPath ?? Self.defaultLogPath()
        loadLog()
    }

    // MARK: - Recording Feedback

    /// Parameters for recording conversation feedback
    struct FeedbackInput {
        let rating: FeedbackRating
        var comment: String = ""
        let conversationId: String
        let modelId: String
        let messageCount: Int
        let tokenEstimate: Int
        let canonicalEventId: Int?
    }

    /// Record a thumbs up or thumbs down for the current conversation.
    func record(_ input: FeedbackInput) {
        let feedback = ConversationFeedback(
            conversationId: input.conversationId,
            rating: input.rating,
            comment: input.comment,
            modelId: input.modelId,
            messageCount: input.messageCount,
            tokenEstimate: input.tokenEstimate,
            canonicalEventId: input.canonicalEventId
        )

        feedbackLog.append(feedback)
        appendToLog(feedback)

        NotificationManager.shared.addNotification(
            .success("Feedback recorded: \(input.rating == .good ? "thumbs up" : "thumbs down")")
        )
    }

    // MARK: - Statistics

    var goodCount: Int { feedbackLog.filter { $0.rating == .good }.count }
    var badCount: Int { feedbackLog.filter { $0.rating == .bad }.count }

    var satisfactionRate: Double {
        let total = feedbackLog.count
        guard total > 0 else { return 0 }
        return Double(goodCount) / Double(total) * 100
    }

    /// Recent feedback summary for debugging.
    func recentSummary(limit: Int = 20) -> String {
        let recent = feedbackLog.suffix(limit)
        var lines: [String] = []
        lines.append("Feedback log (\(feedbackLog.count) total, \(String(format: "%.0f", satisfactionRate))% satisfaction)")

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "MM-dd HH:mm"

        for entry in recent {
            let emoji = entry.rating == .good ? "+" : "-"
            let date = dateFormatter.string(from: entry.timestamp)
            let comment = entry.comment.isEmpty ? "" : " — \(entry.comment)"
            lines.append("[\(emoji)] \(date) \(entry.modelId) (\(entry.messageCount) msgs)\(comment)")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Persistence (JSONL)

    private func appendToLog(_ feedback: ConversationFeedback) {
        let dir = (logPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            feedbackLogger.error("Failed to create feedback log directory \(dir, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try encoder.encode(feedback)
        } catch {
            feedbackLogger.error("Failed to encode feedback entry \(feedback.id.uuidString, privacy: .public): \(error.localizedDescription)")
            return
        }
        guard var jsonStr = String(data: data, encoding: .utf8) else {
            feedbackLogger.error("Failed to render feedback JSON string for \(feedback.id.uuidString, privacy: .public)")
            return
        }
        jsonStr += "\n"

        if FileManager.default.fileExists(atPath: logPath) {
            do {
                let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
                defer {
                    do {
                        try handle.close()
                    } catch {
                        feedbackLogger.error("Failed to close feedback log handle \(self.logPath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                    }
                }
                _ = try handle.seekToEnd()
                try handle.write(contentsOf: Data(jsonStr.utf8))
            } catch {
                feedbackLogger.error("Failed to append feedback log \(self.logPath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        } else {
            do {
                try Data(jsonStr.utf8).write(to: URL(fileURLWithPath: logPath), options: .atomic)
            } catch {
                feedbackLogger.error("Failed to create feedback log \(self.logPath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
    }

    private func loadLog() {
        guard let data = FileManager.default.contents(atPath: logPath) else { return }
        guard let content = String(data: data, encoding: .utf8) else {
            feedbackLogger.error("Failed to decode feedback log text \(self.logPath, privacy: .private(mask: .hash))")
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        feedbackLog = content
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
            .compactMap { line -> ConversationFeedback? in
                guard let data = line.data(using: .utf8) else { return nil }
                do {
                    return try decoder.decode(ConversationFeedback.self, from: data)
                } catch {
                    feedbackLogger.error("Failed to decode feedback log line in \(self.logPath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                    return nil
                }
            }
    }
}
