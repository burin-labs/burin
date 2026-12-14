import Foundation
import BurinCore

extension ConversationManager {
    func startObservingMarkdownPlanHandoff() {
        if let token = markdownPlanHandoffObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        let token = NotificationCenter.default.addObserver(
            forName: .handMarkdownPlanToAgent,
            object: self,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let data = notification.userInfo?["plan"] as? Data,
                  let plan = Self.decodeMarkdownPlan(data) else {
                return
            }
            MainActor.assumeIsolated {
                self.startMarkdownPlanAgentLoop(plan)
            }
        }
        markdownPlanHandoffObserverToken = token
    }

    func startObservingMarkdownPlanEdits() {
        if let token = markdownPlanEditObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        let token = NotificationCenter.default.addObserver(
            forName: .markdownPlanUserDidEdit,
            object: self,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let data = notification.userInfo?["plan"] as? Data,
                  let plan = Self.decodeMarkdownPlan(data) else {
                return
            }
            MainActor.assumeIsolated {
                guard self.activeMarkdownPlan != nil else { return }
                self.replaceActiveMarkdownPlan(plan, sendReminder: true)
            }
        }
        markdownPlanEditObserverToken = token
    }

    func startMarkdownPlanAgentLoop(_ plan: MarkdownPlanDocument) {
        let projection = MarkdownPlanParser.project(
            markdown: plan.bodyMarkdown,
            title: plan.title,
            links: plan.links
        )
        guard !projection.steps.isEmpty, provider != nil, !isProcessing else { return }

        var entry = ChatEntry(
            kind: .userMessage,
            text: MarkdownPlanReminder.executionPrompt(plan)
        )
        entry.origin = .ideUser
        entry.stream = .conversation
        tree.append(entry: entry, parentId: nil)

        activeDayPlan = nil
        replaceActiveMarkdownPlan(plan, sendReminder: false)
        let reminder = MarkdownPlanReminder.reminderSpec(plan)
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

    func replaceActiveMarkdownPlan(_ plan: MarkdownPlanDocument, sendReminder: Bool) {
        activeMarkdownPlan = plan
        if sendReminder {
            activeVMBridge?.sendReminder(spec: MarkdownPlanReminder.reminderSpec(plan))
        }
    }

    nonisolated static func decodeMarkdownPlan(_ data: Data) -> MarkdownPlanDocument? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MarkdownPlanDocument.self, from: data)
    }
}
