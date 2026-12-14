import Foundation
import BurinCore

/// A turn that could not start because the agent workflow behind it could not
/// be resolved.
///
/// Split the way `ReadinessBlocker` splits: `summary` and `remedy` are what the
/// reader sees, `diagnostic` carries the resolver's own vocabulary — pipeline
/// names, `.harn` paths — for the trace. The user-facing half used to be the
/// diagnostic, so a missing bundle reached the chat as
/// "No agent pipeline found (tried mode/auto.harn)" (#6669).
struct AgentPipelinePathResolutionError: LocalizedError {
    let summary: String
    let remedy: String
    let diagnostic: String?

    var errorDescription: String? { String(localized: "\(summary) \(remedy)") }

    /// Nothing resolved for the workflow this chat mode maps to. The mapping is
    /// internal and always present in a complete build, so a miss means the
    /// build's runtime is incomplete — the same condition, and the same fix, as
    /// a missing runtime binary.
    static func pipelineMissing(pipelineName: String) -> AgentPipelinePathResolutionError {
        AgentPipelinePathResolutionError(
            summary: "Burin's agent runtime is incomplete in this build.",
            remedy: HarnPromptFailureNotice.runtimeSetupRemedy,
            diagnostic: "no pipeline resolved for \(pipelineName).harn"
        )
    }

    /// A persona names its own workflow package, so a failure here is about that
    /// persona rather than the build.
    static func personaUnavailable(diagnostic: String) -> AgentPipelinePathResolutionError {
        AgentPipelinePathResolutionError(
            summary: "Burin could not load that persona's agent workflow.",
            remedy: "Choose a different persona, or reinstall it, then retry.",
            diagnostic: diagnostic
        )
    }
}

extension ConversationManager {
    func resolvedPipelineName() -> String {
        if let personaInvocation = pendingPersonaInvocation {
            return personaInvocation.pipelineName
        }
        // Phase 5 (#411): the legacy plan-execute branch was removed when
        // plan mode was folded into the unified loop. After plan approval,
        // the transcript already carries the emitted plan, so the next turn
        // runs `mode/auto` with the full agent surface.
        switch executionChatMode {
        // Ask runs the one unified loop in read-only "ask" mode (selected_mode
        // is threaded through pipeline input), so there is a single
        // system-prompt assembler across every mode. See
        // docs/architecture/system-prompt.md.
        case .ask: return "mode/auto"
        case .research: return "mode/research"
        case .plan: return "mode/auto"
        case .architect: return "mode/auto"
        case .agent: return "mode/auto"
        }
    }

    func resolveAgentPipelinePath(
        pipelineName: String,
        personaInvocation: AgentPersonaInvocation?,
        projectRoot: String,
        vmConfig: HarnVMConfig
    ) -> Result<String, AgentPipelinePathResolutionError> {
        if let package = personaInvocation?.harnPackage {
            return HarnVMBridge.resolvePersonaPipeline(
                package: package,
                projectRoot: projectRoot,
                config: vmConfig
            ).map { $0.pipelinePath }.mapError {
                AgentPipelinePathResolutionError.personaUnavailable(diagnostic: $0.localizedDescription)
            }
        }
        guard let path = HarnVMBridge.resolvePipelineWithFallback(
            named: pipelineName,
            projectRoot: projectRoot
        ) else {
            return .failure(.pipelineMissing(pipelineName: pipelineName))
        }
        return .success(path)
    }
}
