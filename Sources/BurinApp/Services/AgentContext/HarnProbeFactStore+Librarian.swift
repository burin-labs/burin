//
//  HarnProbeFactStore+Librarian.swift
//  burin
//
//  LibrarianStore conformance for the App-side harn_facts lane. BurinCore
//  receives converted LibrarianHarnFact values so it does not import App code.
//

import Foundation
import BurinCore

struct HarnProbeFactLane: LibrarianStore {
    let lane: LibrarianLane = .harnFacts
    private let storeFactory: @Sendable () -> HarnProbeFactStore

    init(storeFactory: @escaping @Sendable () -> HarnProbeFactStore = { HarnProbeFactStore() }) {
        self.storeFactory = storeFactory
    }

    func query(_ query: LibrarianQuery) -> [LibrarianRecord] {
        let store = storeFactory()
        let facts = store.listProbeFacts(projectRoot: query.projectRoot)
        var filtered = facts.map(Self.toLibrarianFact)
        if let filter = query.filter {
            if let minConfidence = filter.minConfidence {
                filtered = filtered.filter { ($0.confidence ?? 0) >= minConfidence }
            }
            if let since = filter.since {
                filtered = filtered.filter { $0.storedAt >= since }
            }
            // `tags`, `scope`, `status` don't apply to harn facts.
        }
        if let limit = query.effectiveLimit, filtered.count > limit {
            filtered = Array(filtered.prefix(limit))
        }
        return filtered.map(LibrarianRecord.harnFact)
    }

    func freshness(for projectRoot: String) -> Date? {
        // listRecentProbeFacts already sorts newest-first; the first
        // entry is the freshest record on disk.
        storeFactory().listRecentProbeFacts(projectRoot: projectRoot, limit: 1).first?.storedAt
    }

    private static func toLibrarianFact(_ fact: HarnProbeFact) -> LibrarianHarnFact {
        LibrarianHarnFact(
            id: fact.id,
            claim: fact.claim,
            probeKind: fact.probeKind,
            command: fact.command,
            storedAt: fact.storedAt,
            confidence: fact.confidence,
            evidence: fact.evidence.map { evidence in
                LibrarianHarnFact.Evidence(
                    id: evidence.id,
                    kind: evidence.kind,
                    ref: evidence.ref,
                    snippet: evidence.snippet
                )
            }
        )
    }
}
