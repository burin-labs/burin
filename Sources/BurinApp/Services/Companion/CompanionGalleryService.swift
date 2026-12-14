import BurinCompanionKit
import BurinCore
import Foundation

@MainActor
enum CompanionGalleryService {
    private struct Issue: Decodable {
        let id: String
        let number: Int
        let title: String
        let url: String
        let updatedAt: String
        let inFlight: Bool
        let ownershipIncomplete: Bool
    }
    private struct SourcePage: Decodable {
        let repo: String?
        let items: [Issue]
        let incomplete: Bool
        let error: String?
    }

    static func search(_ query: CompanionGalleryQuery, workspaces: CompanionWorkspaces) async -> CompanionGallery {
        var items: [CompanionWorkItem] = []
        var incomplete = false
        var errors: [String] = []
        do {
            let sessions = try HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: query.projectID)).listSessions(limit: 100)
            incomplete = sessions.count == 100
            var targets = Dictionary(uniqueKeysWithValues: sessions.map { ($0.stableUUID.uuidString, CompanionTarget(projectID: query.projectID, conversation: .session($0.id))) })
            for session in workspaces.sessionList(selected: nil).sessions where session.target.projectID == query.projectID {
                if case .draft(let id) = session.target.conversation { targets[id.uuidString] = session.target }
            }
            let result = try DashboardStore(projectRoot: query.projectID).load()
            incomplete = incomplete || !result.diagnostics.isEmpty
            if !result.diagnostics.isEmpty { errors.append("Some saved task records could not be read.") }
            for card in result.document?.sections.flatMap(\.cards) ?? [] {
                guard case .task(let task) = card.content,
                      query.text.isEmpty || task.title.localizedStandardContains(query.text) else { continue }
                let target = task.conversationID.flatMap { targets[$0] }
                let manager = target.flatMap { workspaces.conversation(for: $0) }
                let source = task.githubRefs.first
                items.append(CompanionWorkItem(id: card.id, projectID: query.projectID, title: task.title,
                                              provider: source?.kind.rawValue ?? "burin", externalID: source?.externalID ?? card.id,
                                              sourceURL: source?.url, observedAt: card.updatedAt,
                                              state: manager?.pendingPlannerQuestion != nil ? .needsDecision : (manager?.isProcessing == true ? .inFlight : (target != nil ? .continuation : (task.conversationID != nil ? .unknown : .available))),
                                              target: target, matchReason: "Saved task linked to this project", notebookID: task.notebookID.flatMap(UUID.init(uuidString:))))
            }
            let runner = LightweightPipelineRunner(projectRoot: query.projectID)
            guard let raw = try? await runner.run(pipeline: "companion/gallery", input: .dict(["text": .string(query.text)]), timeout: 45),
                  let data = raw.data(using: .utf8) else { throw LocalAgentServerError.transport("GitHub work could not be read.") }
            let page = try JSONDecoder().decode(SourcePage.self, from: data)
            incomplete = incomplete || page.incomplete
            if let error = page.error { errors.append(error) }
            for issue in page.items {
                guard !items.contains(where: { $0.externalID == issue.id }) else { continue }
                items.append(CompanionWorkItem(id: issue.id, projectID: query.projectID, title: issue.title,
                                              provider: "github", externalID: issue.id, sourceURL: issue.url,
                                              observedAt: Date(),
                                              state: issue.inFlight ? .inFlight : (issue.ownershipIncomplete ? .unknown : .available), target: nil,
                                              matchReason: query.text.isEmpty ? "Open issue in \(page.repo ?? "this project's verified remote")" : "GitHub search matched “\(query.text)”"))
            }
        } catch {
            incomplete = true
            errors.append(error.localizedDescription)
        }
        return CompanionGallery(requestID: query.id, projectID: query.projectID, items: Array(items.prefix(20)), incomplete: incomplete, error: errors.isEmpty ? nil : errors.joined(separator: " "))
    }

    static func bind(_ request: CompanionOpenWorkItem, item: CompanionWorkItem?, manager: ConversationManager) throws -> CompanionTaskBinding {
        let store = try DashboardStore(projectRoot: request.projectID)
        let loaded = store.load()
        guard loaded.diagnostics.isEmpty else { throw DashboardStoreError.persistFailed("The existing task list needs repair before adding work.") }
        var document = loaded.document ?? DashboardDefaults.defaultDocument(now: Date())
        let prior = document.sections.flatMap(\.cards).first { card in
            if case .task(let task) = card.content { return card.id == item?.id || task.notebookID == request.notebookID.uuidString || task.githubRefs.contains(where: { $0.externalID == item?.externalID }) }
            return false
        }
        let title = item?.title ?? "New notebook task"
        let refs = item?.provider == "github" ? item.map { [DashboardExternalRef(id: $0.id, kind: .github, label: $0.title, url: $0.sourceURL, externalID: $0.externalID)] } ?? [] : []
        let conversationID = manager.representedSessionID.map { canonicalStableUUID(for: "session:\($0)").uuidString } ?? manager.draftConversationID.uuidString
        var card: DashboardCard
        if var existing = prior, case .task(var task) = existing.content {
            task.notebookID = request.notebookID.uuidString
            task.conversationID = conversationID
            existing.content = .task(task)
            existing.updatedAt = Date()
            card = existing
        } else {
            card = DashboardCard(id: UUID().uuidString, createdAt: Date(), updatedAt: Date(), provenance: .init(source: .human, summary: "Selected in Burin Draw"), sourceLinks: refs,
                                 content: .task(TaskCard(title: title, notebookID: request.notebookID.uuidString, conversationID: conversationID, githubRefs: refs)))
        }
        if loaded.document == nil {
            document.sections.firstIndex(where: { $0.id == DashboardDefaults.tasksSectionID }).map { document.sections[$0].cards.append(card) }
            _ = try store.record(documentID: document.id, payload: .replaceDocument(document), actor: .init(kind: .human))
        } else {
            _ = try store.record(documentID: document.id, payload: .upsertCard(sectionID: DashboardDefaults.tasksSectionID, card: card), actor: .init(kind: .human))
        }
        let anchors = item.map { [WorkIntent.Anchor(kind: $0.provider, id: $0.sourceURL ?? $0.id, revision: $0.externalID)] } ?? []
        return CompanionTaskBinding(notebookID: request.notebookID, target: manager.companionTarget, title: title, anchors: anchors, requestID: request.id)
    }

    static func adoptCanonicalSession(notebookID: UUID, projectID: String, sessionID: String) throws {
        let store = try DashboardStore(projectRoot: projectID)
        guard let document = store.load().document else { return }
        for section in document.sections {
            guard var card = section.cards.first(where: { card in
                if case .task(let task) = card.content { return task.notebookID == notebookID.uuidString }
                return false
            }), case .task(var task) = card.content else { continue }
            task.conversationID = canonicalStableUUID(for: "session:\(sessionID)").uuidString
            card.content = .task(task)
            _ = try store.record(documentID: document.id, payload: .upsertCard(sectionID: section.id, card: card), actor: .init(kind: .system))
        }
    }
}
