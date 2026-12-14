//
//  ConversationLogService.swift
//  burin
//
//  Projects each conversation to its identity-bound file in .burin/logs/.
//  The user can open these files in the editor for full-screen review.
//

import Foundation
import CryptoKit
import BurinCore
import os

private let conversationLog = Logger(subsystem: "com.burin.code", category: "ConversationLog")

@MainActor
class ConversationLogService {
    static let shared = ConversationLogService()

    @MainActor final class BindingContext {
        fileprivate let path: String
        fileprivate var appendedEntryIDs: Set<UUID> = []

        fileprivate init(path: String) {
            self.path = path
        }
    }

    private var contexts: [String: BindingContext] = [:]

    func bindConversation(
        id: String,
        projectRoot root: String,
        initialMessage: String,
        seedEntries: [ChatEntry] = []
    ) -> BindingContext? {
        guard !root.isEmpty, !id.isEmpty else { return nil }
        let redactedInitialMessage = Self.redactSensitive(initialMessage)
        let logsDir = (root as NSString).appendingPathComponent(".burin/logs")
        let identifier = UUID(uuidString: id)?.uuidString.lowercased()
            ?? SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        let path = (logsDir as NSString).appendingPathComponent("\(identifier).md")
        if let context = contexts[path] { return context }
        do {
            try BurinGitignoreManager.ensureProjectBurinSubdirectory(
                projectRoot: root,
                relativePath: "logs"
            )
        } catch {
            conversationLog.error("Failed to create conversation log directory \(logsDir, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
        let existing = FileManager.default.fileExists(atPath: path)
        let formatter = ISO8601DateFormatter()
        let header = "# \(redactedInitialMessage.prefix(80))\n\nStarted: \(formatter.string(from: Date()))\n\n"
        do {
            if !existing {
                try header.write(toFile: path, atomically: true, encoding: .utf8)
            }
            let context = BindingContext(path: path)
            contexts[path] = context
            if !existing {
                for entry in seedEntries where !entry.isStreaming && entry.stream != .internalDebug && entry.kind != .thinkingStep {
                    appendEntry(entry, to: context)
                }
            }
            return context
        } catch {
            conversationLog.error("Failed to create conversation log file \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }

    func appendEntry(_ entry: ChatEntry, to context: BindingContext) {
        guard !context.appendedEntryIDs.contains(entry.id) else { return }

        let header: String
        switch entry.kind {
        case .userMessage: header = "## User"
        case .assistantText: header = "## Assistant"
        case .plannerQuestion: header = "## Planner Question"
        case .plannerPlan: header = "## Planner Plan"
        case .toolCall: header = "### Tool: \(entry.toolName ?? "unknown")"
        case .thinkingStep: header = "### Thinking"
        default: return
        }

        let formatter = ISO8601DateFormatter()
        let timestamp = formatter.string(from: Date())

        var block = "\n\(header) (\(timestamp))\n\n"
        if entry.kind == .toolCall {
            if let input = entry.toolInputJson ?? entry.toolInput {
                block += "Input: `\(Self.redactSensitive(input))`\n"
            }
            if let result = entry.toolResult {
                block += "```\n\(Self.redactSensitive(result))\n```\n"
            }
        } else {
            block += Self.redactSensitive(entry.text) + "\n"
        }

        if append(block, to: context.path) {
            context.appendedEntryIDs.insert(entry.id)
        }
    }

    private func append(_ text: String, to path: String) -> Bool {
        guard let data = text.data(using: .utf8) else {
            conversationLog.error("Failed to encode conversation log block for \(path, privacy: .private(mask: .hash))")
            return false
        }

        do {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            defer {
                do {
                    try handle.close()
                } catch {
                    conversationLog.error("Failed to close conversation log handle for \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                }
            }
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: data)
            return true
        } catch {
            conversationLog.error("Failed to append conversation log entry to \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return false
        }
    }

    private static func redactSensitive(_ text: String) -> String {
        // Delegate to the canonical secret redactor (backed by the shared
        // `CredentialSecretCatalog`), the same path the TUI and other Swift
        // surfaces use, so this persisted log can never drift from the single
        // source of truth: it masks self-identifying tokens (JWT, PEM private-key
        // blocks, `ghp_`, `glpat-`, `sk-`, AWS keys, …), `KEY=secret` /
        // `"key": "secret"` assignments, and Authorization-header credentials.
        let redacted = CredentialSecretValueRedactor.redactValues(in: text)
        // Minimal residual: a bare `Bearer <token>` carries no key name and no
        // `:`/`=`, so the assignment- and Authorization-keyed detectors above
        // cannot reach it. Mask the token so a credential pasted without a header
        // still never lands in a persisted log.
        return redacted.replacingOccurrences(
            of: #"(?i)\b(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}"#,
            with: "$1[redacted]",
            options: .regularExpression
        )
    }
}

extension ConversationManager {
    func conversationLogBinding(
        service: ConversationLogService = .shared
    ) -> ConversationLogService.BindingContext? {
        let root = companionStoreRoot ?? projectRoot
        let history = usesChatHistorySessionGoal ? ChatHistoryService.shared.activeBindingContext() : nil
        if conversationLogID == nil {
            conversationLogID = representedSessionID
                ?? (history?.projectRoot == root ? history?.conversationID.uuidString : nil)
                ?? draftConversationID.uuidString
        }
        return service.bindConversation(
            id: conversationLogID ?? draftConversationID.uuidString,
            projectRoot: root,
            initialMessage: entries.first(where: { $0.kind == .userMessage })?.text ?? "Conversation",
            seedEntries: entries
        )
    }

    func appendConversationLogEntry(_ entry: ChatEntry) {
        guard let binding = conversationLogBinding() else { return }
        ConversationLogService.shared.appendEntry(entry, to: binding)
    }
}
