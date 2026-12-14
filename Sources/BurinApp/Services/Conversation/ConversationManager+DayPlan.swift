import Foundation
import BurinCore

extension ConversationManager {

    func dayPlanLedgerItems(roots: [String] = [], limit: Int = 12) -> [DayPlanLedgerItem] {
        let conversationItems: [DayPlanLedgerItem]
        if let activeItems = activeDayPlanLedgerItems(limit: limit), !activeItems.isEmpty {
            conversationItems = activeItems
        } else if let plannerPlan = openPlannerPlan() {
            conversationItems = plannerPlan.tasks.prefix(limit).enumerated().map { offset, task in
                DayPlanLedgerItem(
                    id: "planner-\(offset + 1)",
                    title: task,
                    scope: plannerPlan.targets.joined(separator: ", ").trimmedNonEmpty,
                    kind: "planner_task",
                    summary: plannerPlan.direction.trimmedNonEmpty
                )
            }
        } else {
            conversationItems = []
        }

        let remaining = limit - conversationItems.count
        guard remaining > 0, !roots.isEmpty else { return Array(conversationItems.prefix(limit)) }
        return conversationItems + taskState.dayPlanLedgerItems(roots: roots, limit: remaining)
    }

    /// Observe the Day Plan panel's "Hand to agent" hand-off. The panel posts
    /// the composed `DayPlan` as JSON on `.handDayPlanToAgent`; we decode it,
    /// file it as a session-scoped `day_plan` reminder, and start an agent
    /// loop seeded with that plan so it rides every turn of the run.
    /// Idempotent (tears down a stale observer before re-registering),
    /// mirroring the other `startObserving…` registrations called from `init`.
    func startObservingDayPlanHandoff() {
        if let token = dayPlanHandoffObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        let token = NotificationCenter.default.addObserver(
            forName: .handDayPlanToAgent,
            object: self,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let data = notification.userInfo?["plan"] as? Data,
                  let plan = Self.decodeHandoffPlan(data) else {
                return
            }
            // `queue: .main` delivers on the main run loop, which is the
            // MainActor's executor, so assuming isolation here is sound.
            MainActor.assumeIsolated {
                self.startDayPlanAgentLoop(plan)
            }
        }
        dayPlanHandoffObserverToken = token
    }

    func startObservingDayPlanEdits() {
        if let token = dayPlanEditObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        let token = NotificationCenter.default.addObserver(
            forName: .dayPlanUserDidEdit,
            object: self,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let data = notification.userInfo?["plan"] as? Data,
                  let plan = Self.decodeHandoffPlan(data) else {
                return
            }
            MainActor.assumeIsolated {
                guard self.activeDayPlan != nil else { return }
                self.replaceActiveDayPlan(plan, sendReminder: true, broadcast: true)
            }
        }
        dayPlanEditObserverToken = token
    }

    /// Seed an agent loop from a composed day plan. The plan rides every turn
    /// as a dedupe-tagged, session-scoped, compaction-surviving reminder
    /// (`DayPlanReminder` → `transcript.inject_reminder` via the loop's
    /// `preSessionReminders`), and the objective enters the transcript as the
    /// initiating user turn. No-ops on an empty plan or with no provider.
    func startDayPlanAgentLoop(_ plan: DayPlan) {
        // Mutually exclusive with a normal run. ConversationManager is
        // @MainActor, so this is logical reentrancy rather than a memory race:
        // a second runAgentLoop would interleave at every `await` and both
        // invocations would clobber shared run state (activeVMBridge /
        // currentACPSessionId), so a hand-off fired while a turn is in flight
        // is dropped rather than corrupting the active run.
        guard !plan.items.isEmpty, provider != nil, !isProcessing else { return }

        let objective = plan.objective.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = objective.isEmpty
            ? "Work through the active day plan, top to bottom, one item at a time."
            : "Work through the active day plan toward this objective: \(objective)"
        var entry = ChatEntry(kind: .userMessage, text: prompt)
        entry.origin = .ideUser
        entry.stream = .conversation
        tree.append(entry: entry, parentId: nil)

        activeMarkdownPlan = nil
        replaceActiveDayPlan(plan, sendReminder: false, broadcast: true)
        let reminder = DayPlanReminder.reminderSpec(plan)
        // Own the run the same way beginMessageExecution does: flip the
        // processing flags and keep the loop in `agentTask` so it is
        // cancellable and so the guard above blocks a concurrent start.
        runtimeState.activeExecutionState = .localStarting
        executionGeneration = UUID()
        acceptAssistantTurn(task: entry.text)
        activeExecutionRequestIDs = [entry.id]
        let ownerGeneration = executionGeneration
        isProcessing = true
        isCancelling = false
        agentTask = Task {
            await self.runAgentLoop(preSessionReminders: [reminder])
            guard ownerGeneration == executionGeneration else { return }
            isProcessing = false
            isCancelling = false
        }
    }

    @discardableResult
    func applyDayPlanStatusUpdate(from emittedPlan: [String: Any]) -> Bool {
        guard activeDayPlan != nil,
              let value = ACPValue(jsonObject: emittedPlan) else {
            return false
        }
        let updates = DayPlanReminder.statusUpdates(from: value)
        guard !updates.isEmpty,
              let current = activeDayPlan,
              let updated = current.applyingStatusUpdates(updates) else {
            return false
        }
        replaceActiveDayPlan(updated, sendReminder: true, broadcast: true)
        return true
    }

    func replaceActiveDayPlan(_ plan: DayPlan, sendReminder: Bool, broadcast: Bool) {
        activeDayPlan = plan
        if sendReminder {
            activeVMBridge?.sendReminder(spec: DayPlanReminder.reminderSpec(plan))
        }
        guard broadcast, let data = Self.encodePlan(plan) else { return }
        NotificationCenter.default.post(
            name: .dayPlanStateDidChange,
            object: self,
            userInfo: ["plan": data]
        )
    }

    /// Decode the JSON `DayPlan` payload the panel posts. `DayPlanPanelViewModel`
    /// encodes with an ISO-8601 date strategy, so decode the same way.
    nonisolated static func decodeHandoffPlan(_ data: Data) -> DayPlan? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DayPlan.self, from: data)
    }

    nonisolated static func encodePlan(_ plan: DayPlan) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(plan)
    }

    private func activeDayPlanLedgerItems(limit: Int) -> [DayPlanLedgerItem]? {
        guard let activeDayPlan else { return nil }
        return activeDayPlan.items
            .filter { $0.status != .completed && $0.status != .cancelled }
            .prefix(limit)
            .map { item in
                DayPlanLedgerItem(
                    id: item.id,
                    title: item.summary.isEmpty ? item.id : item.summary,
                    scope: item.root.lastPathComponent.trimmedNonEmpty ?? item.root.path,
                    kind: "active_day_plan_item",
                    summary: activePlanItemSummary(item)
                )
            }
    }

    private func openPlannerPlan() -> PlannerPlan? {
        return entries.reversed().lazy.compactMap { entry -> PlannerPlan? in
            guard entry.kind == .plannerPlan,
                  entry.toolResult != "approved",
                  entry.toolResult != "discarded" else {
                return nil
            }
            return PlannerPlanParser.parse(entry.text)
        }.first
    }

    private func activePlanItemSummary(_ item: DayPlanItem) -> String {
        var parts = [
            "status=\(item.status.rawValue)",
            "risk=\(item.riskClass.rawValue)",
            "cost=\(item.estimatedCostClass.rawValue)"
        ]
        if !item.fileScope.isEmpty {
            parts.append("files=\(item.fileScope.joined(separator: ", "))")
        }
        if !item.dependencies.isEmpty {
            parts.append("deps=\(item.dependencies.joined(separator: ", "))")
        }
        return parts.joined(separator: "; ")
    }
}
