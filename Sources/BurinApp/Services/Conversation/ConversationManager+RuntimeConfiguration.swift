import BurinCore
import Foundation

extension ConversationManager {
    /// Makes the current local run steerable only while its prompt is on the
    /// wire and the agent advertised mid-turn steering.
    func markLocalExecutionReady(using bridge: HarnVMBridge) {
        guard isProcessing,
              !isCancelling,
              runtimeState.activeExecutionState == .localStarting,
              activeVMBridge === bridge,
              bridge.isPromptRequestPending,
              bridge.promptDeliveryCapability.supportsSteer
        else { return }
        runtimeState.activeExecutionState = .local
    }

    func closeSteeringWindowIfCurrent(_ vmBridge: HarnVMBridge) {
        guard isProcessing, !isCancelling, activeVMBridge === vmBridge else { return }
        runtimeState.activeExecutionState = .localStarting
    }

    func reportNaturalTurnWarning(_ end: HarnNaturalTurnEnd, delegate: IDEAgentDelegate) {
        switch end {
        case .unchecked: delegate.noteUncheckedFinish()
        case .unverified(let notice): delegate.agentDidReceiveWarning(notice)
        case .completed, .notFinished: break
        }
    }

    static func hasNotebookIntent(_ content: [HarnValue]?) -> Bool {
        content?.contains { block in
            block.asDict?["resource"]?.asDict?["mimeType"]?.asString == "application/vnd.burin.work-intent+json"
        } == true
    }

    func publishNotebookRecap(_ recap: HarnSessionRecapSnapshot?) {
        guard let recap else { return }
        CompanionBridge.shared.publishRecap(recap, for: self)
    }

    /// A plan or blocking question is a meaningful drawing milestone. Query
    /// the journal once at that event, never on a timer or every tool update.
    func requestNotebookMilestone() {
        guard let bridge = activeVMBridge, let sessionID = bridge.sessionId,
              Self.hasNotebookIntent(entries.last(where: { $0.kind == .userMessage })?.userTurnContent?.blocks.map(HarnValue.fromACPValue)) else { return }
        let generation = executionGeneration
        let root = companionTarget.projectID
        notebookMilestoneTask?.cancel()
        notebookMilestoneTask = Task { [weak self] in
            // ACP serializes ordinary queries behind the active prompt. Read
            // the same canonical journal through its independent reader so a
            // blocking question cannot turn the recap deadline into a stop.
            guard let client = try? await CompanionWorkspaces.canonicalClient(projectRoot: root),
                  let recap = try? await client.fetchCanonicalSessionRecap(sessionID: sessionID),
                  !Task.isCancelled,
                  let self, self.executionGeneration == generation, self.activeVMBridge === bridge else { return nil }
            self.publishNotebookRecap(recap.snapshot)
            return recap.snapshot
        }
    }

    /// The IDE resolves the machine spending ceiling outside the sandbox.
    /// Internal so the owning spend-ceiling check can observe it.
    func buildVMConfig(
        maxDuration: TimeInterval,
        projectRoot: String,
        llmEnvironment: inout [String: String],
        executionPlan: TestbenchExecutionPlan
    ) -> HarnVMConfig {
        llmEnvironment["HARN_LLM_TIMEOUT"] = "180"
        executionPlan.apply(to: &llmEnvironment)
        let runtimeEnvironment = HarnVMBridge.runtimeEnvironment(
            projectRoot: projectRoot,
            baseEnvironment: llmEnvironment
        )
        return HarnVMConfig(
            timeoutSeconds: maxDuration,
            turnLifetime: .interactive,
            extraEnvironment: runtimeEnvironment,
            sessionEnvironmentPolicy: .granting(environmentVariables: runtimeEnvironment.keys),
            spendingLimits: AgentSettings.load().spendingLimits.resolved,
            tracksWorkspaceCheckpoints: true
        )
    }
}
