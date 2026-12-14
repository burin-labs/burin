import Foundation

extension ConversationManager {
    struct ReadyProjectPrompt {
        let id: UUID
        let text: String
        let projectRoot: String
        let generation: UUID
    }

    var hasDeferredProjectPrompt: Bool { deferredProjectPromptID != nil }

    @discardableResult
    func reserveProjectPrompt() -> UUID {
        if let deferredProjectPromptID { return deferredProjectPromptID }
        let id = UUID()
        deferredProjectPromptID = id
        return id
    }

    func claimProjectPrompt(_ id: UUID) -> Bool {
        guard deferredProjectPromptID == id else { return false }
        deferredProjectPromptID = nil
        readyProjectPrompt = nil
        return true
    }

    @discardableResult
    func prepareProjectPromptDelivery(_ text: String, reservation: UUID) -> Bool {
        guard deferredProjectPromptID == reservation, openingWorkspace == nil else { return false }
        if let ready = readyProjectPrompt, ownsReadyProjectPrompt(ready) { return false }
        readyProjectPrompt = ReadyProjectPrompt(
            id: reservation, text: text, projectRoot: projectRoot, generation: executionGeneration
        )
        return true
    }

    func preservesReadyProjectPrompt(against action: SystemIntegrationAction) -> Bool {
        guard let ready = readyProjectPrompt, ownsReadyProjectPrompt(ready) else { return false }
        return action.requestedProjectPath == ready.projectRoot
    }

    private func ownsReadyProjectPrompt(_ ready: ReadyProjectPrompt) -> Bool {
        ready.projectRoot == projectRoot && ready.generation == executionGeneration && deferredProjectPromptID == ready.id
    }

    func takeReadyProjectPrompt(expectedID: UUID? = nil) -> String? {
        guard let ready = readyProjectPrompt, expectedID == nil || expectedID == ready.id else { return nil }
        guard openingWorkspace == nil, ownsReadyProjectPrompt(ready) else {
            readyProjectPrompt = nil
            if deferredProjectPromptID == ready.id { deferredProjectPromptID = nil }
            return nil
        }
        guard claimProjectPrompt(ready.id) else { return nil }
        return ready.text
    }

    func deferPromptForOpeningWorkspace(_ prompt: String) -> Bool {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let workspace = openingWorkspace, !text.isEmpty, !isProcessing,
              !hasDeferredProjectPrompt else { return false }
        reserveProjectPrompt()
        pendingSystemIntegrationAction = PendingSystemIntegrationAction(
            action: .runAgentTask(prompt: text, projectPath: workspace.primary.path, access: assistantAccess),
            generation: executionGeneration
        )
        return true
    }
}
