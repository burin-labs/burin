//
//  ConversationManager+AgentValidation.swift
//  burin
//
//  Agent run finalization and change summary.
//

import Foundation
import BurinCore
extension ConversationManager {
    // MARK: - Agent run finalization

    func finalizeAgentRun(ranOn sessionRoute: SessionTitleService.SessionRoute? = nil) {
        finalizePlannerPlanIfNeeded()
        appendActivitySummaryIfNeeded()
        generateConversationTitle(sessionRoute: sessionRoute)
        let (changes, others) = toolExecutor?.takeChanges() ?? ([], [])
        let files = changes.perFile()
        if !files.isEmpty { (lastEditBatch, undoneEditBatch) = (files, []) }
        let otherPaths = addToReview(files, others: others, by: editableRoots, in: projectRoot)
        showChangeSummary(files, otherPaths: otherPaths)
        if PendingEditsManager.shared.diffReviewStyle == .modal, !files.isEmpty { showDiffReview = true }
        recordRunUsage()
        notifyEditorsOfChanges(changes.map(\.path), otherPaths: others)
        notifyAgentTurnCompleted()
    }

    /// What a run that ended early had already changed. By now the pane may show
    /// another chat or project, which these changes don't belong to.
    func reviewLeftovers(of tools: ToolExecutor?, in root: String, chat: UUID) {
        guard let tools else { return }
        let (changes, others) = tools.takeChanges()
        guard !changes.isEmpty || !others.isEmpty else { return }
        let files = changes.perFile()
        _ = addToReview(files, others: others, by: tools.writableRoots, in: root)
        reloadEditors((changes.map(\.path) + others).map { fullPath($0, in: root) })
        guard !files.isEmpty, chat == draftConversationID, root == projectRoot else { return }
        (lastEditBatch, undoneEditBatch) = (files, [])
        guard stoppedByPerson == executionGeneration, !isProcessing, !admittingTurn else { return }
        if PendingEditsManager.shared.diffReviewStyle == .modal { showDiffReview = true }
    }

    /// For Stop itself. Whatever else cancels a run has the person busy with
    /// something else, and the review window must not come up over that.
    func stopAndReview() {
        cancelCurrentOperation()
        stoppedByPerson = executionGeneration
    }

    private func appendActivitySummaryIfNeeded() {
        let activePath = tree.activePath()
        let lastTurnEntries: [ChatNode] = {
            guard let lastUserIdx = activePath.lastIndex(where: { $0.entry.kind == .userMessage }) else { return [] }
            return Array(activePath.suffix(from: activePath.index(after: lastUserIdx)))
        }()
        let hasAssistantText = lastTurnEntries.contains {
            switch $0.entry.kind {
            case .assistantText, .plannerQuestion, .plannerPlan:
                return !$0.entry.text.isEmpty
            default:
                return false
            }
        }
        let toolCallCount = lastTurnEntries.filter { $0.entry.kind == .toolCall }.count
        guard !hasAssistantText && toolCallCount > 0 else { return }

        let toolCalls = lastTurnEntries.filter { $0.entry.kind == .toolCall }
        let summary = buildToolCallSummary(toolCalls)
        tree.append(
            entry: ChatEntry(kind: .assistantText, text: "The agent ran \(summary) but didn't produce a final answer. Try clicking send to continue, rephrasing your question, or switching to a more capable model."),
            parentId: nil
        )
    }

    func buildToolCallSummary(_ toolCalls: [ChatNode]) -> String {
        var toolCounts: [String: Int] = [:]
        for call in toolCalls {
            let label = call.entry.toolName ?? "tool"
            toolCounts[label, default: 0] += 1
        }
        let parts = toolCounts.sorted(by: { $0.value > $1.value }).map { name, count in
            toolCallSummaryPart(name: name, count: count)
        }
        return parts.joined(separator: ", ")
    }

    private func toolCallSummaryPart(name: String, count: Int) -> String {
        switch ToolPresentation.canonicalName(name) {
        case "look": return "\(count) look\(count == 1 ? "" : "s")"
        case "search": return "\(count) search\(count == 1 ? "" : "es")"
        case "glob": return "\(count) glob\(count == 1 ? "" : "s")"
        case "run", "poll_command", "wait_command", "kill_command":
            return "\(count) command\(count == 1 ? "" : "s")"
        default: return "\(count) \(name) call\(count == 1 ? "" : "s")"
        }
    }

    /// Name the session once, after its first turn settles.
    ///
    /// Runs exactly once per session (`titledConversationIDs`), and only while
    /// the session still carries a placeholder name, so a name the user typed is
    /// never replaced and an already-generated name never churns.
    ///
    /// The short-message shortcut that used to live here is deliberately gone.
    /// It returned the truncated opening message verbatim whenever that message
    /// was 40 characters or shorter, which is exactly the case where names
    /// collide: five sessions opened with "Complete task .../5001..5005" all
    /// took that branch and all came out near-identical (bc#6905).
    private func generateConversationTitle(sessionRoute: SessionTitleService.SessionRoute?) {
        guard let convId = savedChatID,
              let firstUserMsg = entries.first(where: { $0.kind == .userMessage })?.text else { return }
        let settings = SessionTitleSettings.load()
        // With prepared answers the chat stays without a name, so a later live turn can still name it.
        guard settings.mode != .off, TestbenchRunSettings.saved(in: projectRoot).mode == .live else { return }
        guard !titledConversationIDs.contains(convId) else { return }
        if let current = chatHistory.conversation(id: convId)?.title,
           !SessionTitleNaming.isPlaceholder(current) {
            // Already named, by a person or by an earlier run. Leave it alone.
            titledConversationIDs.insert(convId)
            return
        }

        let openingMessage = ConversationTitleSupport.promptSeed(from: firstUserMsg)
        let recon = reconSummary()
        let siblings = chatHistory.siblingTitles(excluding: convId)
        titledConversationIDs.insert(convId)

        let projectRoot = projectRoot

        Task { [weak self, projectRoot, openingMessage, recon, siblings, settings, sessionRoute, convId] in
            guard let self else { return }

            // On-device first when the user asked for it: free, private (zero
            // network egress), and no latency. In `instant` mode this is the
            // ONLY namer, because the mode's promise is that the name never
            // leaves the machine.
            if settings.usesOnDeviceModel {
                if let onDevice = await OnDeviceTextService.shared.generateTitle(seed: openingMessage),
                   let title = SessionTitleNaming.normalize(onDevice) {
                    self.applyGeneratedTitle(title, convId: convId)
                }
                return
            }

            // The hosted namer starts its own Harn process, which costs seconds of
            // CPU. Started while the next turn is booting, it slows that turn and
            // misses its own deadline, so it waits for the session to be idle.
            while self.isProcessing, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled else { return }
            if let title = await self.requestChatName(SessionTitleService.Request(
                projectRoot: projectRoot,
                firstPrompt: openingMessage,
                recon: recon,
                siblingTitles: siblings,
                model: settings.model,
                sessionRoute: sessionRoute
            )) {
                self.applyGeneratedTitle(title, convId: convId)
            }
        }
    }

    /// What this session has done so far, in one line.
    ///
    /// This is the input that tells sibling sessions apart: the opening message
    /// says what was asked, and this says what the work turned out to be.
    /// Returns `nil` when the session has done nothing worth reporting, in which
    /// case the namer falls back to the opening message alone.
    private func reconSummary() -> String? {
        // What the agent SAID it found, in preference to which tools it used.
        // Leading with a tool list measurably hurts: on a five-session trial the
        // namer that saw "Used look, search. Session titles are stored as
        // metadata..." produced "Look and search tools", while the same session
        // without the prefix produced "Metadata storage for redaction". Tool
        // names are a fallback for a turn that produced no prose, not context.
        if let lastAssistant = entries.last(where: { $0.kind == .assistantText })?.text
            .trimmingCharacters(in: .whitespacesAndNewlines), !lastAssistant.isEmpty {
            return lastAssistant
        }
        var seen: [String] = []
        for entry in entries where entry.kind == .toolCall {
            guard let name = entry.toolName, !seen.contains(name) else { continue }
            seen.append(name)
        }
        return seen.isEmpty ? nil : "Ran \(seen.joined(separator: ", "))"
    }

    /// Apply a generated title.
    ///
    /// Writes it as a DERIVED name, so the canonical store keeps a name the user
    /// pinned instead of taking this one.
    private func applyGeneratedTitle(_ title: String, convId: UUID) {
        chatHistory.applyDerivedTitle(id: convId, title: title)
    }

    /// Feed every applied edit into the single review model. The unified
    /// review surface (modal sheet, status-bar entry, in-editor banner) all
    /// read this one queue; there is no parallel per-file review state. The
    /// default style keeps edits, so they enter already accepted.
    private func addToReview(_ files: [ChangedFile], others: [String], by roots: [String], in root: String) -> [String] {
        let review = PendingEditsManager.shared
        let writer = ProjectFile.Writer.assistant(roots: roots)
        // Drop any already-resolved edits from earlier turns so this turn's
        // review starts clean (the sheet also clears on dismiss).
        review.clearResolved()
        review.otherPaths = others.map { ReviewedFile.shown(fullPath($0, in: root), by: writer) }
        for change in files {
            let edit = PendingEdit(filePath: fullPath(change.path, in: root), change: change, writer: writer)
            review.add(edit, kept: !review.diffReviewStyle.holdsEditsForReview)
        }
        return review.otherPaths
    }

    private func showChangeSummary(_ files: [ChangedFile], otherPaths: [String]) {
        let holds = PendingEditsManager.shared.diffReviewStyle.holdsEditsForReview
        if !files.isEmpty {
            let lines = files.map { "  \($0.path) [\($0.toolName)] — \($0.summary)\n" }.joined()
            tree.append(entry: ChatEntry(
                kind: .toolCall, text: "", toolName: "change_summary", toolInput: "\(files.count) file(s)",
                toolResult: "Files changed (\(files.count)):\n" + lines,
                fileChanges: files.map {
                    FileChange(
                        filePath: $0.path, oldContent: $0.oldContent, newContent: $0.newContent,
                        status: holds ? .pending : .accepted
                    )
                }
            ), parentId: nil)
        }
        if !otherPaths.isEmpty {
            var entry = ChatEntry(kind: .assistantText, text: L10n.AgentDiff.otherFilesChanged(otherPaths))
            entry.origin = .system
            tree.append(entry: entry, parentId: nil)
        }
    }

    /// Run telemetry belongs in "How the agent worked", not the conversation.
    private func recordRunUsage() {
        guard CostTracker.shared.showCostInChat, let trace = pipelineTrace,
              let text = CostTracker.shared.agentRunUsage else { pipelineRunUsage = nil; return }
        pipelineRunUsage = PipelineRunUsage(traceID: trace.id, text: text)
    }

    private func notifyEditorsOfChanges(_ paths: [String], otherPaths: [String]) {
        let changedPaths = paths.map { fullPath($0) }
        reloadEditors(changedPaths + otherPaths.map { fullPath($0) })

        if let lastPath = changedPaths.last {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                NotificationCenter.default.post(
                    name: .openFileInEditor,
                    object: self,
                    userInfo: ["filePath": lastPath]
                )
            }
        }

        if changedPaths.count >= 3 {
            autoSaveAgentContext(changedPaths: changedPaths)
        }
    }

    private func reloadEditors(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        NotificationCenter.default.post(name: .agentFilesChanged, object: nil, userInfo: ["files": paths])
    }

    private func autoSaveAgentContext(changedPaths: [String]) {
        let relativePaths = changedPaths.map { path in
            path.hasPrefix(projectRoot) ? String(path.dropFirst(projectRoot.count + 1)) : path
        }
        let lastAssistantText = entries.last(where: { $0.kind == .assistantText && !$0.text.isEmpty })?.text ?? ""
        let summary = String(lastAssistantText.prefix(500))
        chatHistory.autoSaveAgentContext(
            filesModified: relativePaths,
            summary: summary,
            projectRoot: projectRoot
        )
    }

    private func notifyAgentTurnCompleted() {
        NotificationCenter.default.post(
            name: .agentTurnCompleted,
            object: nil
        )
    }
}
