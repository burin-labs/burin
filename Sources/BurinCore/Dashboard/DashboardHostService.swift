import Foundation

public final class DashboardHostService: @unchecked Sendable {
    private let projectRoot: String
    private let fileManager: FileManager
    private let clock: @Sendable () -> Date
    private let idGenerator: @Sendable () -> String
    private let isoFormatter = ISO8601DateFormatter()

    public init(
        projectRoot: String,
        fileManager: FileManager = .default,
        clock: @escaping @Sendable () -> Date = { Date() },
        idGenerator: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        self.projectRoot = projectRoot
        self.fileManager = fileManager
        self.clock = clock
        self.idGenerator = idGenerator
    }

    public func invoke(operation: String, params: ACPValue) -> ACPValue {
        do {
            switch operation {
            case "get_state":
                return encodeState(try store().load())
            case "patch_state":
                return try patchState(params: params)
            case "create_task":
                return try createTask(params: params)
            case "update_task":
                return try updateTask(params: params)
            case "open_canvas":
                return try openCanvas(params: params)
            case "attach_widget":
                return try attachWidget(params: params)
            case "schedule_job":
                return try scheduleJob(params: params)
            case "write_bulletin":
                return try writeBulletin(params: params)
            case "import_triage_feed":
                return try importTriageFeed(params: params)
            default:
                return error("Unknown dashboard operation: \(operation)")
            }
        } catch {
            return self.error(error.localizedDescription)
        }
    }

    private func store() throws -> DashboardStore {
        try DashboardStore(
            projectRoot: projectRoot,
            fileManager: fileManager,
            clock: clock,
            idGenerator: idGenerator
        )
    }

    private func patchState(params: ACPValue) throws -> ACPValue {
        let object = params.objectValue ?? [:]
        let payloadValue = object["payload"] ?? params
        let payload = try decode(DashboardEventPayload.self, from: payloadValue)
        if payload.isDestructive && object["destructive_approved"]?.boolValue != true {
            return error("Dashboard destructive patch requires destructive_approved=true.")
        }

        let store = try store()
        let document = try ensureDefaultDocument(store)
        let documentID = documentID(from: payload, fallback: document.id)
        let updated = try record(store: store, documentID: documentID, payload: payload, actorObject: object)
        return success(document: updated)
    }

    private func createTask(params: ACPValue) throws -> ACPValue {
        let object = params.objectValue ?? [:]
        guard let title = requiredString("title", in: object) else {
            return error("dashboard_create_task requires title.")
        }

        let store = try store()
        let document = try ensureDefaultDocument(store)
        let now = clock()
        let sectionID = string("section_id", in: object) ?? DashboardDefaults.tasksSectionID
        let cardID = string("card_id", in: object) ?? idGenerator()
        let card = DashboardCard(
            id: cardID,
            createdAt: now,
            updatedAt: now,
            provenance: agentProvenance(object),
            sourceLinks: externalRefs(from: object["source_links"]),
            widgetRefs: widgetRefs(from: object["widget_refs"]),
            content: .task(TaskCard(
                title: title,
                summary: string("summary", in: object),
                status: enumValue("status", in: object, default: DashboardTaskStatus.todo),
                priority: enumValue("priority", in: object, default: DashboardPriority.normal),
                dueAt: date("due_at", in: object),
                canvasID: string("canvas_id", in: object) ?? string("canvas_document_id", in: object),
                conversationID: string("conversation_id", in: object),
                workflowID: string("workflow_id", in: object) ?? string("harn_workflow_id", in: object),
                runIDs: taskRunIDs(from: object),
                githubRefs: githubRefs(from: object),
                slackRefs: externalRefs(from: object["slack_refs"]),
                widgetRefs: widgetRefs(from: object["widget_refs"])
            ))
        )

        let updated = try record(
            store: store,
            documentID: document.id,
            payload: .upsertCard(sectionID: sectionID, card: card),
            actorObject: object
        )
        return success(document: updated, fields: ["card_id": .string(card.id)])
    }

    private func updateTask(params: ACPValue) throws -> ACPValue {
        let object = params.objectValue ?? [:]
        guard let cardID = requiredString("card_id", in: object) else {
            return error("dashboard_update_task requires card_id.")
        }

        let store = try store()
        let document = try ensureDefaultDocument(store)
        guard let match = taskCard(in: document, cardID: cardID, sectionID: string("section_id", in: object)) else {
            return error("Dashboard task card not found: \(cardID)")
        }

        var card = match.card
        guard case .task(var task) = card.content else {
            return error("Dashboard card is not a task: \(cardID)")
        }
        applyTaskUpdates(&task, from: object)
        applyCardReferenceUpdates(&card, from: object)
        card.updatedAt = clock()
        card.content = .task(task)

        let updated = try record(
            store: store,
            documentID: document.id,
            payload: .upsertCard(sectionID: match.sectionID, card: card),
            actorObject: object
        )
        return success(document: updated, fields: ["card_id": .string(card.id)])
    }

    private func openCanvas(params: ACPValue) throws -> ACPValue {
        let object = params.objectValue ?? [:]
        let canvasID = string("canvas_document_id", in: object) ?? "canvas-\(idGenerator())"
        var paramsObject = object
        paramsObject["canvas_document_id"] = .string(canvasID)

        if requiredString("card_id", in: object) != nil {
            let result = try updateTask(params: .object(paramsObject))
            return result.mergingObject([
                "canvas_document_id": .string(canvasID),
                "open_requested": .bool(true)
            ])
        }

        paramsObject["title"] = .string(string("title", in: object) ?? "Canvas \(canvasID)")
        let result = try createTask(params: .object(paramsObject))
        return result.mergingObject([
            "canvas_document_id": .string(canvasID),
            "open_requested": .bool(true)
        ])
    }

    private func attachWidget(params: ACPValue) throws -> ACPValue {
        let object = params.objectValue ?? [:]
        guard let cardID = requiredString("card_id", in: object) else {
            return error("dashboard_attach_widget requires card_id.")
        }
        guard let widgetID = requiredString("widget_id", in: object) else {
            return error("dashboard_attach_widget requires widget_id.")
        }
        guard let title = requiredString("title", in: object) else {
            return error("dashboard_attach_widget requires title.")
        }
        guard let manifest = object["manifest"] else {
            return error("dashboard_attach_widget requires manifest.")
        }

        let store = try store()
        let document = try ensureDefaultDocument(store)
        guard let match = taskCard(in: document, cardID: cardID, sectionID: string("section_id", in: object)) else {
            return error("Dashboard task card not found: \(cardID)")
        }

        let manifestURL = try store.widgetManifestURL(widgetID: widgetID)
        try fileManager.createDirectory(
            at: manifestURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let manifestData = try jsonData(from: manifest, prettyPrinted: true)
        try manifestData.write(to: manifestURL, options: .atomic)

        let manifestPath = "widgets/\(widgetID)/manifest.json"
        var card = match.card
        card.widgetRefs.removeAll { $0.id == widgetID }
        card.widgetRefs.append(DashboardWidgetRef(
            id: widgetID,
            kind: enumValue("kind", in: object, default: DashboardWidgetKind.harn),
            title: title,
            manifestPath: manifestPath
        ))
        card.updatedAt = clock()

        let updated = try record(
            store: store,
            documentID: document.id,
            payload: .upsertCard(sectionID: match.sectionID, card: card),
            actorObject: object
        )
        return success(document: updated, fields: [
            "card_id": .string(card.id),
            "manifest_path": .string(manifestPath)
        ])
    }

    private func importTriageFeed(params: ACPValue) throws -> ACPValue {
        let object = params.objectValue ?? [:]
        let feedValue = object["feed"] ?? object["payload"] ?? params
        let importResult = DashboardTriageFeedImporter(
            now: clock(),
            idGenerator: idGenerator
        ).importCards(from: feedValue)
        guard importResult.eventCount > 0 else {
            return error("dashboard_import_triage_feed requires triage events.")
        }

        let store = try store()
        let document = try ensureDefaultDocument(store)
        var updated = document
        var cardIDs: [String] = []
        for card in importResult.cards {
            updated = try record(
                store: store,
                documentID: document.id,
                payload: .upsertCard(sectionID: DashboardDefaults.startSectionID, card: card),
                actorObject: object
            )
            cardIDs.append(card.id)
        }

        guard !cardIDs.isEmpty else {
            return error("dashboard_import_triage_feed found no renderable triage events.")
        }
        return success(document: updated, fields: [
            "imported_count": .int(cardIDs.count),
            "card_ids": .array(cardIDs.map { .string($0) })
        ])
    }

    private func scheduleJob(params: ACPValue) throws -> ACPValue {
        let object = params.objectValue ?? [:]
        guard let title = requiredString("title", in: object) else {
            return error("dashboard_schedule_job requires title.")
        }

        let store = try store()
        let document = try ensureDefaultDocument(store)
        let now = clock()
        let card = DashboardCard(
            id: string("card_id", in: object) ?? idGenerator(),
            createdAt: now,
            updatedAt: now,
            provenance: agentProvenance(object),
            sourceLinks: externalRefs(from: object["source_links"]),
            content: .job(JobCard(
                title: title,
                summary: string("summary", in: object),
                status: enumValue("status", in: object, default: DashboardJobStatus.queued),
                jobID: string("job_id", in: object),
                harnRunID: string("harn_run_id", in: object),
                harnWorkflowID: string("harn_workflow_id", in: object),
                startedAt: date("started_at", in: object),
                finishedAt: date("finished_at", in: object),
                lastHeartbeatAt: date("last_heartbeat_at", in: object)
            ))
        )

        let updated = try record(
            store: store,
            documentID: document.id,
            payload: .upsertCard(sectionID: DashboardDefaults.jobsSectionID, card: card),
            actorObject: object
        )
        return success(document: updated, fields: ["card_id": .string(card.id)])
    }

    private func writeBulletin(params: ACPValue) throws -> ACPValue {
        let object = params.objectValue ?? [:]
        let bullet = requiredString("bullet", in: object) ?? requiredString("summary", in: object)
        guard let bullet else {
            return error("dashboard_write_bulletin requires bullet or summary.")
        }

        let store = try store()
        let document = try ensureDefaultDocument(store)
        let now = clock()
        let scope = enumValue("scope", in: object, default: AgentMemoryScope.project)
        let sourceLinks = externalRefs(from: object["source_links"])
        let reviewedRecords = reviewedRecordRefs(from: object["reviewed_records"], now: now)
        let evidence = memoryEvidence(
            from: object["evidence"],
            sourceLinks: sourceLinks,
            reviewedRecords: reviewedRecords
        )
        // The card is a proposal. Nothing reaches the agent's memory until the
        // user accepts it on the dashboard, which writes it through
        // `knowledge/memory` (`ProjectMemoryClient`).
        if let existingCard = bulletinCard(in: document, bullet: bullet) {
            return success(document: document, fields: [
                "card_id": .string(existingCard.card.id),
                "deduplicated": .bool(true),
                "review_state": .string(existingCard.state.rawValue)
            ])
        }
        let card = DashboardCard(
            id: string("card_id", in: object) ?? idGenerator(),
            createdAt: now,
            updatedAt: now,
            provenance: agentProvenance(object),
            sourceLinks: sourceLinks,
            content: .bulletin(BulletinCard(
                title: string("title", in: object) ?? "Profile bulletin proposal",
                summary: bullet,
                bullet: bullet,
                state: .pendingReview,
                scope: scope,
                confidence: enumValue("confidence", in: object),
                evidence: evidence,
                reviewAfter: date("review_after", in: object),
                expiresAt: date("expires_at", in: object),
                reviewedRecords: reviewedRecords
            ))
        )

        let updated = try record(
            store: store,
            documentID: document.id,
            payload: .upsertCard(sectionID: DashboardDefaults.bulletinsSectionID, card: card),
            actorObject: object
        )
        return success(document: updated, fields: [
            "card_id": .string(card.id),
            "deduplicated": .bool(false),
            "review_state": .string(DashboardBulletinState.pendingReview.rawValue)
        ])
    }

    private func ensureDefaultDocument(_ store: DashboardStore) throws -> DashboardDocument {
        if var document = store.load().document {
            for section in DashboardDefaults.sections where !document.sections.contains(where: { $0.id == section.id }) {
                let now = clock()
                document = try record(
                    store: store,
                    documentID: document.id,
                    payload: .upsertSection(DashboardSection(
                        id: section.id,
                        title: section.title,
                        createdAt: now,
                        updatedAt: now
                    )),
                    notify: false
                )
            }
            return document
        }
        let now = clock()
        let document = try store.replaceDocument(
            DashboardDefaults.defaultDocument(now: now),
            actor: agentActor([:]),
            occurredAt: now
        )
        notifyChanged()
        return document
    }

    @discardableResult
    private func record(
        store: DashboardStore,
        documentID: String,
        payload: DashboardEventPayload,
        actorObject: ACPObject = [:],
        notify: Bool = true
    ) throws -> DashboardDocument {
        let document = try store.record(
            documentID: documentID,
            payload: payload,
            actor: agentActor(actorObject),
            occurredAt: clock()
        )
        if notify {
            notifyChanged()
        }
        return document
    }

    private func taskCard(
        in document: DashboardDocument,
        cardID: String,
        sectionID: String?
    ) -> (sectionID: String, card: DashboardCard)? {
        for section in document.sections where sectionID == nil || section.id == sectionID {
            if let card = section.cards.first(where: { $0.id == cardID }) {
                return (section.id, card)
            }
        }
        return nil
    }
}

private extension DashboardHostService {
    private func applyTaskUpdates(_ task: inout TaskCard, from object: ACPObject) {
        if let title = string("title", in: object) { task.title = title }
        if let summary = optionalString("summary", in: object) { task.summary = summary }
        if let rawStatus = string("status", in: object), let status = DashboardTaskStatus(rawValue: rawStatus) {
            task.status = status
        }
        if let rawPriority = string("priority", in: object), let priority = DashboardPriority(rawValue: rawPriority) {
            task.priority = priority
        }
        if object.keys.contains("due_at") { task.dueAt = date("due_at", in: object) }
        if let canvasID = optionalString("canvas_id", in: object) ?? optionalString("canvas_document_id", in: object) {
            task.canvasID = canvasID
        }
        if let conversationID = optionalString("conversation_id", in: object) { task.conversationID = conversationID }
        if let workflowID = optionalString("workflow_id", in: object) ?? optionalString("harn_workflow_id", in: object) {
            task.workflowID = workflowID
        }
        if object.keys.contains("run_ids") || object.keys.contains("harn_run_id") {
            task.runIDs = taskRunIDs(from: object)
        }
        if object.keys.contains("github_refs") || object.keys.contains("issue_url") || object.keys.contains("pull_request_url") {
            task.githubRefs = githubRefs(from: object)
        }
        if object.keys.contains("slack_refs") {
            task.slackRefs = externalRefs(from: object["slack_refs"])
        }
        if object.keys.contains("widget_refs") {
            task.widgetRefs = widgetRefs(from: object["widget_refs"])
        }
    }

    private func applyCardReferenceUpdates(_ card: inout DashboardCard, from object: ACPObject) {
        if object.keys.contains("source_links") {
            card.sourceLinks = externalRefs(from: object["source_links"])
        }
        if object.keys.contains("widget_refs") {
            card.widgetRefs = widgetRefs(from: object["widget_refs"])
        }
    }

    private func documentID(from payload: DashboardEventPayload, fallback: String) -> String {
        if case .replaceDocument(let document) = payload {
            return document.id
        }
        return fallback
    }

    private func agentActor(_ object: ACPObject) -> DashboardEventActor {
        DashboardEventActor(
            kind: .agent,
            id: string("actor_id", in: object),
            displayName: string("actor_display_name", in: object)
        )
    }

    private func agentProvenance(_ object: ACPObject) -> DashboardProvenance {
        DashboardProvenance(
            source: .agent,
            actorID: string("actor_id", in: object),
            summary: string("provenance_summary", in: object) ?? "Written by dashboard host capability"
        )
    }

    private func externalRefs(from value: ACPValue?) -> [DashboardExternalRef] {
        (value?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue,
                  let id = requiredString("id", in: object),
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

    private func githubRefs(from object: ACPObject) -> [DashboardExternalRef] {
        deduplicatedRefs(
            externalRefs(from: object["github_refs"])
                + githubURLRefs(from: object, key: "issue_url", label: "GitHub issue")
                + githubURLRefs(from: object, key: "pull_request_url", label: "Pull request")
        )
    }

    private func githubURLRefs(from object: ACPObject, key: String, label: String) -> [DashboardExternalRef] {
        guard let url = string(key, in: object)?.nilIfEmpty else { return [] }
        return [DashboardExternalRef(id: url, kind: .github, label: label, url: url)]
    }

    private func taskRunIDs(from object: ACPObject) -> [String] {
        var values = strings(from: object["run_ids"])
        if let harnRunID = string("harn_run_id", in: object)?.nilIfEmpty {
            values.append(harnRunID)
        }
        return deduplicatedStrings(values)
    }

    private func strings(from value: ACPValue?) -> [String] {
        (value?.arrayValue ?? []).compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
    }

    private func deduplicatedStrings(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    private func deduplicatedRefs(_ refs: [DashboardExternalRef]) -> [DashboardExternalRef] {
        var seen: Set<String> = []
        return refs.filter { seen.insert($0.id).inserted }
    }

    private func widgetRefs(from value: ACPValue?) -> [DashboardWidgetRef] {
        (value?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue,
                  let id = requiredString("id", in: object),
                  let title = requiredString("title", in: object) else {
                return nil
            }
            return DashboardWidgetRef(
                id: id,
                kind: enumValue("kind", in: object, default: DashboardWidgetKind.harn),
                title: title,
                manifestPath: string("manifest_path", in: object)
            )
        }
    }

    private func reviewedRecordRefs(from value: ACPValue?, now: Date) -> [DashboardReviewedRecordRef] {
        (value?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue,
                  let id = requiredString("id", in: object),
                  let rawKind = string("kind", in: object),
                  let kind = DashboardReviewedRecordKind(rawValue: rawKind) else {
                return nil
            }
            return DashboardReviewedRecordRef(
                id: id,
                kind: kind,
                path: string("path", in: object),
                reviewedAt: date("reviewed_at", in: object) ?? now
            )
        }
    }

    private func memoryEvidence(
        from value: ACPValue?,
        sourceLinks: [DashboardExternalRef],
        reviewedRecords: [DashboardReviewedRecordRef]
    ) -> [AgentMemoryEvidence] {
        var evidence = (value?.arrayValue ?? []).compactMap { item -> AgentMemoryEvidence? in
            guard let object = item.objectValue,
                  let id = requiredString("id", in: object) else {
                return nil
            }
            return AgentMemoryEvidence(
                id: id,
                kind: enumValue("kind", in: object, default: AgentMemoryEvidenceKind.other),
                label: string("label", in: object),
                url: string("url", in: object),
                excerpt: string("excerpt", in: object)
            )
        }
        evidence += sourceLinks.map { ref in
            AgentMemoryEvidence(
                id: ref.id,
                kind: memoryEvidenceKind(for: ref.kind),
                label: ref.label,
                url: ref.url
            )
        }
        evidence += reviewedRecords.map { ref in
            AgentMemoryEvidence(
                id: ref.id,
                kind: .other,
                label: ref.path ?? ref.kind.rawValue
            )
        }

        var seen: Set<String> = []
        return evidence.filter { seen.insert($0.id).inserted }
    }

    private func memoryEvidenceKind(for kind: DashboardExternalRefKind) -> AgentMemoryEvidenceKind {
        switch kind {
        case .github: return .github
        case .linear: return .url
        case .slack: return .slack
        case .harn: return .harn
        case .url: return .url
        case .file: return .file
        }
    }

    private func bulletinCard(
        in document: DashboardDocument,
        bullet: String
    ) -> (card: DashboardCard, state: DashboardBulletinState)? {
        let key = bullet.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for card in document.sections.flatMap(\.cards) {
            if case .bulletin(let bulletin) = card.content,
               (bulletin.bullet ?? bulletin.summary).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key {
                return (card, bulletin.state)
            }
        }
        return nil
    }

    private func encodeState(_ result: DashboardStoreLoadResult) -> ACPValue {
        var fields: ACPObject = [
            "ok": .bool(true),
            "diagnostics": .array(result.diagnostics.map { .string(String(describing: $0)) })
        ]
        fields["document"] = result.document.map(encode) ?? .null
        return .object(fields)
    }

    private func success(document: DashboardDocument, fields: ACPObject = [:]) -> ACPValue {
        .object(fields.merging([
            "ok": .bool(true),
            "document": encode(document)
        ]) { current, _ in current })
    }

    private func error(_ message: String) -> ACPValue {
        .object([
            "ok": .bool(false),
            "is_error": .bool(true),
            "error": .string(message)
        ])
    }

    private func notifyChanged() {
        NotificationCenter.default.post(
            name: DashboardNotifications.didChange,
            object: nil,
            userInfo: [DashboardNotifications.projectRootKey: projectRoot]
        )
    }

    private func encode<T: Encodable>(_ value: T) -> ACPValue {
        ACPValue(jsonEncodable: value) ?? .null
    }

    private func decode<T: Decodable>(_ type: T.Type, from value: ACPValue) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: jsonData(from: value))
    }

    private func jsonData(from value: ACPValue, prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(value)
    }

    private func requiredString(_ key: String, in object: ACPObject) -> String? {
        string(key, in: object)?.nilIfEmpty
    }

    private func optionalString(_ key: String, in object: ACPObject) -> String?? {
        guard object.keys.contains(key) else { return nil }
        return string(key, in: object)?.nilIfEmpty
    }

    private func string(_ key: String, in object: ACPObject) -> String? {
        object[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private func enumValue<T: RawRepresentable>(_ key: String, in object: ACPObject, default value: T) -> T
    where T.RawValue == String {
        guard let raw = string(key, in: object), let parsed = T(rawValue: raw) else {
            return value
        }
        return parsed
    }

    private func enumValue<T: RawRepresentable>(_ key: String, in object: ACPObject) -> T?
    where T.RawValue == String {
        guard let raw = string(key, in: object) else {
            return nil
        }
        return T(rawValue: raw)
    }
}

private extension DashboardEventPayload {
    var isDestructive: Bool {
        switch self {
        case .replaceDocument, .removeSection, .removeCard:
            return true
        case .upsertSection, .reorderSections, .upsertCard, .reorderCards:
            return false
        }
    }
}

private extension ACPValue {
    func mergingObject(_ fields: ACPObject) -> ACPValue {
        guard case .object(let object) = self else { return self }
        return .object(object.merging(fields) { _, new in new })
    }
}
