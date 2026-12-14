//
//  TranscriptEntry+Compaction.swift
//  BurinCore
//
//  First-class transcript compaction audit rows emitted by Harn.
//

import Foundation

public struct TranscriptCompactionEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var mode: String
    public var strategy: String
    /// Engine strategy Harn actually ran, from the receipt's `engineStrategy`.
    /// `nil` when the update predates the field.
    public var engineStrategy: String?
    /// Strategy requested at the caller boundary, from `requestedStrategy`.
    /// `nil` until the Harn pin projects it over ACP (harn#8531).
    public var requestedStrategy: String?
    public var archivedMessages: Int
    public var estimatedTokensBefore: Int
    public var estimatedTokensAfter: Int
    public var snapshotAssetId: String?
    public var instructionMode: String
    public var instructionSource: String?
    public var instructions: String?
    public var compactionPolicy: ACPValue?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        mode: String,
        strategy: String,
        engineStrategy: String? = nil,
        requestedStrategy: String? = nil,
        archivedMessages: Int,
        estimatedTokensBefore: Int,
        estimatedTokensAfter: Int,
        snapshotAssetId: String? = nil,
        instructionMode: String = "default",
        instructionSource: String? = nil,
        instructions: String? = nil,
        compactionPolicy: ACPValue? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.mode = mode
        self.strategy = strategy
        self.engineStrategy = engineStrategy
        self.requestedStrategy = requestedStrategy
        self.archivedMessages = archivedMessages
        self.estimatedTokensBefore = estimatedTokensBefore
        self.estimatedTokensAfter = estimatedTokensAfter
        self.snapshotAssetId = snapshotAssetId
        self.instructionMode = instructionMode
        self.instructionSource = instructionSource
        self.instructions = instructions
        self.compactionPolicy = compactionPolicy
        self.createdAt = createdAt
    }

    /// The engine strategy when it is not the one that was asked for: a
    /// summarized compaction served by masking, or the reverse. `nil` when the
    /// paths agree or the receipt did not say which engine ran. Compared
    /// against `requestedStrategy` when the receipt carries it, else against
    /// the policy label, which Burin sets to the requested strategy.
    public var divergentAppliedStrategy: String? {
        guard let engineStrategy, engineStrategy != (requestedStrategy ?? strategy) else {
            return nil
        }
        return engineStrategy
    }
}
