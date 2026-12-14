//
//  ConversationManager+WorkspaceAnchor.swift
//  BurinApp
//
//  Workspace-anchor interop between Harn SessionState and IDE state.
//

import Foundation
import os
import BurinCore

private let workspaceRuntimeLog = Logger(subsystem: "com.burin.code", category: "WorkspaceRuntime")

extension ConversationManager {
    func applyWorkspace(
        _ workspace: Workspace,
        recreateToolExecutor: Bool,
        announceOpenRecent: Bool = false
    ) {
        if self.workspace?.runtimeScope != workspace.runtimeScope, recreateToolExecutor || activeVMBridge == nil {
            workspaceRuntimeLog.info("retire runtime: workspace roots changed turnActive=\(self.activeVMBridge != nil, privacy: .public)")
            workspaceRuntime.retire()
        }
        self.workspace = workspace
        self.projectRoot = workspace.primary.path
        taskState.configure(projectRoot: workspace.primary.path)
        let approvalQueue = self.approvalQueue
        let trust = workspaceTrustResolver(workspace.primary.path)
        let policyStore = workspace.primary.path.isEmpty
            ? nil
            : PermissionPolicyStore(projectRoot: workspace.primary.path, workspaceTrust: trust)
        Task { await approvalQueue.setPolicyStore(policyStore) }
        if workspaceSideEffectsEnabled {
            refreshAvailablePersonas()
            startRepoAgentWatcher()
        }
        guard !workspace.primary.path.isEmpty else {
            toolExecutor = nil
            return
        }

        let projectRoot = workspace.primary.path
        if workspaceSideEffectsEnabled, announceOpenRecent {
            NotificationCenter.default.post(
                name: .openRecentProject,
                object: nil,
                userInfo: ["path": projectRoot]
            )
        }
        if recreateToolExecutor || toolExecutor == nil {
            toolExecutor = ToolExecutor(workspace: workspace)
        } else {
            toolExecutor?.apply(workspace: workspace)
        }
        guard workspaceSideEffectsEnabled else { return }
        WorkspaceSelection.shared.configure(workspace: workspace)
        EditorStateProvider.shared.projectRoot = projectRoot
        let trustLevel = workspaceTrustResolver(projectRoot)
        CustomCommandService.shared.loadCommands(projectRoot: projectRoot, workspaceTrust: trustLevel)
        HooksService.shared.loadHooks(projectRoot: projectRoot, workspaceTrust: trustLevel)
        siblingProjectIndexService.refresh(workspaceRoot: projectRoot)
    }

    func applyWorkspaceAnchorChange(
        _ change: HarnWorkspaceAnchorChange,
        environment: IDEAgentEnvironment? = nil
    ) {
        let workspace = Workspace(anchor: change.current)
        applyWorkspace(workspace, recreateToolExecutor: false)
        environment?.apply(workspace: workspace, toolExecutor: toolExecutor)
    }

    func workspaceAnchorPipelineValue() -> HarnValue? {
        if let workspace {
            return .dict(workspace.workspaceAnchorPayload())
        }
        guard !projectRoot.isEmpty else { return nil }
        return .dict([
            "primary": .string(projectRoot),
            "additional_roots": .list([])
        ])
    }

    @discardableResult
    func mountWorkspaceRoot(
        path: String,
        mountMode: MountMode,
        mountedAt: Date = Date()
    ) -> WorkspaceRootMountChange {
        let existingWorkspace = workspace ?? (projectRoot.isEmpty ? nil : Workspace(primaryPath: projectRoot))
        guard var updatedWorkspace = existingWorkspace else { return .missingWorkspace }
        let change = updatedWorkspace.addOrUpdateAdditionalRoot(
            path: path,
            mountMode: mountMode,
            mountedAt: mountedAt
        )
        guard change.didChange else { return change }
        applyWorkspace(updatedWorkspace, recreateToolExecutor: false)
        invokeHarnAddRootPrimitiveIfPossible(path: path, mountMode: mountMode)
        return change
    }

    @discardableResult
    func reanchorWorkspace(
        path: String,
        carryConversation: Bool,
        compactTranscript: Bool
    ) -> WorkspaceReanchorChange {
        let existingWorkspace = workspace ?? (projectRoot.isEmpty ? nil : Workspace(primaryPath: projectRoot))
        guard var updatedWorkspace = existingWorkspace else { return .missingWorkspace }
        let normalizedPath = (path as NSString).standardizingPath
        guard !normalizedPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalidPath
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalizedPath, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return .invalidPath
        }

        let change = updatedWorkspace.reanchorPrimary(path: normalizedPath)
        guard change.didChange else { return change }

        let runRecordPath = currentRunRecordPath
        let sessionID = runRecordPath.flatMap {
            HarnSessionInspector.sessionIDFromRunView(path: $0, projectRoot: projectRoot)
        }
        invokeHarnReanchorPrimitiveIfPossible(
            sessionID: sessionID,
            path: normalizedPath,
            carryConversation: carryConversation,
            compactTranscript: compactTranscript && carryConversation
        )

        if !carryConversation {
            clearConversation()
        }
        applyWorkspace(updatedWorkspace, recreateToolExecutor: false)
        return change
    }

    private func invokeHarnAddRootPrimitiveIfPossible(path: String, mountMode: MountMode) {
        guard let runRecordPath = currentRunRecordPath,
              let sessionID = HarnSessionInspector.sessionIDFromRunView(
                path: runRecordPath,
                projectRoot: projectRoot
              ),
              !sessionID.isEmpty else {
            return
        }
        let root = projectRoot
        Task {
            _ = await HarnPipelineInvocation.runText(
                pipeline: "infra/workspace-add-root",
                projectRoot: root,
                input: [
                    "session_id": .string(sessionID),
                    "path": .string(path),
                    "mount_mode": .string(mountMode.rawValue)
                ],
                timeout: 30
            )
        }
    }

    private func invokeHarnReanchorPrimitiveIfPossible(
        sessionID: String?,
        path: String,
        carryConversation: Bool,
        compactTranscript: Bool
    ) {
        guard let sessionID, !sessionID.isEmpty else {
            return
        }
        let root = projectRoot
        Task {
            _ = await HarnPipelineInvocation.runText(
                pipeline: "infra/workspace-reanchor",
                projectRoot: root,
                input: [
                    "session_id": .string(sessionID),
                    "path": .string(path),
                    "carry_conversation": .bool(carryConversation),
                    "compact_transcript": .bool(compactTranscript)
                ],
                timeout: 60
            )
        }
    }
}

extension Workspace {
    init(anchor: HarnWorkspaceAnchor) {
        self.init(
            primaryPath: anchor.primary,
            additionalRoots: anchor.additionalRoots.map(MountedRoot.init(anchor:))
        )
    }

    func workspaceAnchorPayload() -> [String: HarnValue] {
        [
            "primary": .string(primary.path),
            "additional_roots": .list(additionalRoots.map { .dict($0.workspaceAnchorPayload()) })
        ]
    }
}

private extension MountedRoot {
    init(anchor: HarnWorkspaceMountedRoot) {
        self.init(
            path: anchor.path,
            mountMode: MountMode(rawValue: anchor.mountMode) ?? .extend,
            mountedAt: Self.parseDate(anchor.mountedAt) ?? Date()
        )
    }

    func workspaceAnchorPayload() -> [String: HarnValue] {
        [
            "path": .string(path),
            "mount_mode": .string(mountMode.rawValue)
        ]
    }

    static func parseDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return ISO8601DateFormatter().date(from: raw)
    }
}
