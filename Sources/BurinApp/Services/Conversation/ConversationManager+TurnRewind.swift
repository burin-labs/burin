//
//  ConversationManager+TurnRewind.swift
//  burin
//
//  Esc-Esc rewind: fork the conversation before an earlier message and,
//  when the person asks, restore files through Harn's workspace checkpoints.
//

import Foundation
import os
import BurinCore

private let turnRewindLog = Logger(subsystem: "com.burin.code", category: "TurnRewind")

typealias WorkspaceCheckpointRunner = @MainActor (
    _ action: HarnWorkspaceCheckpointAction, _ sessionId: String
) async throws -> HarnWorkspaceCheckpointOutcome

typealias TurnRewindRunner = @MainActor (
    _ request: HarnRewindRequest, _ openFork: @escaping @MainActor @Sendable (String) async -> Bool
) async throws -> HarnRewindOutcome

enum TurnRewindError: LocalizedError {
    case runtimeMissing

    var errorDescription: String? { HarnPromptFailureNotice.runtimeMissingMessage }
}

extension ConversationManager {
    /// User turns Harn's history can fork before, newest first. Each was
    /// sent with a message id, which is also its file checkpoint's id.
    var rewindableTurns: [ChatEntry] {
        guard canonicalRewindSessionId != nil else { return [] }
        return entries.filter {
            $0.kind == .userMessage && $0.historyAnchor != nil && $0.callerMessageId != nil
        }.reversed()
    }

    private var canonicalRewindSessionId: String? {
        guard let id = ChatHistoryService.shared.activeConversationId,
              let history = ChatHistoryService.shared.conversation(id: id)?.history,
              history.source == .harnProjection else { return nil }
        return history.harnSessionId
    }

    /// Escape-Escape on an idle, empty composer. Says why when nothing can be
    /// rewound instead of opening an empty picker.
    func canPresentTurnRewindPicker() -> Bool {
        guard !isProcessing, !isApplyingTurnRewind else { return false }
        guard !rewindableTurns.isEmpty else {
            appendTurnRewindNotice(L10n.Rewind.nothingToRewind)
            return false
        }
        return true
    }

    /// Ask Harn what a file restore would do, then show the preview, or
    /// rewind straight away when the person chose not to see it again.
    func prepareTurnRewind(entryId: UUID) async {
        guard let preview = await checkTurnRewind(entryId: entryId) else { return }
        let confirmation = RewindSettings.load(path: rewindSettingsPath).confirmation
        guard let restoreFiles = preview.unattendedChoice(confirmation) else {
            pendingTurnRewindPreview = preview
            return
        }
        pendingTurnRewindPreview = nil
        _ = await applyTurnRewind(preview, restoreFiles: restoreFiles)
    }

    /// Runs between turns, so it starts its own runtime process.
    private func checkTurnRewind(entryId: UUID) async -> TurnRewindPreview? {
        pendingTurnRewindPreview = nil
        guard !isProcessing, !isApplyingTurnRewind else { return nil }
        guard let target = turnRewindTarget(entryId: entryId) else {
            appendTurnRewindNotice(L10n.Rewind.messageUnavailable)
            return nil
        }
        isApplyingTurnRewind = true
        defer { isApplyingTurnRewind = false }
        let operation = TurnRewindOperation(conversationId: target.conversationId, manager: self)
        pendingTurnRewindPreview = target.preview(files: .checking)
        let files = await planTurnRewindFiles(target)
        // Cancelled while checking, or the conversation moved on: show nothing stale.
        guard pendingTurnRewindPreview?.entryId == entryId else { return nil }
        guard operation.isCurrent, turnRewindTarget(entryId: entryId) == target, !isProcessing else {
            pendingTurnRewindPreview = nil
            return nil
        }
        return target.preview(files: files)
    }

    /// Fork before the chosen message with its file history and open it,
    /// then restore files: against the fork when it inherited the history,
    /// the parent otherwise. Files change only once the fork is on screen.
    /// `dontShowAgain` makes this choice the default and skips the preview
    /// next time, except when a file would be kept or cannot be restored.
    @discardableResult
    func applyPendingTurnRewind(restoreFiles: Bool, dontShowAgain: Bool = false) async -> Bool {
        guard !isProcessing, !isApplyingTurnRewind, let preview = pendingTurnRewindPreview else { return false }
        pendingTurnRewindPreview = nil
        if dontShowAgain {
            do {
                try RewindSettings.update(path: rewindSettingsPath) {
                    $0.confirmation = restoreFiles ? .conversationAndFiles : .conversationOnly
                }
            } catch {
                turnRewindLog.error("could not save the rewind choice: \(error.localizedDescription, privacy: .public)")
            }
        }
        return await applyTurnRewind(preview, restoreFiles: restoreFiles)
    }

    private func applyTurnRewind(_ preview: TurnRewindPreview, restoreFiles: Bool) async -> Bool {
        guard !isProcessing, !isApplyingTurnRewind else { return false }
        isApplyingTurnRewind = true
        defer { isApplyingTurnRewind = false }
        guard let target = turnRewindTarget(entryId: preview.entryId), target.matches(preview) else {
            appendTurnRewindNotice(L10n.Rewind.conversationChanged)
            return false
        }

        var restore: HarnRewindRequest.Restore?
        if restoreFiles, case .plan(let approved) = preview.files {
            restore = .init(boundaryId: target.boundaryId, approved: approved)
        }
        let sourceTitle = ChatHistoryService.shared.conversation(id: target.conversationId)?.title ?? SessionTitleNaming.placeholder
        let request = HarnRewindRequest(
            fork: HarnSessionForkRequest(
                sourceSessionId: target.sessionId, selection: target.fork.selection, branchName: L10n.Rewind.branchName(sourceTitle)
            ),
            restore: restore
        )
        // Switching chats from any entry point before the fork opens cancels
        // the rewind: the fork is not opened, no file is restored, and the
        // chosen chat is left alone. After that the restore is committed.
        let operation = TurnRewindOperation(conversationId: target.conversationId, manager: self)
        let outcome: HarnRewindOutcome
        do {
            outcome = try await runTurnRewind(request) { [weak self] child in
                await self?.openRewoundFork(child, target: target, title: request.fork.branchName, operation: operation) ?? false
            }
        } catch {
            turnRewindLog.error("rewind fork failed: \(error.localizedDescription, privacy: .public)")
            guard operation.isCurrent else { return false }
            appendTurnRewindNotice(L10n.Rewind.forkFailed(error.localizedDescription))
            return false
        }
        guard operation.isCurrent else {
            // A switch before the fork opened cancelled the rewind and changed
            // nothing. Once the fork is open its file restore is committed, so
            // its result is reported in whichever chat is active now.
            guard case .rewound(_, _, let restored) = outcome else {
                turnRewindLog.info("rewind cancelled: the active conversation changed")
                return false
            }
            reportRewound(
                restored, in: operation.workspaceRoot,
                prefix: L10n.Rewind.finishedElsewhere(sourceTitle)
            )
            return true
        }

        switch outcome {
        case .planChanged(let current):
            // The plan is a promise about files; a changed plan needs a new look.
            appendTurnRewindNotice(L10n.Rewind.previewChanged)
            if turnRewindTarget(entryId: preview.entryId) == target {
                pendingTurnRewindPreview = target.preview(files: Self.turnRewindFiles(current))
            }
            return false
        case .notOpened:
            appendTurnRewindNotice(L10n.Rewind.openFailed)
            return false
        case .rewound(_, _, let restored):
            reportRewound(
                restored, in: operation.workspaceRoot,
                prefix: L10n.Rewind.completed
            )
            return true
        }
    }

    /// Tell editors which files the restore rewrote, under the folder the
    /// rewind ran in, and say what happened.
    private func reportRewound(_ restored: HarnWorkspaceCheckpointOutcome?, in workspaceRoot: String, prefix: String) {
        var filesOutcome = L10n.Rewind.filesUnchanged
        if let restored {
            filesOutcome = Self.describeRestore(restored)
            if case .restored(let receipt) = restored { postRewoundFilesChanged(receipt.restored, in: workspaceRoot) }
        }
        appendTurnRewindNotice("\(prefix) \(filesOutcome)")
    }

    /// Open the fork Harn made and switch to it, before any file changes.
    /// Refuses when the person switched chats since the rewind began.
    private func openRewoundFork(
        _ child: String, target: TurnRewindTarget, title: String?, operation: TurnRewindOperation
    ) async -> Bool {
        guard operation.isCurrent else { return false }
        guard let forkId = await ChatHistoryService.shared.adoptForkedSession(
            sourceId: target.conversationId, parentID: target.sessionId, childSessionID: child, title: title
        ), operation.isCurrent else { return false }
        ChatHistoryService.shared.activeConversationId = forkId
        operation.adopt(forkId)
        entries = ChatHistoryService.shared.restoreEntries(for: forkId)
        restoreCanonicalTranscript(entries, sessionID: ChatHistoryService.shared.conversation(id: forkId)?.history.harnSessionId, conversationID: forkId)
        rebuildMessageHistory()
        lastEditBatch = []
        undoneEditBatch = []
        currentRunRecordPath = nil
        return true
    }

    /// One rewind's claim on its conversation and workspace folder. Every
    /// await re-checks it: a different active conversation, any switch away
    /// and back, or a different open folder means the person moved on.
    @MainActor
    private final class TurnRewindOperation {
        private var conversationId: UUID
        private var switches = ChatHistoryService.shared.activeConversationChanges
        private weak var manager: ConversationManager?
        /// The folder the rewind's files belong to, whatever is open later.
        let workspaceRoot: String
        init(conversationId: UUID, manager: ConversationManager) {
            self.conversationId = conversationId
            self.manager = manager
            workspaceRoot = manager.projectRoot
        }
        var isCurrent: Bool {
            ChatHistoryService.shared.activeConversationId == conversationId
                && ChatHistoryService.shared.activeConversationChanges == switches
                && manager?.projectRoot == workspaceRoot
        }
        /// The rewind's own switch to its fork moves the claim with it.
        func adopt(_ forkId: UUID) {
            conversationId = forkId
            switches = ChatHistoryService.shared.activeConversationChanges
        }
    }

    private struct TurnRewindTarget: Equatable {
        let entryId: UUID
        let conversationId: UUID
        let sessionId: String
        let boundaryId: String
        let fork: HarnSessionForkRequest
        let turnText: String

        func preview(files: TurnRewindFiles) -> TurnRewindPreview {
            TurnRewindPreview(
                entryId: entryId, conversationId: conversationId, sessionId: sessionId,
                boundaryId: boundaryId, fork: fork, turnText: turnText, files: files
            )
        }

        func matches(_ preview: TurnRewindPreview) -> Bool {
            self == Self(
                entryId: preview.entryId, conversationId: preview.conversationId, sessionId: preview.sessionId,
                boundaryId: preview.boundaryId, fork: preview.fork, turnText: preview.turnText
            )
        }
    }

    private func turnRewindTarget(entryId: UUID) -> TurnRewindTarget? {
        guard let conversationId = ChatHistoryService.shared.activeConversationId,
              let sessionId = canonicalRewindSessionId,
              let entry = tree.nodes[entryId]?.entry,
              entry.kind == .userMessage,
              let anchor = entry.historyAnchor,
              let boundaryId = entry.callerMessageId, !boundaryId.isEmpty
        else { return nil }
        return TurnRewindTarget(
            entryId: entryId, conversationId: conversationId, sessionId: sessionId, boundaryId: boundaryId,
            fork: HarnSessionForkRequest(sourceSessionId: sessionId, selection: .beforeSourceEvent(anchor.sourceEventId)),
            turnText: entry.text
        )
    }

    private func planTurnRewindFiles(_ target: TurnRewindTarget) async -> TurnRewindFiles {
        do {
            return Self.turnRewindFiles(
                try await runWorkspaceCheckpoint(.plan(boundaryId: target.boundaryId), sessionId: target.sessionId)
            )
        } catch {
            turnRewindLog.error("workspace checkpoint plan failed: \(error.localizedDescription, privacy: .public)")
            return .unavailable(L10n.Rewind.fileCheckFailed(error.localizedDescription))
        }
    }

    static func turnRewindFiles(_ outcome: HarnWorkspaceCheckpointOutcome) -> TurnRewindFiles {
        switch outcome {
        case .planned(let plan): return .plan(plan)
        case .unavailable(let unavailable): return .unavailable(plainReason(unavailable))
        case .restored: return .unavailable(L10n.Rewind.fileCheckUnavailable)
        }
    }

    private func runWorkspaceCheckpoint(
        _ action: HarnWorkspaceCheckpointAction, sessionId: String
    ) async throws -> HarnWorkspaceCheckpointOutcome {
        if let workspaceCheckpointRunner { return try await workspaceCheckpointRunner(action, sessionId) }
        let runtime = try betweenTurnsRuntime()
        return try await runtime.turn.workspaceCheckpoint(
            action, sessionId: sessionId, pipelinePath: runtime.pipelinePath, projectRoot: projectRoot,
            agentMode: executionChatMode.rawValue.lowercased()
        )
    }

    private func runTurnRewind(
        _ request: HarnRewindRequest, openFork: @escaping @MainActor @Sendable (String) async -> Bool
    ) async throws -> HarnRewindOutcome {
        if let turnRewindRunner { return try await turnRewindRunner(request, openFork) }
        let runtime = try betweenTurnsRuntime()
        return try await runtime.turn.rewind(
            request, pipelinePath: runtime.pipelinePath, projectRoot: projectRoot,
            agentMode: executionChatMode.rawValue.lowercased(), openFork: openFork
        )
    }

    /// A prompt-free runtime for checkpoint work between turns.
    private func betweenTurnsRuntime() throws -> (turn: HarnAgentTurn, pipelinePath: String) {
        let root = projectRoot
        var environment: [String: String] = [:]
        let vmConfig = buildVMConfig(
            maxDuration: 120, projectRoot: root, llmEnvironment: &environment,
            executionPlan: TestbenchRunSettingsStore.shared.executionPlan(projectRoot: root)
        )
        guard let launcher = HarnVMBridge.findRuntimeLauncher(config: vmConfig) else { throw TurnRewindError.runtimeMissing }
        let pipelinePath = try resolveAgentPipelinePath(
            pipelineName: resolvedPipelineName(), personaInvocation: nil, projectRoot: root, vmConfig: vmConfig
        ).get()
        return (HarnAgentTurn(launcher: launcher, config: vmConfig), pipelinePath)
    }

    static func plainReason(_ unavailable: HarnWorkspaceCheckpointUnavailable) -> String {
        switch unavailable.reason {
        case .noCheckpoint, .unknownBoundary:
            return L10n.Rewind.noFileRecord
        case .captureFailed:
            return L10n.Rewind.captureFailed
        case .callsInFlight:
            return L10n.Rewind.unfinishedTool
        case .incompleteAttribution:
            return L10n.Rewind.incompleteFileHistory
        case .workspaceRootChanged:
            return L10n.Rewind.folderChanged
        case .notAGitWorktree:
            return L10n.Rewind.needsRepository
        case .gitUnavailable:
            return L10n.Rewind.gitUnavailable
        case .trackingNotConfirmed:
            return L10n.Rewind.trackingUnavailable
        case .restoreInterrupted:
            return L10n.Rewind.restoreInterrupted(unavailable.detail)
        case .other:
            return L10n.Rewind.cannotRestore
        }
    }

    /// One transcript line for what a restore did, in the TUI's words.
    static func describeRestore(_ outcome: HarnWorkspaceCheckpointOutcome) -> String {
        let receipt: HarnWorkspaceCheckpointReceipt
        switch outcome {
        case .restored(let restored): receipt = restored
        case .unavailable(let unavailable) where unavailable.reason == .restoreInterrupted:
            return L10n.Rewind.interruptedResult(plainReason(unavailable))
        case .unavailable(let unavailable): return L10n.Rewind.notRestored(plainReason(unavailable))
        case .planned: return L10n.Rewind.filesNotRestored
        }
        var parts: [String] = []
        if receipt.restored.isEmpty, receipt.refused.isEmpty, receipt.failed.isEmpty {
            parts.append(L10n.Rewind.noConversationChanges)
        }
        if !receipt.restored.isEmpty {
            parts.append(L10n.Rewind.restoredFiles(receipt.restored.count, paths: receipt.restored.map(\.path).joined(separator: ", ")))
        }
        if !receipt.refused.isEmpty {
            parts.append(L10n.Rewind.keptFiles(receipt.refused.count, paths: receipt.refused.map(\.path).joined(separator: ", ")))
        }
        if !receipt.failed.isEmpty {
            let failed = receipt.failed.map { entry in entry.reason.map { "\(entry.path) (\($0))" } ?? entry.path }
            parts.append(L10n.Rewind.failedFiles(failed.count, paths: failed.joined(separator: ", ")))
        }
        if let effects = irreversibleSummary(receipt.irreversible) {
            parts.append(L10n.Rewind.cannotUndo(effects))
        }
        return parts.joined(separator: " ")
    }

    /// Localized action counts, or nil when there are none.
    static func irreversibleSummary(_ effects: [HarnIrreversibleEffect]) -> String? {
        let network = effects.filter { $0.sideEffect == .network }.count
        let desktop = effects.filter { $0.sideEffect == .desktopControl }.count
        let parts = [
            network == 0 ? nil : L10n.Rewind.networkCalls(network),
            desktop == 0 ? nil : L10n.Rewind.desktopActions(desktop)
        ].compactMap { $0 }
        return parts.isEmpty ? nil : ListFormatter.localizedString(byJoining: parts)
    }

    private func postRewoundFilesChanged(_ entries: [HarnWorkspaceCheckpointEntry], in workspaceRoot: String) {
        let files = entries.map { (workspaceRoot as NSString).appendingPathComponent($0.path) }
        guard !files.isEmpty else { return }
        NotificationCenter.default.post(name: .agentFilesChanged, object: nil, userInfo: ["files": files])
    }

    func appendTurnRewindNotice(_ text: String) {
        var entry = ChatEntry(kind: .assistantText, text: text, stream: .activity)
        entry.origin = .system
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }
}
