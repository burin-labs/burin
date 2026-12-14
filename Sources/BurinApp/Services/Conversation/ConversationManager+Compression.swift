//
//  ConversationManager+Compression.swift
//  burin
//
//  Token estimation for the UI mirror. Harn owns durable transcript
//  lifecycle and multimodal compaction.
//

import Foundation
import BurinCore

struct ManualCompactionPolicy: Equatable {
    var instructions: String?
    var author: String
    var extendDefaultInstructions: Bool

    init?(instructions: String?, author: String) {
        let trimmed = instructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return nil
        }
        self.instructions = trimmed
        self.author = author
        self.extendDefaultInstructions = true
    }

    var harnValue: HarnValue {
        var fields: [String: HarnValue] = [
            "author": .string(author),
            "extend_default_instructions": .bool(extendDefaultInstructions)
        ]
        if let instructions {
            fields["instructions"] = .string(instructions)
        }
        return .dict(fields)
    }

    var summary: String {
        let mode = extendDefaultInstructions ? "extend" : "replace"
        return "\(mode) from \(author)"
    }
}

extension ConversationManager {

    // MARK: - Token Estimation & Compression

    /// Rough token count estimate (1 token ≈ 4 chars for English text).
    /// For tool results and JSON, use 1 token ≈ 3 chars.
    func estimateTokens(_ text: String) -> Int {
        max(1, text.count / 4)
    }

    func estimateMessageTokens(_ message: [String: Any]) -> Int {
        if let content = message["content"] as? String {
            return estimateTokens(content)
        }
        if let blocks = message["content"] as? [[String: Any]] {
            var total = 0
            for block in blocks {
                if let text = block["text"] as? String { total += estimateTokens(text) }
                if let text = block["content"] as? String { total += estimateTokens(text) }
                if let input = block["input"] as? [String: Any],
                   let data = try? JSONSerialization.data(withJSONObject: input),
                   let str = String(data: data, encoding: .utf8) {
                    total += estimateTokens(str)
                }
            }
            return total
        }
        return 10
    }

    var totalHistoryTokens: Int {
        messageHistory.reduce(0) { $0 + estimateMessageTokens($1) }
    }

    /// Returns the context window size (in tokens) for the currently selected model.
    var currentModelContextWindow: Int {
        effectiveContextWindow(for: ModelRegistry.shared.selectedModel)
    }

    /// Update the published context usage percentage based on current history size.
    func updateContextUsage() {
        let tokens = totalHistoryTokens
        estimatedTokensUsed = tokens
        let windowSize = currentModelContextWindow
        contextUsagePercent = windowSize > 0 ? Double(tokens) / Double(windowSize) : 0.0
    }

    /// IDE-side history compression is intentionally disabled.
    ///
    /// Harn owns transcript lifecycle, auto-compaction, and multimodal preservation.
    /// Swift keeps messageHistory only as a lightweight UI/runtime mirror for the
    /// current turn and context estimates.
    func compressHistoryIfNeeded() {
        updateContextUsage()
    }

    func handleCompactCommand(_ rawInput: String) {
        let (_, args) = SlashCommandRegistry.splitCommand(rawInput)
        requestTranscriptCompaction(instructions: args)
    }

    func requestTranscriptCompaction(instructions: String?) {
        if let policy = ManualCompactionPolicy(instructions: instructions, author: "ide") {
            pendingManualCompactionPolicy = policy
        }
        requestModelWindowCompactionOnNextTurn()

        let notice: String
        if let policy = pendingManualCompactionPolicy, policy.instructions != nil {
            notice = "Queued transcript compaction instructions (\(policy.summary)) for the next Harn turn."
        } else {
            notice = "Queued default transcript compaction for the next Harn turn."
        }
        var entry = ChatEntry(kind: .assistantText, text: notice, stream: .activity)
        entry.origin = .system
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }

    func consumeManualCompactionPolicy() -> ManualCompactionPolicy? {
        let policy = pendingManualCompactionPolicy
        pendingManualCompactionPolicy = nil
        return policy
    }

}
