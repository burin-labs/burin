//
//  ComposerUsageFooter.swift
//  burin
//

import BurinCore
import Foundation

/// The usage line under the composer, decided once so every composer shows
/// the same facts. By default it shows one thing a person can act on, context
/// fullness, and only once the conversation is at least half full (time to
/// start a new chat or expect compaction). Token totals, call counts, and cost
/// are opt-in details.
struct ComposerUsageFooter: Equatable {
    /// Fullness below this is not worth a line under the composer.
    static let contextAttentionThreshold = 0.5

    /// Settings > Usage & costs > "Show usage under the composer".
    let showsDetails: Bool
    /// Share of the selected model's context window the last call used.
    let contextFraction: Double
    let contextTokens: Int?
    let contextWindow: Int
    let totalTokens: Int
    /// For example "4 calls".
    let usageDetail: String?
    /// Already formatted, or nil when cost is hidden or unknown.
    let cost: String?

    var contextPercent: Int {
        Int((contextFraction * 100).rounded(.down))
    }

    /// "Context 62% full" once it matters, or always while details are on.
    var fullnessText: String? {
        guard contextTokens != nil else { return nil }
        guard showsDetails || contextFraction >= Self.contextAttentionThreshold else { return nil }
        return L10n.LLMPanelExt.contextUsageFull(contextPercent)
    }

    var fullnessHelp: String? {
        guard let contextTokens else { return nil }
        return L10n.LLMPanelExt.contextUsageHelp(
            CostCalculator.formatTokenCount(contextTokens),
            CostCalculator.formatTokenCount(contextWindow)
        )
    }

    /// "108.7K tokens · 4 calls · $0.12", only while details are on.
    var detailText: String? {
        guard showsDetails else { return nil }
        var parts: [String] = []
        if totalTokens > 0 {
            parts.append(L10n.LLMPanelExt.totalTokens(CostCalculator.formatTokenCount(totalTokens)))
        }
        if let usageDetail, !usageDetail.isEmpty {
            parts.append(usageDetail)
        }
        if let cost {
            parts.append(cost)
        }
        return parts.isEmpty ? nil : parts.metadataJoined()
    }
}
