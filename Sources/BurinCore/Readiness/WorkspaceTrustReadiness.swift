//
//  WorkspaceTrustReadiness.swift
//  BurinCore
//
//  Non-blocking readiness signal for project-local capabilities.
//

import Foundation

/// Makes an untrusted folder visible before a turn silently loses its workspace
/// permission layer.
///
/// Untrusted is a safe and legitimate state: hooks, extensions, MCP servers,
/// skills, agents, pipelines, and project permission rules remain disabled,
/// but the user may still ask Burin to read the folder. This check therefore
/// reports an advisory rather than blocking or granting trust on the user's
/// behalf.
public struct WorkspaceTrustReadiness: ReadinessCheck {
    public let projectRoot: String
    private let explicitTrust: WorkspaceTrustLevel?
    private let store: WorkspaceTrustStore

    public init(
        projectRoot: String,
        explicitTrust: WorkspaceTrustLevel? = nil,
        store: WorkspaceTrustStore = .shared
    ) {
        self.projectRoot = WorkspaceTrustStore.normalizedProjectRoot(projectRoot)
        self.explicitTrust = explicitTrust
        self.store = store
    }

    public var id: ReadinessCheckID { .workspaceTrust }

    public func evaluate() async -> ReadinessOutcome {
        Self.assess(projectRoot: projectRoot, explicitTrust: explicitTrust, store: store)
    }

    public static func assess(
        projectRoot: String,
        explicitTrust: WorkspaceTrustLevel? = nil,
        store: WorkspaceTrustStore = .shared
    ) -> ReadinessOutcome {
        let normalizedRoot = WorkspaceTrustStore.normalizedProjectRoot(projectRoot)
        let trust = WorkspaceTrustStore.effectiveTrustLevel(
            projectRoot: normalizedRoot,
            explicitTrust: explicitTrust,
            store: store
        )
        guard !trust.allowsProjectCapabilities else { return .ok }
        return .advisory(untrustedConcern(projectRoot: normalizedRoot))
    }

    /// One owner for the readiness report and the native trust prompt's copy.
    public static func untrustedConcern(projectRoot: String) -> ReadinessConcern {
        let normalizedRoot = WorkspaceTrustStore.normalizedProjectRoot(projectRoot)
        let workspaceID = WorkspaceTrustStore.workspaceID(for: normalizedRoot)
        return ReadinessConcern(
            cause: .workspaceTrustNotGranted,
            summary: "This folder is read-only. Until you trust it, Burin can read and search it, but doesn't map the project, run anything from it or take instructions from it.",
            remedy: "Trust this folder to allow commands and edits, and to turn on its hooks, extensions, "
                + "connected services, skills, agents, pipelines, and permission rules.",
            diagnostic: "workspace_id=\(workspaceID) trust=untrusted workspace_permission_layer=suppressed"
        )
    }
}
