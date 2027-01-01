//
//  AgentModeView+WorkspaceRoots.swift
//  BurinApp
//

import Foundation
import BurinCore
import SwiftUI

extension AgentModeView {
    func presentScopeAlertAddRoot(_ context: ScopeAlertReminderContext) {
        guard let path = context.suggestedRootPath else {
            NotificationManager.shared.addNotification(.error("No outside root path was found in this reminder"))
            return
        }
        pendingAddRootRequest = WorkspaceRootMountRequest(
            path: path,
            source: .scopeAlert(reminderID: context.reminderID),
            mountMode: DefaultWorkspaceMountModeSettings.load()
        )
    }

    func presentScopeAlertReanchor(_ context: ScopeAlertReminderContext) {
        guard let path = context.suggestedRootPath else {
            NotificationManager.shared.addNotification(.error("No outside root path was found in this reminder"))
            return
        }
        pendingReanchorRequest = WorkspaceReanchorRequest(
            path: path,
            source: .scopeAlert(reminderID: context.reminderID)
        )
    }

    func presentScopeAlertHandoff(_ context: ScopeAlertReminderContext) {
        guard let path = context.suggestedRootPath else {
            NotificationManager.shared.addNotification(.error("No outside root path was found in this reminder"))
            return
        }
        launchHandoff(targetPath: path, scopeAlert: context)
        dismissedScopeAlertIDs.insert(context.reminderID)
    }

    private func launchHandoff(targetPath: String, scopeAlert: ScopeAlertReminderContext?) {
        let envelope = makeHandoffEnvelope(targetPath: targetPath, scopeAlert: scopeAlert)
        if HandoffLaunchStore.shared.launch(envelope) {
            NotificationManager.shared.addNotification(
                .success(
                    "Opening handoff window",
                    detail: URL(fileURLWithPath: envelope.targetPrimaryPath, isDirectory: true).lastPathComponent
                )
            )
        }
    }

    private func makeHandoffEnvelope(
        targetPath: String,
        scopeAlert: ScopeAlertReminderContext?
    ) -> HandoffEnvelope {
        HandoffEnvelopeBuilder.build(
            targetPath: targetPath,
            workspace: fileSystem.workspace,
            conversation: conversation,
            selectedFilePath: EditorStateProvider.shared.activeFilePath,
            openTabPaths: EditorStateProvider.shared.openTabPaths,
            scopeAlert: scopeAlert
        )
    }

    func confirmAddRootRequest(_ request: WorkspaceRootMountRequest, mode: MountMode) {
        let fileSystemChange = fileSystem.mountWorkspaceRoot(path: request.path, mountMode: mode)
        let conversationChange = conversation.mountWorkspaceRoot(path: request.path, mountMode: mode)
        pendingAddRootRequest = nil
        if case .scopeAlert(let reminderID) = request.source {
            dismissedScopeAlertIDs.insert(reminderID)
        }
        let change = fileSystemChange.didChange ? fileSystemChange : conversationChange
        notifyWorkspaceRootMountResult(change, path: request.path)
    }

    func confirmReanchorRequest(
        _ request: WorkspaceReanchorRequest,
        carryConversation: Bool,
        compactTranscript: Bool
    ) {
        let fileSystemChange = fileSystem.reanchorWorkspace(to: request.path, keepsReply: carryConversation)
        guard fileSystemChange != .cancelled else { return }
        let conversationChange = conversation.reanchorWorkspace(
            path: request.path,
            carryConversation: carryConversation,
            compactTranscript: compactTranscript
        )
        pendingReanchorRequest = nil
        if case .scopeAlert(let reminderID) = request.source {
            dismissedScopeAlertIDs.insert(reminderID)
        }
        let change = fileSystemChange.didChange ? fileSystemChange : conversationChange
        notifyWorkspaceReanchorResult(change, path: request.path)
    }

    func notifyWorkspaceRootMountResult(_ change: WorkspaceRootMountChange, path: String) {
        let name = URL(fileURLWithPath: path, isDirectory: true).lastPathComponent
        switch change {
        case .added:
            NotificationManager.shared.addNotification(.success("Added workspace root", detail: name))
        case .updated:
            NotificationManager.shared.addNotification(.success("Updated workspace root", detail: name))
        case .alreadyMounted:
            NotificationManager.shared.addNotification(.info("Root already mounted", detail: name))
        case .primaryRoot:
            NotificationManager.shared.addNotification(.info("That folder is already the primary root", detail: name))
        case .missingWorkspace:
            NotificationManager.shared.addNotification(.error("Open a project before adding a root"))
        case .invalidPath:
            NotificationManager.shared.addNotification(.error("Choose a valid folder before adding a root"))
        }
    }

    func notifyWorkspaceReanchorResult(_ change: WorkspaceReanchorChange, path: String) {
        let name = URL(fileURLWithPath: path, isDirectory: true).lastPathComponent
        switch change {
        case .reanchored:
            NotificationManager.shared.addNotification(.success("Re-anchored workspace", detail: name))
        case .cancelled:
            break
        case .alreadyPrimary:
            NotificationManager.shared.addNotification(.info("That folder is already the primary root", detail: name))
        case .missingWorkspace:
            NotificationManager.shared.addNotification(.error("Open a project before re-anchoring"))
        case .invalidPath:
            NotificationManager.shared.addNotification(.error("Choose a valid folder before re-anchoring"))
        }
    }
}
