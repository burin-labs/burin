//
//  DashboardViewModel+WidgetsAndBulletins.swift
//  burin
//

import Foundation
import BurinCore

@MainActor
extension DashboardViewModel {
    func widgetManifest(forCard card: DashboardCard) -> DashboardWidgetManifest? {
        guard let store, let widgetRef = card.widgetRefs.first, widgetRef.kind == .web else {
            return nil
        }
        return try? Self.loadWidgetManifest(store: store, widgetID: widgetRef.id)
    }

    static func loadWidgetManifest(store: DashboardStore, widgetID: String) throws -> DashboardWidgetManifest {
        let url = try store.widgetManifestURL(widgetID: widgetID)
        return try DashboardWidgetManifestLoader.loadFromBundle(at: url)
    }

    func persistWidgetManifest(
        draft: DashboardCardDraft,
        store: DashboardStore,
        now: Date
    ) throws -> DashboardWidgetRef {
        let widgetID = draft.widgetID.trimmedForDashboard
        let manifestURL = try store.widgetManifestURL(widgetID: widgetID)
        let bundleRoot = manifestURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
        let existing = try? DashboardWidgetManifestLoader.loadFromBundle(at: manifestURL)

        let source = DashboardWidgetSource.inlineHTML(draft.widgetHTML)
        let hash = try DashboardWidgetManifestLoader.computeContentDigest(
            source: source,
            bundleRoot: nil
        )
        var capabilities: [DashboardWidgetCapability] = []
        var hostActions: [DashboardWidgetHostAction] = []
        if draft.widgetAllowsHostBridge {
            capabilities.append(.hostBridge)
            hostActions.append(DashboardWidgetHostAction(
                name: DashboardWidgetActionNames.echo,
                summary: "Echo a payload back to the widget. Useful for sandbox smoke tests."
            ))
            hostActions.append(DashboardWidgetHostAction(
                name: DashboardWidgetActionNames.notify,
                summary: "Send a host notification with a 'text' field."
            ))
        }
        let manifest = DashboardWidgetManifest(
            widgetID: widgetID,
            version: draft.widgetVersion.trimmedForDashboard.isEmpty ? "1.0.0" : draft.widgetVersion.trimmedForDashboard,
            title: draft.title.trimmedForDashboard,
            summary: draft.summary.trimmedForDashboard,
            fallback: DashboardWidgetFallback(plainText: draft.widgetFallback.trimmedForDashboard),
            provenance: existing?.provenance ?? DashboardProvenance(
                source: .human,
                summary: "Authored in Burin Home"
            ),
            createdAt: existing?.createdAt ?? now,
            source: source,
            capabilities: capabilities,
            networkPolicy: .denyAll,
            hostActions: hostActions,
            contentHash: hash
        )
        try DashboardWidgetManifestLoader.validate(manifest)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)

        return DashboardWidgetRef(
            id: widgetID,
            kind: .web,
            title: manifest.title,
            manifestPath: ".burin/home/widgets/\(widgetID)/manifest.json"
        )
    }

    /// Removes a bulletin card and forgets the memory it wrote, if any. A
    /// memory the card borrowed (the user already had that rule) is kept.
    @discardableResult
    func deleteBulletin(sectionID: String, cardID: String) async -> Bool {
        guard let card = cardMatching(sectionID: sectionID, cardID: cardID),
              case .bulletin(let bulletin) = card.content else {
            return deleteCard(sectionID: sectionID, cardID: cardID)
        }
        if let projectRoot, bulletin.ownsMemory, let memoryRecordID = bulletin.memoryRecordID {
            do {
                try await memoryStoreFactory(projectRoot).forget(id: memoryRecordID, scope: bulletin.scope)
            } catch {
                capture(error)
                return false
            }
        }
        return deleteCard(sectionID: sectionID, cardID: cardID)
    }

    /// Records the user's review of a bulletin. Accepting writes the bulletin
    /// into what Burin learned (`knowledge/memory`); rejecting, or moving it
    /// back to pending, forgets any memory an earlier accept wrote. Accepting a
    /// rule the user already has borrows that memory and accepts it; a
    /// borrowed memory is only unlinked, never forgotten.
    ///
    /// The memory write and the card write are two stores, so a failure
    /// between them is repaired rather than left half-done: once the old
    /// memory is forgotten the card stops pointing at it, and a new memory
    /// the card cannot record is forgotten again.
    @discardableResult
    func reviewBulletin(sectionID: String, cardID: String, state: DashboardBulletinState) async -> Bool {
        guard let projectRoot,
              let card = cardMatching(sectionID: sectionID, cardID: cardID),
              case .bulletin(var bulletin) = card.content else {
            return false
        }
        let memories = memoryStoreFactory(projectRoot)
        let text = (bulletin.bullet ?? bulletin.summary).trimmedForDashboard
        var forgotPrevious = false
        do {
            if let previous = bulletin.memoryRecordID {
                if bulletin.ownsMemory {
                    try await memories.forget(id: previous, scope: bulletin.scope)
                    forgotPrevious = true
                }
                bulletin.memoryRecordID = nil
                bulletin.ownsMemory = false
            }
            if state == .accepted {
                let result = try await memories.add(
                    text: text,
                    scope: bulletin.scope,
                    status: .accepted,
                    pinned: false,
                    fields: ProjectMemoryFields(
                        source: "agent_proposed",
                        confidence: bulletin.confidence,
                        evidence: bulletin.evidence,
                        reviewAfter: bulletin.reviewAfter,
                        expiresAt: bulletin.expiresAt,
                        provenanceNote: card.provenance.summary
                    )
                )
                if result.deduplicated, result.memory.status != .accepted {
                    _ = try await memories.setStatus(id: result.memory.id, scope: bulletin.scope, status: .accepted)
                }
                bulletin.memoryRecordID = result.memory.id
                bulletin.ownsMemory = !result.deduplicated
            }
        } catch {
            capture(error)
            if forgotPrevious {
                // The old memory is gone: the card must not claim it is accepted.
                bulletin.state = .pendingReview
                _ = persistBulletin(bulletin, sectionID: sectionID, cardID: cardID)
            }
            return false
        }
        bulletin.state = state
        bulletin.bullet = text
        bulletin.summary = text
        if persistBulletin(bulletin, sectionID: sectionID, cardID: cardID) {
            return true
        }
        if state == .accepted, bulletin.ownsMemory, let added = bulletin.memoryRecordID {
            try? await memories.forget(id: added, scope: bulletin.scope)
        }
        return false
    }

    /// Writes a bulletin back onto its card, re-read because the store may
    /// have changed while a memory write ran.
    private func persistBulletin(_ bulletin: BulletinCard, sectionID: String, cardID: String) -> Bool {
        guard let store, var current = cardMatching(sectionID: sectionID, cardID: cardID) else {
            return false
        }
        current.content = .bulletin(bulletin)
        current.updatedAt = clock()
        return record(store: store, payload: .upsertCard(sectionID: sectionID, card: current))
    }
}
