//
//  LibrarianStoreAdapters.swift
//  BurinCore
//
//  LibrarianStore conformances for the BurinCore-side lanes. Each adapter
//  constructs the underlying store on demand, applies lane-specific filters,
//  and yields typed records without mutating store state.
//

import Foundation

// MARK: - Prompts lane

public struct PromptLibrarianLane: LibrarianStore {
    public let lane: LibrarianLane = .prompts

    public init() {}

    public func query(_ query: LibrarianQuery) -> [LibrarianRecord] {
        guard let store = try? PromptLibrarianStore(projectRoot: query.projectRoot) else {
            return []
        }
        let filter = query.filter
        var fragments = store.loadLibrary()
        if let filter {
            if let status = filter.status {
                fragments = fragments.filter { $0.status.caseInsensitiveCompare(status) == .orderedSame }
            }
            if let tags = filter.tags, !tags.isEmpty {
                fragments = fragments.filter { LibrarianFilterSupport.hasAnyTag($0.tags, in: tags) }
            }
            if let minConfidence = filter.minConfidence {
                // Fragment "confidence" is `score`; missing scores are
                // treated as 0 so a `minConfidence > 0` filter drops them.
                fragments = fragments.filter { ($0.score ?? 0) >= minConfidence }
            }
            // `scope` does not apply to prompt fragments; fragments are
            // tenant-scoped at the file boundary.
        }
        if let limit = query.effectiveLimit, fragments.count > limit {
            fragments = Array(fragments.prefix(limit))
        }
        return fragments.map(LibrarianRecord.prompt)
    }

    public func freshness(for projectRoot: String) -> Date? {
        guard let store = try? PromptLibrarianStore(projectRoot: projectRoot) else {
            return nil
        }
        // Prefer the latest injection telemetry; fall back to the most
        // recent harvested conversation. Both live in the store's state
        // / transcripts files. Returns nil when neither has run.
        let state = store.loadState()
        var newest: Date? = state.utility.values.compactMap(\.lastInjectedAt).max()
        if let latestHarvested = store.loadHarvestedConversations().map(\.capturedAt).max() {
            if let current = newest {
                newest = max(current, latestHarvested)
            } else {
                newest = latestHarvested
            }
        }
        return newest
    }
}

// MARK: - Hypotheses lane

public struct HumanHypothesisLane: LibrarianStore {
    public let lane: LibrarianLane = .hypotheses

    public init() {}

    public func query(_ query: LibrarianQuery) -> [LibrarianRecord] {
        let store = HumanHypothesisStore()
        guard let records = try? store.listHypotheses(workspaceRoot: query.projectRoot) else {
            return []
        }
        var filtered = records
        if let filter = query.filter {
            if let status = filter.status {
                filtered = filtered.filter { $0.status.rawValue.caseInsensitiveCompare(status) == .orderedSame }
            }
            if let scope = filter.scope {
                filtered = filtered.filter { $0.scopeKind.rawValue.caseInsensitiveCompare(scope) == .orderedSame }
            }
            if let tags = filter.tags, !tags.isEmpty {
                filtered = filtered.filter { LibrarianFilterSupport.hasAnyTag($0.scopeTags, in: tags) }
            }
            if let minConfidence = filter.minConfidence {
                filtered = filtered.filter {
                    LibrarianFilterSupport.numericConfidence($0.confidence.rawValue) >= minConfidence
                }
            }
            if let since = filter.since {
                filtered = filtered.filter { $0.updatedAt >= since }
            }
        }
        if let limit = query.effectiveLimit, filtered.count > limit {
            filtered = Array(filtered.prefix(limit))
        }
        return filtered.map(LibrarianRecord.hypothesis)
    }

    public func freshness(for projectRoot: String) -> Date? {
        let store = HumanHypothesisStore()
        guard let records = try? store.listHypotheses(workspaceRoot: projectRoot) else {
            return nil
        }
        return records.map(\.updatedAt).max()
    }
}

// MARK: - Layered context lane

public struct LayeredContextLane: LibrarianStore {
    public let lane: LibrarianLane = .layeredContext

    public init() {}

    public func query(_ query: LibrarianQuery) -> [LibrarianRecord] {
        let store = HarnContextSnapshotStore()
        guard let snapshot = store.read(workspaceRoot: query.projectRoot) else {
            return []
        }
        if let filter = query.filter, let since = filter.since, snapshot.assembledAt < since {
            return []
        }
        // Layered context is a single snapshot per project; `limit` is
        // pinned to at most 1 and the record is returned wholesale.
        return [.layeredContext(snapshot)]
    }

    public func freshness(for projectRoot: String) -> Date? {
        HarnContextSnapshotStore().read(workspaceRoot: projectRoot)?.assembledAt
    }
}
