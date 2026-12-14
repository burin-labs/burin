//
//  TranscriptACPRouter+ChannelsAndDrain.swift
//  BurinCore
//
//  Channel + drain decoders for `TranscriptACPRouter`. Lives next door
//  to the main router so the canonical lookup table at the top of
//  `route(updateType:envelope:)` stays compact while the per-envelope
//  decoders stay close to the contracts they enforce.
//

import Foundation

extension TranscriptACPRouter {
    func routeChannelEmit(_ envelope: [String: ACPValue]) -> TranscriptEntry? {
        guard let receipt = ChannelEmitReceipt.decode(fromSessionUpdate: envelope) else {
            return nil
        }
        let entry = ChannelEmitEntry(
            eventId: receipt.eventId,
            nameResolved: receipt.nameResolved,
            topic: receipt.topic,
            scope: receipt.scope,
            scopeId: receipt.scopeId,
            payloadHash: receipt.payloadHash,
            payload: receipt.payload,
            emittedBy: receipt.emittedBy,
            emittedAtISO: receipt.emittedAt.value,
            pipelineId: receipt.pipelineId,
            sessionId: receipt.sessionId,
            tenantId: receipt.tenantId,
            spanId: receipt.spanId,
            inserted: receipt.inserted,
            signature: receipt.emittedAt.signature,
            keyId: receipt.emittedAt.keyId,
            createdAt: TranscriptACPRouter.parseISO8601Date(receipt.emittedAt.value) ?? Date()
        )
        store.apply(.appendChannelEmit(entry))
        return .channelEmit(entry)
    }

    func routeChannelMatch(_ envelope: [String: ACPValue]) -> TranscriptEntry? {
        guard let receipt = ChannelMatchReceipt.decode(fromSessionUpdate: envelope) else {
            return nil
        }
        let entry = ChannelMatchEntry(
            eventId: receipt.eventId,
            triggerId: receipt.triggerId,
            bindingKey: receipt.bindingKey,
            nameResolved: receipt.nameResolved,
            scope: receipt.scope,
            scopeId: receipt.scopeId,
            matchedInSessionId: receipt.matchedInSessionId,
            matchedAtISO: receipt.matchedAt.value,
            handlerKind: receipt.handlerKind,
            handlerResultKind: receipt.handlerResult.kind,
            handlerResultDetail: receipt.handlerResult.detail,
            batchKey: receipt.batch?.batchKey,
            batchSize: receipt.batch?.size,
            batchWindowMs: receipt.batch?.windowMs,
            batchEventIds: receipt.batch?.constituentEventIds ?? [],
            spanId: receipt.spanId,
            signature: receipt.matchedAt.signature,
            keyId: receipt.matchedAt.keyId,
            createdAt: TranscriptACPRouter.parseISO8601Date(receipt.matchedAt.value) ?? Date()
        )
        store.apply(.appendChannelMatch(entry))
        return .channelMatch(entry)
    }

    func routeDrainDecision(_ envelope: [String: ACPValue]) -> TranscriptEntry? {
        guard let decision = DrainDecision.decode(fromSessionUpdate: envelope) else {
            return nil
        }
        let entry = DrainDecisionEntry(
            pipelineId: decision.pipelineId,
            itemCategory: DrainDecisionEntry.ItemCategory(rawValue: decision.item.category.rawValue)
                ?? .suspendedSubagent,
            itemId: decision.item.id,
            itemSummary: decision.item.summary,
            action: DrainDecisionEntry.Action(rawValue: decision.action.rawValue) ?? .acknowledge,
            reason: decision.reason,
            decidedAtTurn: decision.decidedAtTurn,
            settlementAgentSessionId: decision.settlementAgentSessionId,
            signedAtISO: decision.signedAt?.value,
            signature: decision.signedAt?.signature,
            keyId: decision.signedAt?.keyId,
            signatureVerified: decision.signedAt?.signatureVerified,
            auditEventId: decision.auditEventId,
            createdAt: decision.signedAt.flatMap {
                TranscriptACPRouter.parseISO8601Date($0.value)
            } ?? Date()
        )
        store.apply(.appendDrainDecision(entry))
        return .drainDecision(entry)
    }

    /// ISO-8601 parser shared with the fileprivate extension below.
    /// Hoisted to a static helper so the new channel/drain routers can
    /// stay outside the main class body and remain testable.
    static func parseISO8601Date(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
