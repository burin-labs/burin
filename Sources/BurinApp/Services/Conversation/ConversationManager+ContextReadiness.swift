//
//  ConversationManager+ContextReadiness.swift
//  BurinApp
//
//  Conversation trace support for the repo context-readiness surface.
//

import BurinCore

extension ConversationManager {
    func recordContextReadiness(
        on bridge: HarnPipelineBridge,
        context: AgentContext,
        environment: IDEAgentEnvironment
    ) {
        recordContextReadiness(
            on: bridge,
            context: context,
            projectRoot: environment.projectRoot,
            scanResult: environment.scanResult
        )
    }

    func recordContextReadiness(
        on bridge: HarnPipelineBridge,
        context: AgentContext,
        projectRoot: String
    ) {
        recordContextReadiness(on: bridge, context: context, projectRoot: projectRoot, scanResult: context.scanResult)
    }

    /// Only the trace shows readiness, so the turn does not wait for it.
    private func recordContextReadiness(
        on bridge: HarnPipelineBridge,
        context: AgentContext,
        projectRoot: String,
        scanResult: ScanResult?
    ) {
        let store = context.metadataManager?.metadataStore ?? context.directoryMetadata
        Task.detached(priority: .utility) {
            bridge.recordContextReadiness(
                ProjectContextReadiness.capture(projectRoot: projectRoot, scanResult: scanResult, metadataStore: store)
            )
        }
    }
}
