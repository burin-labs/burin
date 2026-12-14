//
//  DayPlanPanelViewModel.swift
//  burin
//
//  Drives the SwiftUI day-plan sheet. Owns the mutable `DayPlan` the panel
//  renders, exposes reorder / remove / status / hand-off actions, and posts
//  encoded plan updates for the conversation manager to mirror into the active
//  agent session.
//

import Foundation
import Observation
import BurinCore

@MainActor
@Observable
final class DayPlanPanelViewModel {

    /// Current plan the panel renders. Optional so the panel can show a
    /// "loading…" affordance the first time the sheet opens before the
    /// live composer returns.
    var plan: DayPlan?

    /// Posts plan-related notifications. Defaults to the shared center;
    /// tests inject an isolated `NotificationCenter` so the suite can
    /// observe the hand-off without leaking into other targets.
    private let notificationCenter: NotificationCenter

    var projectRoot: String?

    /// The conversation this panel's plan belongs to. Every hand-off and edit
    /// is posted with it as the notification object, and each conversation
    /// observes only its own, so one window's "Hand to agent" never starts a
    /// plan in another window's conversation. Unbound, the panel posts nothing.
    @ObservationIgnored private(set) weak var conversation: AnyObject?

    var markdownPlan: MarkdownPlanDocument?

    var markdownText: String = ""

    var markdownRichness: MarkdownPlanRichness = .shovelReady

    var isInferringMarkdown = false

    var markdownProjection: MarkdownPlanProjection {
        MarkdownPlanParser.project(
            markdown: markdownText,
            title: markdownPlan?.title ?? plan?.objective ?? "Editable markdown plan",
            links: markdownPlan?.links ?? []
        )
    }

    /// Notification name posted from `handToAgent`. Stored on the view
    /// model so tests can override it when running against an isolated
    /// `NotificationCenter` instance.
    private let handOffNotification: Notification.Name

    private let markdownHandOffNotification: Notification.Name

    private let userEditNotification: Notification.Name

    private let markdownUserEditNotification: Notification.Name

    /// JSON encoder reused for the hand-off payload. Sorted keys keep
    /// the payload stable for snapshot-style assertions.
    private let encoder: JSONEncoder

    init(
        plan: DayPlan? = nil,
        projectRoot: String? = nil,
        notificationCenter: NotificationCenter = .default,
        handOffNotification: Notification.Name = .handDayPlanToAgent,
        markdownHandOffNotification: Notification.Name = .handMarkdownPlanToAgent,
        userEditNotification: Notification.Name = .dayPlanUserDidEdit,
        markdownUserEditNotification: Notification.Name = .markdownPlanUserDidEdit
    ) {
        self.plan = plan
        self.projectRoot = projectRoot
        self.notificationCenter = notificationCenter
        self.handOffNotification = handOffNotification
        self.markdownHandOffNotification = markdownHandOffNotification
        self.userEditNotification = userEditNotification
        self.markdownUserEditNotification = markdownUserEditNotification
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        if let plan {
            self.markdownText = MarkdownPlanParser.markdown(from: plan)
            self.markdownPlan = MarkdownPlanDocument(
                title: plan.objective.isEmpty ? "Day Plan" : plan.objective,
                bodyMarkdown: markdownText,
                richness: .shovelReady
            )
        }
    }

    // MARK: - Seeding

    /// Seed the panel with `plan` only when it has no plan yet. Lets the
    /// observer open the sheet repeatedly without overwriting the user's
    /// in-progress reorder/drop state.
    func seedIfEmpty(with plan: DayPlan) {
        guard self.plan == nil else { return }
        self.plan = plan
        guard markdownText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let markdown = MarkdownPlanParser.markdown(from: plan)
        let document = MarkdownPlanDocument(
            title: plan.objective.isEmpty ? "Day Plan" : plan.objective,
            bodyMarkdown: markdown,
            richness: .shovelReady
        )
        setMarkdownPlan(document, publishUserEdit: false)
    }

    func bind(to conversation: AnyObject) {
        self.conversation = conversation
    }

    func configure(projectRoot: String?) {
        let normalized = projectRoot?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.projectRoot = normalized?.isEmpty == false ? normalized : nil
    }

    func seedMarkdownIfEmpty(with document: MarkdownPlanDocument) {
        guard markdownText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        setMarkdownPlan(document, publishUserEdit: false)
    }

    func inferMarkdown(title: String, body: String = "") async {
        guard let projectRoot, !isInferringMarkdown else { return }
        isInferringMarkdown = true
        let links = MarkdownPlanLinkCatalog.candidates(projectRoot: projectRoot, limit: 20)
        let inferred = await MarkdownPlanLiveCompose.infer(
            projectRoot: projectRoot,
            title: title,
            body: body,
            richness: markdownRichness,
            links: links
        ) ?? MarkdownPlanLiveCompose.fallbackDocument(
            title: title,
            body: body,
            richness: markdownRichness,
            links: links
        )
        setMarkdownPlan(inferred, publishUserEdit: true)
        isInferringMarkdown = false
    }

    func markdownDidChange() {
        let trimmed = markdownText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            markdownPlan = nil
            return
        }
        let title = markdownProjection.title
        let document = (markdownPlan ?? MarkdownPlanDocument(
            title: title,
            bodyMarkdown: markdownText,
            richness: markdownRichness
        ))
        .updatingMarkdown(markdownText)
        var updated = document
        updated.title = title
        updated.richness = markdownRichness
        setMarkdownPlan(updated, publishUserEdit: true)
    }

    // MARK: - Mutation

    /// Reorder items in place. SwiftUI's `.onMove` hands us the canonical
    /// `(IndexSet, Int)` shape — apply it to a fresh items array and
    /// rebuild the plan since `DayPlan.items` is a `let` on the BurinCore
    /// type.
    func reorder(from source: IndexSet, to destination: Int) {
        guard let current = plan else { return }
        var items = current.items
        items.move(fromOffsets: source, toOffset: destination)
        setPlan(current.withItems(items), publishUserEdit: true)
    }

    /// Drop the item with `id`. No-op when the id is unknown so a
    /// stale "remove" tap from the UI can't crash the panel.
    func removeItem(id: String) {
        guard let current = plan else { return }
        guard let idx = current.items.firstIndex(where: { $0.id == id }) else { return }
        var items = current.items
        items.remove(at: idx)
        setPlan(current.withItems(items), publishUserEdit: true)
    }

    func setStatus(itemID: String, status: DayPlanStepStatus) {
        guard let current = plan else { return }
        var changed = false
        let items = current.items.map { item in
            guard item.id == itemID, item.status != status else { return item }
            changed = true
            return item.withStatus(status)
        }
        guard changed else { return }
        setPlan(current.withItems(items), publishUserEdit: true)
    }

    func applyExternalPlan(_ plan: DayPlan) {
        self.plan = plan
        if markdownPlan == nil {
            setMarkdownPlan(
                MarkdownPlanDocument(
                    title: plan.objective.isEmpty ? "Day Plan" : plan.objective,
                    bodyMarkdown: MarkdownPlanParser.markdown(from: plan),
                    richness: .shovelReady
                ),
                publishUserEdit: false
            )
        }
    }

    // MARK: - Hand-off

    /// Posts the encoded plan on `handOffNotification` so observers can pick
    /// it up without coupling this view model to any specific agent surface.
    /// Returns `false` when there's no plan or encoding fails — useful for
    /// testing and for the "Hand to agent" button's disabled binding.
    @discardableResult
    func handToAgent() -> Bool {
        guard let conversation else { return false }
        if !markdownText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let markdownPayload = encodedMarkdownPlanPayload() else { return false }
            notificationCenter.post(
                name: markdownHandOffNotification,
                object: conversation,
                userInfo: markdownPayload
            )
            return true
        }
        guard let plan else { return false }
        let payload: [String: Any]
        do {
            let data = try encoder.encode(plan)
            payload = ["plan": data]
        } catch {
            return false
        }
        notificationCenter.post(
            name: handOffNotification,
            object: conversation,
            userInfo: payload
        )
        return true
    }

    private func setPlan(_ plan: DayPlan, publishUserEdit: Bool) {
        self.plan = plan
        guard publishUserEdit, let conversation, let data = try? encoder.encode(plan) else { return }
        notificationCenter.post(
            name: userEditNotification,
            object: conversation,
            userInfo: ["plan": data]
        )
    }

    private func setMarkdownPlan(_ document: MarkdownPlanDocument, publishUserEdit: Bool) {
        markdownPlan = document
        markdownText = document.bodyMarkdown
        markdownRichness = document.richness
        persistMarkdownPlan(document)
        guard publishUserEdit, let conversation, let data = try? encoder.encode(document) else { return }
        notificationCenter.post(
            name: markdownUserEditNotification,
            object: conversation,
            userInfo: ["plan": data]
        )
    }

    private func encodedMarkdownPlanPayload() -> [String: Any]? {
        guard let document = currentMarkdownDocument() else { return nil }
        guard let data = try? encoder.encode(document) else { return nil }
        return ["plan": data]
    }

    private func currentMarkdownDocument() -> MarkdownPlanDocument? {
        let trimmed = markdownText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let projection = markdownProjection
        guard !projection.steps.isEmpty else { return nil }
        let base = markdownPlan ?? MarkdownPlanDocument(
            title: projection.title,
            bodyMarkdown: markdownText,
            richness: markdownRichness
        )
        var document = base.updatingMarkdown(markdownText)
        document.title = projection.title
        document.richness = markdownRichness
        markdownPlan = document
        persistMarkdownPlan(document)
        return document
    }

    private func persistMarkdownPlan(_ document: MarkdownPlanDocument) {
        guard let projectRoot else { return }
        try? MarkdownPlanStore(
            projectRoot: URL(fileURLWithPath: projectRoot, isDirectory: true)
        ).save(document)
    }
}
