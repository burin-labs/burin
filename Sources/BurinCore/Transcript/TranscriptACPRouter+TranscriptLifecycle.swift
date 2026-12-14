//
//  TranscriptACPRouter+TranscriptLifecycle.swift
//  BurinCore
//
//  Harn transcript lifecycle projections for projection and compaction
//  markers.
//

import Foundation

extension TranscriptACPRouter {
    func routeTranscriptProjection(_ projection: HarnACPTranscriptProjectedUpdateMetaHarn) -> TranscriptEntry? {
        guard let prefixHash = projection.prefixHash?.nilIfEmpty else { return nil }
        let entry = TranscriptProjectionEntry(
            policy: projection.policy,
            reason: projection.reason,
            prefixHash: prefixHash,
            keptCount: projection.keptCount ?? 0,
            droppedCount: projection.droppedCount ?? 0,
            providerSafetyBlocked: projection.providerSafetyBlocked ?? false
        )
        store.apply(.appendTranscriptProjection(entry))
        return .transcriptProjection(entry)
    }

    func routeTranscriptCompaction(_ compaction: HarnACPTranscriptCompactedUpdateMetaHarn) -> TranscriptEntry {
        let entry = TranscriptCompactionEntry(
            mode: compaction.mode,
            strategy: compaction.strategy,
            engineStrategy: compaction.engineStrategy,
            requestedStrategy: compaction.requestedStrategy,
            archivedMessages: compaction.archivedMessages,
            estimatedTokensBefore: compaction.estimatedTokensBefore,
            estimatedTokensAfter: compaction.estimatedTokensAfter,
            snapshotAssetId: compaction.snapshotAssetId,
            instructionMode: compaction.instructionMode ?? "default",
            instructionSource: compaction.instructionSource,
            instructions: compaction.compactionPolicy["instructions"]?.stringValue,
            compactionPolicy: compaction.compactionPolicy
        )
        store.apply(.appendTranscriptCompaction(entry))
        return .transcriptCompaction(entry)
    }
}
