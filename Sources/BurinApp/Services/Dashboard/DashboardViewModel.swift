//
//  DashboardViewModel.swift
//  burin
//

import Foundation
import BurinServices
import CanvasCore
import CollaborationEngine
import BurinCore

struct DashboardSectionDefinition: Equatable, Identifiable {
    let id: String
    let title: String
    let emptyTitle: String
    let emptyActionTitle: String?
    let preferredCardKind: DashboardEditableCardKind?
}

enum DashboardEditableCardKind: String, CaseIterable, Equatable, Identifiable {
    case task
    case inbox
    case job
    case info
    case widget

    var id: String { rawValue }

    var title: String {
        switch self {
        case .task: return String(localized: "Task")
        case .inbox: return String(localized: "Inbox")
        case .job: return String(localized: "Job")
        case .info: return String(localized: "Info")
        case .widget: return String(localized: "Widget")
        }
    }

    var defaultSectionID: String {
        switch self {
        case .task: return DashboardHomeDefaults.tasksSectionID
        case .inbox: return DashboardHomeDefaults.startSectionID
        case .job: return DashboardHomeDefaults.jobsSectionID
        case .info: return DashboardHomeDefaults.infoSectionID
        case .widget: return DashboardHomeDefaults.widgetsSectionID
        }
    }
}

struct DashboardCardDraft: Equatable, Identifiable {
    var id = UUID()
    var sectionID: String
    var cardID: String?
    var kind: DashboardEditableCardKind
    var title = ""
    var summary = ""
    var body = ""
    var detailURL = ""
    var priority: DashboardPriority = .normal
    var taskStatus: DashboardTaskStatus = .todo
    var inboxSource: DashboardInboxSource = .local
    var inboxFeedOrigin: DashboardInboxFeedOrigin = .localFixture
    var inboxState: DashboardInboxState = .new
    var inboxWhyItMatters = ""
    var inboxSuggestedAction = ""
    var inboxConfidence = ""
    var jobStatus: DashboardJobStatus = .unknown
    var widgetID = ""
    var widgetVersion = "1.0.0"
    var widgetHTML = ""
    var widgetFallback = ""
    var widgetAllowsHostBridge = false

    var isEditing: Bool { cardID != nil }
}

struct DashboardChatTaskRequest: Equatable {
    var title: String
    var summary: String?
    var conversationID: String?
    var workflowID: String?
    var runIDs: [String]
    var githubRefs: [DashboardExternalRef]
    var slackRefs: [DashboardExternalRef]
    var widgetRefs: [DashboardWidgetRef]

    init(
        title: String,
        summary: String? = nil,
        conversationID: String? = nil,
        workflowID: String? = nil,
        runIDs: [String] = [],
        githubRefs: [DashboardExternalRef] = [],
        slackRefs: [DashboardExternalRef] = [],
        widgetRefs: [DashboardWidgetRef] = []
    ) {
        self.title = title
        self.summary = summary
        self.conversationID = conversationID
        self.workflowID = workflowID
        self.runIDs = runIDs
        self.githubRefs = githubRefs
        self.slackRefs = slackRefs
        self.widgetRefs = widgetRefs
    }
}

struct DashboardTaskCanvasMatch {
    var sectionID: String
    var card: DashboardCard
    var task: TaskCard
}

enum DashboardHomeDefaults {
    static let documentID = DashboardDefaults.documentID
    static let startSectionID = DashboardDefaults.startSectionID
    static let tasksSectionID = DashboardDefaults.tasksSectionID
    static let jobsSectionID = DashboardDefaults.jobsSectionID
    static let bulletinsSectionID = DashboardDefaults.bulletinsSectionID
    static let infoSectionID = DashboardDefaults.infoSectionID
    static let widgetsSectionID = DashboardDefaults.widgetsSectionID

    static let sections: [DashboardSectionDefinition] = [
        DashboardSectionDefinition(
            id: startSectionID,
            title: "Start My Day",
            emptyTitle: "No inbox items",
            emptyActionTitle: "Add Inbox Item",
            preferredCardKind: .inbox
        ),
        DashboardSectionDefinition(
            id: tasksSectionID,
            title: "Tasks",
            emptyTitle: "No tasks",
            emptyActionTitle: "Add Task",
            preferredCardKind: .task
        ),
        DashboardSectionDefinition(
            id: jobsSectionID,
            title: "Jobs",
            emptyTitle: "No jobs",
            emptyActionTitle: "Add Job",
            preferredCardKind: .job
        ),
        DashboardSectionDefinition(
            id: bulletinsSectionID,
            title: "Profile Bulletins",
            emptyTitle: "No profile bulletins",
            emptyActionTitle: nil,
            preferredCardKind: nil
        ),
        DashboardSectionDefinition(
            id: infoSectionID,
            title: "Info",
            emptyTitle: "No info cards",
            emptyActionTitle: "Add Info",
            preferredCardKind: .info
        ),
        DashboardSectionDefinition(
            id: widgetsSectionID,
            title: "Widgets / Pinned Artifacts",
            emptyTitle: "No pinned artifacts",
            emptyActionTitle: "Add Widget",
            preferredCardKind: .widget
        )
    ]

    static func sectionDefinition(for id: String) -> DashboardSectionDefinition? {
        sections.first { $0.id == id }
    }

    static func defaultDocument(now: Date) -> DashboardDocument {
        DashboardDefaults.defaultDocument(now: now)
    }
}

@MainActor
final class DashboardViewModel: ObservableObject {
    typealias StoreFactory = (String) throws -> DashboardStore
    typealias CanvasStoreFactory = (String) -> CanvasStore
    typealias MemoryStoreFactory = (String) -> any ProjectMemoryStoring
    static let defaultInboxSnoozeInterval: TimeInterval = 86_400

    @Published private(set) var document: DashboardDocument?
    @Published private(set) var diagnostics: [DashboardStoreDiagnostic] = []
    @Published var errorMessage: String?

    var projectRoot: String?
    var store: DashboardStore?
    let clock: () -> Date
    let featureFlags: FeatureFlags
    let idGenerator: () -> String
    private let storeFactory: StoreFactory
    let canvasStoreFactory: CanvasStoreFactory
    let memoryStoreFactory: MemoryStoreFactory
    // `nonisolated(unsafe)`: written only on the main actor; also read in
    // `deinit`, which has exclusive access to the dying instance.
    private nonisolated(unsafe) var dashboardChangeObserver: NSObjectProtocol?

    init(
        featureFlags: FeatureFlags = .shared,
        clock: @escaping () -> Date = { Date() },
        idGenerator: @escaping () -> String = { UUID().uuidString },
        storeFactory: @escaping StoreFactory = { try DashboardStore(projectRoot: $0) },
        canvasStoreFactory: @escaping CanvasStoreFactory = {
            CanvasStore(projectRoot: $0, siteId: SiteID.generate())
        },
        memoryStoreFactory: @escaping MemoryStoreFactory = { ProjectMemoryClient(projectRoot: $0) }
    ) {
        self.featureFlags = featureFlags
        self.clock = clock
        self.idGenerator = idGenerator
        self.storeFactory = storeFactory
        self.canvasStoreFactory = canvasStoreFactory
        self.memoryStoreFactory = memoryStoreFactory
        dashboardChangeObserver = NotificationCenter.default.addObserver(
            forName: DashboardNotifications.didChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Extract the Sendable payload in the nonisolated observer block;
            // the Notification itself is not Sendable and must not cross onto
            // the main actor.
            let changedRoot = notification.userInfo?[DashboardNotifications.projectRootKey] as? String
            Task { @MainActor [weak self] in
                guard let self, let changedRoot, changedRoot == self.projectRoot else {
                    return
                }
                self.reload()
            }
        }
    }

    // Plain (nonisolated) deinit on purpose: an `isolated`-annotated deinit aborts on
    // pre-macOS-26 Swift runtimes when the last release happens in a
    // synchronous context (swiftlang/swift#85663). NotificationCenter
    // observer removal is thread-safe.
    deinit {
        if let dashboardChangeObserver {
            NotificationCenter.default.removeObserver(dashboardChangeObserver)
        }
    }

    var sections: [DashboardSection] {
        document?.sections ?? []
    }

    func configure(projectRoot: String?) {
        guard self.projectRoot != projectRoot else {
            if document == nil, projectRoot != nil {
                reload()
            }
            return
        }

        self.projectRoot = projectRoot
        document = nil
        diagnostics = []
        errorMessage = nil

        guard let projectRoot else {
            store = nil
            return
        }

        do {
            store = try storeFactory(projectRoot)
            reload()
        } catch {
            store = nil
            capture(error)
        }
    }

    func reload() {
        guard let store else { return }
        let result = store.load()
        diagnostics = result.diagnostics

        if let loaded = result.document {
            document = loaded
        } else {
            seedDefaultDocument(store: store)
        }
    }

    func makeCreateDraft(kind: DashboardEditableCardKind, sectionID: String? = nil) -> DashboardCardDraft {
        DashboardCardDraft(sectionID: sectionID ?? kind.defaultSectionID, kind: kind)
    }

    func makeEditDraft(sectionID: String, card: DashboardCard) -> DashboardCardDraft? {
        var draft = DashboardCardDraft(sectionID: sectionID, cardID: card.id, kind: .info)
        switch card.content {
        case .task(let task):
            draft.kind = .task
            draft.title = task.title
            draft.summary = task.summary ?? ""
            draft.priority = task.priority
            draft.taskStatus = task.status
        case .inbox(let inbox):
            draft.kind = .inbox
            draft.summary = inbox.summary
            draft.priority = inbox.priority
            draft.inboxSource = inbox.source
            draft.inboxFeedOrigin = inbox.feedOrigin
            draft.inboxState = inbox.state
            draft.inboxWhyItMatters = inbox.whyItMatters ?? ""
            draft.inboxSuggestedAction = inbox.suggestedAction ?? ""
            draft.inboxConfidence = inbox.confidence.map { String(format: "%.2f", $0) } ?? ""
        case .job(let job):
            draft.kind = .job
            draft.title = job.title
            draft.summary = job.summary ?? ""
            draft.jobStatus = job.status
        case .info(let info):
            draft.kind = .info
            draft.title = info.title
            draft.body = info.body
            draft.detailURL = info.detailURL ?? ""
        case .bulletin:
            return nil
        }
        if let widgetRef = card.widgetRefs.first, widgetRef.kind == .web,
           let store, let manifest = try? Self.loadWidgetManifest(store: store, widgetID: widgetRef.id) {
            draft.kind = .widget
            draft.title = manifest.title
            draft.summary = manifest.summary
            draft.widgetID = manifest.widgetID
            draft.widgetVersion = manifest.version
            if case .inlineHTML(let html) = manifest.source { draft.widgetHTML = html }
            draft.widgetFallback = manifest.fallback.plainText
            draft.widgetAllowsHostBridge = manifest.capabilities.contains(.hostBridge)
        }
        return draft
    }

    @discardableResult
    func save(_ draft: DashboardCardDraft) -> Bool {
        if let validationError = validationError(for: draft) {
            errorMessage = validationError
            return false
        }
        guard let store, let document else { return false }
        guard document.sections.contains(where: { $0.id == draft.sectionID }) else {
            errorMessage = String(localized: "Dashboard section is missing.")
            return false
        }

        let now = clock()
        let existingCard = draft.cardID.flatMap { cardMatching(sectionID: draft.sectionID, cardID: $0) }
        let cardID = existingCard?.id ?? idGenerator()
        var content = cardContent(from: draft, existingCard: existingCard)
        var createdCanvasID: String?
        if draft.kind == .task, existingCard == nil {
            guard case .task(var task) = content else { return false }
            guard let canvas = createTaskCanvas(for: task, cardID: cardID) else { return false }
            task.canvasID = canvas.id
            createdCanvasID = canvas.id
            content = .task(task)
        }
        let widgetRefs: [DashboardWidgetRef]
        if draft.kind == .widget {
            do {
                widgetRefs = [try persistWidgetManifest(draft: draft, store: store, now: now)]
            } catch {
                capture(error)
                return false
            }
        } else {
            widgetRefs = existingCard?.widgetRefs ?? []
        }
        let dashboardCard = DashboardCard(
            id: cardID,
            createdAt: existingCard?.createdAt ?? now,
            updatedAt: now,
            provenance: existingCard?.provenance ?? DashboardProvenance(
                source: .human,
                summary: "Edited in Burin Home"
            ),
            sourceLinks: existingCard?.sourceLinks ?? [],
            widgetRefs: widgetRefs,
            content: content
        )

        let saved = record(store: store, payload: .upsertCard(sectionID: draft.sectionID, card: dashboardCard))
        if !saved, let createdCanvasID, let projectRoot {
            canvasStoreFactory(projectRoot).deleteCanvas(canvasId: createdCanvasID)
        }
        return saved
    }

    @discardableResult
    func ensureTaskCanvas(sectionID: String, cardID: String) -> CanvasDocumentData? {
        guard var card = cardMatching(sectionID: sectionID, cardID: cardID),
              case .task(var task) = card.content else {
            return nil
        }
        guard let root = projectRoot else { return nil }
        let canvasStore = canvasStoreFactory(root)
        if let canvasID = task.canvasID,
           let canvas = canvasStore.load(canvasId: canvasID) {
            return canvas
        }

        guard let canvas = createTaskCanvas(for: task, cardID: card.id) else { return nil }
        task.canvasID = canvas.id
        card.content = .task(task)
        card.updatedAt = clock()
        guard let store, record(store: store, payload: .upsertCard(sectionID: sectionID, card: card)) else {
            canvasStore.deleteCanvas(canvasId: canvas.id)
            return nil
        }
        return canvas
    }

    func taskCard(forCanvasID canvasID: String) -> DashboardTaskCanvasMatch? {
        guard let document else { return nil }
        for section in document.sections {
            if let card = section.cards.first(where: { card in
                guard case .task(let task) = card.content else { return false }
                return task.canvasID == canvasID
            }),
               case .task(let task) = card.content {
                return DashboardTaskCanvasMatch(sectionID: section.id, card: card, task: task)
            }
        }
        return nil
    }

    @discardableResult
    func associateTaskConversation(canvasID: String, conversationID: String) -> DashboardCard? {
        guard let match = taskCard(forCanvasID: canvasID) else { return nil }
        guard var card = cardMatching(sectionID: match.sectionID, cardID: match.card.id),
              case .task(var task) = card.content else {
            return nil
        }
        guard task.conversationID != conversationID else { return card }
        task.conversationID = conversationID
        card.content = .task(task)
        card.updatedAt = clock()
        guard let store, record(store: store, payload: .upsertCard(sectionID: match.sectionID, card: card)) else {
            return nil
        }
        return cardMatching(sectionID: match.sectionID, cardID: card.id)
    }

    @discardableResult
    func deleteCard(sectionID: String, cardID: String) -> Bool {
        guard let store else { return false }
        return record(store: store, payload: .removeCard(sectionID: sectionID, cardID: cardID))
    }

    @discardableResult
    func updateTaskStatus(sectionID: String, cardID: String, status: DashboardTaskStatus) -> Bool {
        updateCard(sectionID: sectionID, cardID: cardID) { card in
            guard case .task(var task) = card.content else { return false }
            task.status = status
            card.content = .task(task)
            return true
        }
    }

    @discardableResult
    func updateJobStatus(sectionID: String, cardID: String, status: DashboardJobStatus) -> Bool {
        updateCard(sectionID: sectionID, cardID: cardID) { card in
            guard case .job(var job) = card.content else { return false }
            job.status = status
            card.content = .job(job)
            return true
        }
    }

    func validationError(for draft: DashboardCardDraft) -> String? {
        switch draft.kind {
        case .task:
            return draft.title.trimmedForDashboard.isEmpty ? "Task title is required." : nil
        case .inbox:
            if draft.summary.trimmedForDashboard.isEmpty { return "Inbox summary is required." }
            if let confidenceError = confidenceValidationError(draft.inboxConfidence) {
                return confidenceError
            }
            return nil
        case .job:
            return draft.title.trimmedForDashboard.isEmpty ? "Job title is required." : nil
        case .info:
            if draft.title.trimmedForDashboard.isEmpty { return "Info title is required." }
            return draft.body.trimmedForDashboard.isEmpty ? "Info body is required." : nil
        case .widget:
            if draft.title.trimmedForDashboard.isEmpty { return "Widget title is required." }
            if draft.summary.trimmedForDashboard.isEmpty { return "Widget summary is required (shown to agents)." }
            let widgetID = draft.widgetID.trimmedForDashboard
            if widgetID.isEmpty { return "Widget id is required." }
            if widgetID.range(of: DashboardWidgetManifest.widgetIDPattern, options: .regularExpression) == nil {
                return "Widget id must match \(DashboardWidgetManifest.widgetIDPattern)."
            }
            if draft.widgetHTML.trimmedForDashboard.isEmpty { return "Widget HTML body is required." }
            if draft.widgetFallback.trimmedForDashboard.isEmpty { return "Widget fallback text is required." }
            return nil
        }
    }

    private func seedDefaultDocument(store: DashboardStore) {
        do {
            let now = clock()
            document = try store.replaceDocument(
                DashboardHomeDefaults.defaultDocument(now: now),
                actor: humanActor,
                occurredAt: now
            )
            diagnostics = []
        } catch {
            capture(error)
        }
    }

    private func updateCard(
        sectionID: String,
        cardID: String,
        mutate: (inout DashboardCard) -> Bool
    ) -> Bool {
        guard let store, var card = cardMatching(sectionID: sectionID, cardID: cardID) else { return false }
        guard mutate(&card) else { return false }
        card.updatedAt = clock()
        return record(store: store, payload: .upsertCard(sectionID: sectionID, card: card))
    }

    func record(store: DashboardStore, payload: DashboardEventPayload) -> Bool {
        guard let document else { return false }
        do {
            self.document = try store.record(
                documentID: document.id,
                payload: payload,
                actor: humanActor,
                occurredAt: clock()
            )
            errorMessage = nil
            return true
        } catch {
            capture(error)
            return false
        }
    }

    func cardMatching(sectionID: String, cardID: String) -> DashboardCard? {
        document?
            .sections
            .first { $0.id == sectionID }?
            .cards
            .first { $0.id == cardID }
    }

    private func cardContent(from draft: DashboardCardDraft, existingCard: DashboardCard?) -> DashboardCardContent {
        switch draft.kind {
        case .task:
            let existingTask = existingCard?.taskContent
            return .task(TaskCard(
                title: draft.title.trimmedForDashboard,
                summary: draft.summary.nilIfBlankForDashboard,
                status: draft.taskStatus,
                priority: draft.priority,
                dueAt: existingTask?.dueAt,
                canvasID: existingTask?.canvasID,
                conversationID: existingTask?.conversationID,
                workflowID: existingTask?.workflowID,
                runIDs: existingTask?.runIDs ?? [],
                githubRefs: existingTask?.githubRefs ?? [],
                slackRefs: existingTask?.slackRefs ?? [],
                widgetRefs: existingTask?.widgetRefs ?? []
            ))
        case .inbox:
            let existingInbox = existingCard?.inboxContent
            return .inbox(InboxCard(
                source: draft.inboxSource,
                feedOrigin: draft.inboxFeedOrigin,
                priority: draft.priority,
                summary: draft.summary.trimmedForDashboard,
                whyItMatters: draft.inboxWhyItMatters.nilIfBlankForDashboard,
                suggestedAction: draft.inboxSuggestedAction.nilIfBlankForDashboard,
                confidence: parsedConfidence(draft.inboxConfidence),
                proposedActions: existingInbox?.proposedActions ?? [],
                relatedRefs: existingInbox?.relatedRefs ?? [],
                state: draft.inboxState
            ))
        case .job:
            return .job(JobCard(
                title: draft.title.trimmedForDashboard,
                summary: draft.summary.nilIfBlankForDashboard,
                status: draft.jobStatus
            ))
        case .info:
            return .info(InfoCard(
                title: draft.title.trimmedForDashboard,
                body: draft.body.trimmedForDashboard,
                detailURL: draft.detailURL.nilIfBlankForDashboard
            ))
        case .widget:
            return .info(InfoCard(
                title: draft.title.trimmedForDashboard,
                body: draft.summary.trimmedForDashboard
            ))
        }
    }

    private var humanActor: DashboardEventActor {
        DashboardEventActor(kind: .human)
    }

    func createTaskCanvas(for task: TaskCard, cardID: String) -> CanvasDocumentData? {
        createTaskCanvas(for: task, cardID: cardID, sourceLinks: [], relatedRefs: [])
    }

    func createTaskCanvas(
        for task: TaskCard,
        cardID: String,
        sourceLinks: [DashboardExternalRef],
        relatedRefs: [DashboardRelatedRef]
    ) -> CanvasDocumentData? {
        guard let root = projectRoot else { return nil }
        let canvasStore = canvasStoreFactory(root)
        var document = canvasStore.createCanvas(
            name: "Task: \(task.title)",
            associatedPath: ".burin/home/tasks/\(cardID)"
        )
        var linkedTask = task
        linkedTask.canvasID = document.id
        DashboardTaskCanvasTemplate.apply(
            to: &document,
            task: linkedTask,
            cardID: cardID,
            sourceLinks: sourceLinks,
            relatedRefs: relatedRefs
        )
        canvasStore.updateDocument(document)
        canvasStore.save(canvasId: document.id)
        return document
    }

    func capture(_ error: Error) {
        errorMessage = error.localizedDescription
    }
}

private extension DashboardCard {
    var taskContent: TaskCard? {
        guard case .task(let task) = content else { return nil }
        return task
    }

    var inboxContent: InboxCard? {
        guard case .inbox(let inbox) = content else { return nil }
        return inbox
    }
}

extension String {
    var trimmedForDashboard: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var nilIfBlankForDashboard: String? { trimmedNonEmpty }
}

extension Array where Element == String {
    var nonBlankDashboardValues: [String] {
        compactMap(\.nilIfBlankForDashboard)
    }

    var deduplicatedDashboardValues: [String] {
        var seen: Set<String> = []
        return filter { seen.insert($0).inserted }
    }
}

extension Array where Element == DashboardExternalRef {
    var deduplicatedDashboardRefs: [DashboardExternalRef] {
        var seen: Set<String> = []
        return filter { seen.insert($0.id).inserted }
    }

    func refs(ofKind kind: DashboardExternalRefKind) -> [DashboardExternalRef] {
        filter { $0.kind == kind }.deduplicatedDashboardRefs
    }
}

extension Array where Element == DashboardWidgetRef {
    var deduplicatedDashboardWidgetRefs: [DashboardWidgetRef] {
        var seen: Set<String> = []
        return filter { seen.insert($0.id).inserted }
    }
}
