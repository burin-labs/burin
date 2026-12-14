import Foundation

struct DashboardTriageFeedImportResult {
    var eventCount: Int
    var cards: [DashboardCard]
}

struct DashboardTriageFeedImporter {
    private let now: Date
    private let idGenerator: @Sendable () -> String
    private let isoFormatter = ISO8601DateFormatter()

    init(now: Date, idGenerator: @escaping @Sendable () -> String) {
        self.now = now
        self.idGenerator = idGenerator
    }

    func importCards(from value: ACPValue) -> DashboardTriageFeedImportResult {
        let events = eventValues(from: value)
        let cards = events.enumerated().compactMap { index, event in
            card(from: event, index: index)
        }
        return DashboardTriageFeedImportResult(eventCount: events.count, cards: cards)
    }
}

private extension DashboardTriageFeedImporter {
    private func eventValues(from value: ACPValue) -> [ACPValue] {
        if let events = value.arrayValue {
            return events
        }
        guard let object = value.objectValue else {
            return []
        }
        if let events = object["events"]?.arrayValue {
            return events
        }
        if let dataEvents = object["data"]?.objectValue?["events"]?.arrayValue {
            return dataEvents
        }
        if object["envelope"] != nil || string("schema", in: object)?.contains("triage") == true {
            return [value]
        }
        if object["provider"] != nil || object["source_provider"] != nil {
            return [value]
        }
        return []
    }

    private func card(from value: ACPValue, index: Int) -> DashboardCard? {
        guard let feedObject = value.objectValue else { return nil }
        let envelopeValue = feedObject["envelope"] ?? value
        guard let envelope = envelopeValue.objectValue else { return nil }

        let triage = triageObject(feedObject: feedObject, envelope: envelope)
        let source = sourceContext(feedObject: feedObject, envelope: envelope)
        let relatedRefs = triageRelatedRefs(feedObject: feedObject, envelope: envelope)
        let metadata = triageMetadata(
            feedObject: feedObject,
            envelope: envelope,
            triage: triage,
            sourceLink: source.link,
            relatedRefs: relatedRefs
        )

        return DashboardCard(
            id: triageCardID(feedObject: feedObject, envelope: envelope, index: index),
            createdAt: date("created_at", in: feedObject) ?? now,
            updatedAt: date("updated_at", in: feedObject) ?? now,
            provenance: triageProvenance(feedObject: feedObject, envelope: envelope),
            sourceLinks: source.links,
            content: .inbox(InboxCard(
                source: dashboardInboxSource(source.provider),
                feedOrigin: .localHarn,
                priority: triagePriority(feedObject: feedObject, envelope: envelope),
                summary: string("summary", in: envelope) ?? "Triage item needs review.",
                whyItMatters: string("why_it_matters", in: envelope),
                suggestedAction: string("proposed_action", in: envelope),
                confidence: number("confidence", in: envelope),
                proposedActions: inboxActions(from: envelope["action_intents"], target: source.link),
                relatedRefs: relatedRefs,
                triage: metadata
            ))
        )
    }

    private func triageMetadata(
        feedObject: ACPObject,
        envelope: ACPObject,
        triage: ACPObject,
        sourceLink: DashboardExternalRef?,
        relatedRefs: [DashboardRelatedRef]
    ) -> DashboardTriageMetadata {
        let explicitEvidenceRefs = explicitTriageEvidenceRefs(
            feedObject: feedObject,
            envelope: envelope,
            triage: triage
        )
        let evidenceRefs = triageEvidenceRefs(
            explicitEvidenceRefs: explicitEvidenceRefs,
            sourceLink: sourceLink,
            relatedRefs: relatedRefs
        )
        return DashboardTriageMetadata(
            itemKind: triageItemKind(feedObject: feedObject, envelope: envelope, triage: triage),
            evidenceRefs: evidenceRefs,
            reviewerSuggestions: firstStrings(
                keys: ["reviewer_suggestions", "suggested_reviewers", "reviewers"],
                in: [triage, envelope, feedObject]
            ),
            labelSuggestions: firstStrings(
                keys: ["label_suggestions", "suggested_labels"],
                in: [triage, envelope, feedObject]
            ),
            driftProposal: triageDriftProposal(from: triage, fallbackEvidence: evidenceRefs),
            metrics: triageMetrics(in: [triage, envelope, feedObject]),
            verifierStatus: firstString(
                in: [triage, envelope, feedObject],
                keys: ["verifier_status", "verification_status"]
            ),
            verifierReason: firstString(
                in: [triage, envelope, feedObject],
                keys: ["verifier_reason", "verification_reason"]
            ),
            needsReview: triageNeedsReview(
                in: [triage, envelope, feedObject],
                explicitEvidenceRefs: explicitEvidenceRefs
            )
        )
    }

    private func sourceContext(feedObject: ACPObject, envelope: ACPObject) -> TriageSourceContext {
        let provider = firstString([
            string("source_provider", in: feedObject),
            string("provider", in: envelope)
        ])?.lowercased() ?? "harn"
        let sourceURL = firstString([
            string("source_url", in: feedObject),
            string("source_url", in: envelope)
        ])
        let sourceID = firstString([
            string("source_id", in: feedObject),
            string("source_id", in: envelope),
            sourceURL
        ])
        let link = sourceReference(
            provider: provider,
            sourceID: sourceID,
            sourceURL: sourceURL,
            summary: string("summary", in: envelope)
        )
        let links = deduplicatedRefs(
            externalRefs(from: feedObject["source_links"])
                + externalRefs(from: envelope["source_links"])
                + (link.map { [$0] } ?? [])
        )
        return TriageSourceContext(provider: provider, link: link, links: links)
    }

    private func triageProvenance(feedObject: ACPObject, envelope: ACPObject) -> DashboardProvenance {
        DashboardProvenance(
            source: .harn,
            summary: firstString([
                string("provenance_summary", in: feedObject),
                string("provenance_summary", in: envelope),
                "Imported from Harn triage."
            ])
        )
    }

    private func triageObject(feedObject: ACPObject, envelope: ACPObject) -> ACPObject {
        firstObject(keys: ["triage", "triage_metadata"], in: [envelope, feedObject]) ?? envelope
    }

    private func triageCardID(feedObject: ACPObject, envelope: ACPObject, index: Int) -> String {
        let seed = firstString([
            string("dedupe_key", in: envelope),
            string("dedupe_key", in: feedObject),
            string("id", in: envelope),
            string("id", in: feedObject),
            string("source_url", in: envelope),
            String(index)
        ]) ?? String(index)
        return "triage-\(safeIDComponent(seed))"
    }

    private func sourceReference(
        provider: String,
        sourceID: String?,
        sourceURL: String?,
        summary: String?
    ) -> DashboardExternalRef? {
        guard sourceID != nil || sourceURL != nil else { return nil }
        let id = sourceID ?? sourceURL ?? idGenerator()
        return DashboardExternalRef(
            id: id,
            kind: externalRefKind(provider),
            label: sourceLabel(provider: provider, sourceURL: sourceURL, summary: summary),
            url: sourceURL,
            externalID: sourceID
        )
    }

    private func sourceLabel(provider: String, sourceURL: String?, summary: String?) -> String {
        if provider == "github", let sourceURL {
            if sourceURL.contains("/pull/") {
                return "Pull request"
            }
            if sourceURL.contains("/issues/") {
                return "GitHub issue"
            }
        }
        if provider == "linear" {
            return "Linear issue"
        }
        return summary?.nilIfEmpty ?? externalRefKind(provider).rawValue
    }

    private func externalRefKind(_ provider: String) -> DashboardExternalRefKind {
        switch provider {
        case "github": return .github
        case "linear": return .linear
        case "slack": return .slack
        case "harn": return .harn
        default: return .url
        }
    }

    private func dashboardInboxSource(_ provider: String) -> DashboardInboxSource {
        DashboardInboxSource(rawValue: provider) ?? .harn
    }

    private func triagePriority(feedObject: ACPObject, envelope: ACPObject) -> DashboardPriority {
        let raw = firstString([
            string("priority", in: envelope),
            string("urgency", in: envelope),
            string("priority", in: feedObject)
        ])?.lowercased()
        switch raw {
        case "p0", "critical", "urgent":
            return .urgent
        case "p1", "p2", "high":
            return .high
        case "p4", "low":
            return .low
        default:
            return .normal
        }
    }

    private func inboxActions(from value: ACPValue?, target: DashboardExternalRef?) -> [DashboardInboxAction] {
        (value?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue else { return nil }
            let rawKind = string("kind", in: object) ?? "open"
            let title = string("label", in: object)
                ?? rawKind.replacingOccurrences(of: "_", with: " ").capitalized
            return DashboardInboxAction(
                id: rawKind,
                kind: inboxActionKind(rawKind),
                title: title,
                target: target
            )
        }
    }

    private func inboxActionKind(_ raw: String) -> DashboardInboxActionKind {
        switch raw.lowercased() {
        case "reply", "reply_draft":
            return .reply
        case "dismiss":
            return .dismiss
        case "snooze":
            return .snooze
        case "convert", "convert_to_task":
            return .convertToTask
        case "run_workflow":
            return .runWorkflow
        default:
            return .open
        }
    }

    private func triageRelatedRefs(feedObject: ACPObject, envelope: ACPObject) -> [DashboardRelatedRef] {
        let refs = relatedRefs(from: envelope["related_refs"])
            + relatedRefs(from: feedObject["related_refs"])
            + relatedRefs(from: feedObject["receipt_refs"], defaultKind: .receipt)
        return deduplicatedRelatedRefs(refs)
    }

    private func relatedRefs(
        from value: ACPValue?,
        defaultKind: DashboardRelatedRefKind = .source
    ) -> [DashboardRelatedRef] {
        (value?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue else { return nil }
            let url = string("url", in: object)
            let externalID = string("external_id", in: object) ?? string("id", in: object)
            let label = string("label", in: object)
            guard url != nil || externalID != nil || label != nil else { return nil }
            let id = externalID ?? url ?? label ?? idGenerator()
            return DashboardRelatedRef(
                id: id,
                kind: relatedRefKind(string("kind", in: object)) ?? defaultKind,
                label: label,
                url: url,
                externalID: externalID
            )
        }
    }

    private func relatedRefKind(_ raw: String?) -> DashboardRelatedRefKind? {
        switch raw?.lowercased() {
        case "source":
            return .source
        case "repo", "repository":
            return .repository
        case "issue", "ticket":
            return .issue
        case "pr", "pull_request", "pull-request":
            return .pullRequest
        case "commit":
            return .commit
        case "receipt":
            return .receipt
        case "task":
            return .task
        case "job":
            return .job
        case "person", "user", "reviewer":
            return .person
        case "profile":
            return .profile
        case "workflow":
            return .workflow
        case "run":
            return .run
        default:
            return nil
        }
    }

    private func explicitTriageEvidenceRefs(
        feedObject: ACPObject,
        envelope: ACPObject,
        triage: ACPObject
    ) -> [DashboardTriageEvidenceRef] {
        deduplicatedEvidenceRefs(
            evidenceRefs(from: triage["evidence_refs"])
                + evidenceRefs(from: envelope["evidence_refs"])
                + evidenceRefs(from: feedObject["evidence_refs"])
        )
    }

    private func triageEvidenceRefs(
        explicitEvidenceRefs: [DashboardTriageEvidenceRef],
        sourceLink: DashboardExternalRef?,
        relatedRefs: [DashboardRelatedRef]
    ) -> [DashboardTriageEvidenceRef] {
        var refs = explicitEvidenceRefs
        if let sourceLink {
            refs.append(DashboardTriageEvidenceRef(
                id: sourceLink.id,
                kind: evidenceKind(for: sourceLink.kind, url: sourceLink.url),
                label: sourceLink.label,
                url: sourceLink.url,
                externalID: sourceLink.externalID
            ))
        }
        refs += relatedRefs.map { ref in
            DashboardTriageEvidenceRef(
                id: ref.id,
                kind: evidenceKind(for: ref.kind),
                label: ref.label,
                url: ref.url,
                externalID: ref.externalID
            )
        }
        return deduplicatedEvidenceRefs(refs)
    }

    private func evidenceRefs(from value: ACPValue?) -> [DashboardTriageEvidenceRef] {
        (value?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue else { return nil }
            let url = string("url", in: object)
            let externalID = string("external_id", in: object) ?? string("ref", in: object)
            let label = string("label", in: object)
            let id = string("id", in: object) ?? externalID ?? url ?? label
            guard let id else { return nil }
            return DashboardTriageEvidenceRef(
                id: id,
                kind: evidenceKind(string("kind", in: object), url: url),
                label: label,
                url: url,
                externalID: externalID,
                excerpt: string("excerpt", in: object)
            )
        }
    }

    private func evidenceKind(_ raw: String?, url: String?) -> DashboardTriageEvidenceKind {
        switch raw?.lowercased() {
        case "source":
            return .source
        case "pr", "pull_request", "pull-request":
            return .pullRequest
        case "issue", "ticket":
            return .issue
        case "comment":
            return .comment
        case "commit":
            return .commit
        case "check_run", "check-run":
            return .checkRun
        case "workflow_run", "workflow-run":
            return .workflowRun
        case "receipt":
            return .receipt
        default:
            if let url, url.contains("/pull/") {
                return .pullRequest
            }
            if let url, url.contains("/issues/") {
                return .issue
            }
            return .other
        }
    }

    private func evidenceKind(for kind: DashboardExternalRefKind, url: String?) -> DashboardTriageEvidenceKind {
        switch kind {
        case .github:
            return evidenceKind(nil, url: url)
        case .linear:
            return .issue
        case .harn:
            return .receipt
        default:
            return .source
        }
    }

    private func evidenceKind(for kind: DashboardRelatedRefKind) -> DashboardTriageEvidenceKind {
        switch kind {
        case .source, .repository, .task, .job, .person, .profile, .workflow, .run:
            return .source
        case .issue:
            return .issue
        case .pullRequest:
            return .pullRequest
        case .commit:
            return .commit
        case .receipt:
            return .receipt
        }
    }

    private func triageItemKind(
        feedObject: ACPObject,
        envelope: ACPObject,
        triage: ACPObject
    ) -> DashboardTriageItemKind {
        let raw = firstString(
            in: [triage, envelope, feedObject],
            keys: ["item_kind", "triage_item_kind", "source_kind"]
        ) ?? ""
        let lowered = raw.lowercased()
        if lowered.contains("pull_request") || lowered == "pr" {
            return .pullRequest
        }
        if lowered.contains("issue") || lowered.contains("ticket") {
            return .issue
        }
        if firstString(in: [envelope, feedObject], keys: ["source_url"])?.contains("/pull/") == true {
            return .pullRequest
        }
        if firstString(in: [envelope, feedObject], keys: ["source_url"])?.contains("/issues/") == true {
            return .issue
        }
        return .generic
    }

    private func triageDriftProposal(
        from triage: ACPObject,
        fallbackEvidence: [DashboardTriageEvidenceRef]
    ) -> DashboardTriageDriftProposal? {
        guard let object = firstObject(keys: ["drift_proposal", "drift"], in: [triage]) else {
            return nil
        }
        let title = firstString(in: [object], keys: ["title", "summary"]) ?? "Review tracker drift"
        let proposedAction = firstString(
            in: [object],
            keys: ["proposed_action", "action", "suggested_action"]
        ) ?? title
        let evidenceIDs = firstStrings(keys: ["evidence_ref_ids", "evidence_refs"], in: [object])
        return DashboardTriageDriftProposal(
            kind: driftKind(firstString(in: [object], keys: ["kind", "type"])),
            title: title,
            rationale: firstString(in: [object], keys: ["rationale", "reason"]),
            proposedAction: proposedAction,
            evidenceRefIDs: evidenceIDs.isEmpty ? fallbackEvidence.map(\.id) : evidenceIDs
        )
    }

    private func driftKind(_ raw: String?) -> DashboardTriageDriftKind {
        switch raw?.lowercased() {
        case "close_stale", "stale_close", "close":
            return .closeStale
        case "update_labels", "label_update":
            return .updateLabels
        case "tracker_mismatch", "mismatch":
            return .trackerMismatch
        default:
            return .other
        }
    }

    private func triageMetrics(in objects: [ACPObject]) -> DashboardTriageMetrics? {
        let metrics = firstObject(
            keys: ["metrics", "value_metrics", "model_metrics", "cost_ledger"],
            in: objects
        ) ?? [:]
        let sources = [metrics] + objects
        let modelTier = firstString(in: sources, keys: ["model_tier", "tier"])
        let model = firstString(in: sources, keys: ["model", "model_id"])
        let cost = firstNumber(in: sources, keys: ["cost_per_item_usd", "cost_usd", "item_cost_usd"])
        let escalationRate = firstNumber(in: sources, keys: ["escalation_rate"])
        let escalationReason = firstString(in: sources, keys: ["escalation_reason"])
        let acceptanceRate = firstNumber(in: sources, keys: ["acceptance_rate", "accept_rate"])
        let overrideRate = firstNumber(in: sources, keys: ["override_rate"])
        let escalated = firstBool(in: sources, keys: ["escalated", "frontier_escalated"])
            ?? (escalationReason != nil)
        let hasMetric = modelTier != nil || model != nil || cost != nil || escalationRate != nil
            || escalationReason != nil || acceptanceRate != nil || overrideRate != nil || escalated
        guard hasMetric else { return nil }
        return DashboardTriageMetrics(
            modelTier: modelTier,
            model: model,
            costPerItemUSD: cost,
            escalationRate: escalationRate,
            escalated: escalated,
            escalationReason: escalationReason,
            acceptanceRate: acceptanceRate,
            overrideRate: overrideRate
        )
    }

    private func triageNeedsReview(
        in objects: [ACPObject],
        explicitEvidenceRefs: [DashboardTriageEvidenceRef]
    ) -> Bool {
        if explicitEvidenceRefs.isEmpty {
            return true
        }
        if let explicit = firstBool(in: objects, keys: ["needs_review"]) {
            return explicit
        }
        let status = firstString(in: objects, keys: ["verifier_status", "verification_status"])?.lowercased()
        return status == "needs_review" || status == "missing_evidence"
    }

    private func externalRefs(from value: ACPValue?) -> [DashboardExternalRef] {
        (value?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue,
                  let id = string("id", in: object)?.nilIfEmpty,
                  let rawKind = string("kind", in: object),
                  let kind = DashboardExternalRefKind(rawValue: rawKind) else {
                return nil
            }
            return DashboardExternalRef(
                id: id,
                kind: kind,
                label: string("label", in: object),
                url: string("url", in: object),
                externalID: string("external_id", in: object)
            )
        }
    }

    private func deduplicatedRefs(_ refs: [DashboardExternalRef]) -> [DashboardExternalRef] {
        var seen: Set<String> = []
        return refs.filter { seen.insert($0.id).inserted }
    }

    private func deduplicatedRelatedRefs(_ refs: [DashboardRelatedRef]) -> [DashboardRelatedRef] {
        var seen: Set<String> = []
        return refs.filter { seen.insert($0.id).inserted }
    }

    private func deduplicatedEvidenceRefs(_ refs: [DashboardTriageEvidenceRef]) -> [DashboardTriageEvidenceRef] {
        var seen: Set<String> = []
        return refs.filter { ref in
            let keys = [
                "id:\(ref.id)",
                ref.url.map { "url:\($0)" }
            ].compactMap(\.self)
            if keys.contains(where: { seen.contains($0) }) {
                return false
            }
            keys.forEach { seen.insert($0) }
            return true
        }
    }

    private func firstObject(keys: [String], in objects: [ACPObject]) -> ACPObject? {
        for object in objects {
            for key in keys {
                if let value = object[key]?.objectValue {
                    return value
                }
            }
        }
        return nil
    }

    private func firstString(in objects: [ACPObject], keys: [String]) -> String? {
        for object in objects {
            for key in keys {
                if let value = string(key, in: object)?.nilIfEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private func firstStrings(keys: [String], in objects: [ACPObject]) -> [String] {
        for object in objects {
            for key in keys {
                let values = strings(from: object[key])
                if !values.isEmpty {
                    return values
                }
            }
        }
        return []
    }

    private func firstNumber(in objects: [ACPObject], keys: [String]) -> Double? {
        for object in objects {
            for key in keys {
                if let value = number(key, in: object) {
                    return value
                }
            }
        }
        return nil
    }

    private func firstBool(in objects: [ACPObject], keys: [String]) -> Bool? {
        for object in objects {
            for key in keys {
                if let value = object[key]?.boolValue {
                    return value
                }
            }
        }
        return nil
    }

    private func strings(from value: ACPValue?) -> [String] {
        (value?.arrayValue ?? []).compactMap {
            $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
    }

    private func number(_ key: String, in object: ACPObject) -> Double? {
        object[key]?.doubleValue
    }

    private func string(_ key: String, in object: ACPObject) -> String? {
        object[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func firstString(_ values: [String?]) -> String? {
        values.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }.first
    }

    private func date(_ key: String, in object: ACPObject) -> Date? {
        guard let raw = string(key, in: object), !raw.isEmpty else { return nil }
        if let date = isoFormatter.date(from: raw) {
            return date
        }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: raw)
    }

    private func safeIDComponent(_ value: String) -> String {
        let scalars = value.lowercased().unicodeScalars.map { scalar -> String in
            if CharacterSet.alphanumerics.contains(scalar) {
                return String(scalar)
            }
            return "-"
        }
        let collapsed = scalars.joined()
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return String(collapsed.prefix(96)).nilIfEmpty ?? "item"
    }
}

private struct TriageSourceContext {
    var provider: String
    var link: DashboardExternalRef?
    var links: [DashboardExternalRef]
}
