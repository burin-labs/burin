//
//  TranscriptEntry+Projection.swift
//  BurinCore
//
//  First-class transcript projection markers emitted by Harn when the
//  model-visible prefix is projected from the immutable raw transcript.
//

import Foundation

public struct TranscriptProjectionEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var policy: String
    public var reason: String
    public var prefixHash: String
    public var keptCount: Int
    public var droppedCount: Int
    public var providerSafetyBlocked: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        policy: String,
        reason: String,
        prefixHash: String,
        keptCount: Int,
        droppedCount: Int,
        providerSafetyBlocked: Bool,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.policy = policy
        self.reason = reason
        self.prefixHash = prefixHash
        self.keptCount = keptCount
        self.droppedCount = droppedCount
        self.providerSafetyBlocked = providerSafetyBlocked
        self.createdAt = createdAt
    }

    public var shortPrefixHash: String {
        let value = prefixHash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "unknown" }
        let suffix = value.split(separator: ":").last.map(String.init) ?? value
        return String(suffix.prefix(12))
    }
}
