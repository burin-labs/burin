import Foundation

/// The completion's text and the accounting Harn settled for the same request.
public struct InlineCompletionResult: Decodable, Sendable, Equatable {
    public let schema: String
    public let text: String
    public let provider: String
    public let model: String
    public let usage: InlineCompletionUsage

    public static func decode(_ text: String) throws -> Self {
        let result = try JSONDecoder().decode(Self.self, from: Data(text.utf8))
        guard result.schema == "burin.inline_completion.v1",
              !result.provider.isEmpty, !result.model.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid completion identity"))
        }
        try result.usage.validate()
        return result
    }
}

/// Provider accounting facts, with a complete amount kept separate from its known subtotal.
public struct InlineCompletionUsage: Codable, Sendable, Equatable {
    public enum AccountingStatus: String, Codable, Sendable {
        case reported, partial, unknown
    }

    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int
    public let costUSD: Double?
    public let knownCostUSD: Double
    public let providerCallCount: Int?
    public let unpricedCalls: Int
    public let usageUnknownCalls: Int
    public let accountingStatus: AccountingStatus

    public var completeCostUSD: Double? {
        guard providerCallCount != nil, unpricedCalls == 0, usageUnknownCalls == 0,
              accountingStatus == .reported else { return nil }
        return costUSD
    }

    public static let noInference = Self(
        inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0,
        costUSD: 0, knownCostUSD: 0, providerCallCount: 0,
        unpricedCalls: 0, usageUnknownCalls: 0, accountingStatus: .reported
    )

    public init(
        inputTokens: Int, outputTokens: Int, cacheReadTokens: Int, cacheWriteTokens: Int,
        costUSD: Double?, knownCostUSD: Double, providerCallCount: Int?,
        unpricedCalls: Int, usageUnknownCalls: Int, accountingStatus: AccountingStatus
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.costUSD = costUSD
        self.knownCostUSD = knownCostUSD
        self.providerCallCount = providerCallCount
        self.unpricedCalls = unpricedCalls
        self.usageUnknownCalls = usageUnknownCalls
        self.accountingStatus = accountingStatus
    }

    fileprivate func validate() throws {
        let counts = [inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, unpricedCalls, usageUnknownCalls]
        guard counts.allSatisfy({ $0 >= 0 }), providerCallCount.map({ $0 >= 0 }) ?? true,
              !inputTokens.addingReportingOverflow(outputTokens).overflow,
              knownCostUSD.isFinite, knownCostUSD >= 0,
              costUSD.map({ $0.isFinite && $0 >= 0 }) ?? true else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid completion accounting"))
        }
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, costUSD, knownCostUSD,
            providerCallCount, unpricedCalls, usageUnknownCalls, accountingStatus
    }
}
