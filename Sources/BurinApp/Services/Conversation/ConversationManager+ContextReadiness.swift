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
        bridge.recordContextReadiness(
            ProjectContextReadiness.capture(
                projectRoot: environment.projectRoot,
                scanResult: environment.scanResult,
                metadataStore: context.metadataManager?.metadataStore ?? context.directoryMetadata
            )
        )
    }

    func recordContextReadiness(
        on bridge: HarnPipelineBridge,
        context: AgentContext,
        projectRoot: String
    ) {
        bridge.recordContextReadiness(
            ProjectContextReadiness.capture(
                projectRoot: projectRoot,
                scanResult: context.scanResult,
                metadataStore: context.metadataManager?.metadataStore ?? context.directoryMetadata
            )
        )
    }
}
