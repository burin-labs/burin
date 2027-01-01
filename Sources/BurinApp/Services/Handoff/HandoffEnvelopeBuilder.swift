//
//  HandoffEnvelopeBuilder.swift
//  BurinApp
//

import Foundation

enum HandoffEnvelopeBuilder {
    @MainActor
    static func build(
        targetPath: String,
        workspace: Workspace?,
        conversation: ConversationManager,
        selectedFilePath: String? = nil,
        selectedLine: Int? = nil,
        selectedColumn: Int? = nil,
        openTabPaths: [String] = [],
        scopeAlert: ScopeAlertReminderContext? = nil
    ) -> HandoffEnvelope {
        let normalizedTarget = (targetPath as NSString).standardizingPath
        let sourceWorkspace = workspace
            ?? conversation.workspace
            ?? Workspace(primaryPath: conversation.projectRoot)
        let entries = conversation.entries
        let savedChatID = conversation.savedChatID
        let sourceSessionID = savedChatID.flatMap { conversation.chatHistory.conversation(id: $0)?.history.harnSessionId }
            ?? savedChatID?.uuidString
            ?? conversation.representedSessionID
            ?? conversation.currentHarnRegistrySessionId?.uuidString
            ?? UUID().uuidString

        return HandoffEnvelope(
            summary: summary(scopeAlert: scopeAlert, entries: entries, targetPath: normalizedTarget),
            filesTouched: filesTouched(
                entries: entries,
                selectedFilePath: selectedFilePath,
                openTabPaths: openTabPaths,
                scopeAlert: scopeAlert
            ),
            evidenceRefs: evidenceRefs(entries: entries, currentRunRecordPath: conversation.currentRunRecordPath),
            openQuestions: openQuestions(scopeAlert: scopeAlert),
            allowedSideEffects: allowedSideEffects(for: conversation.chatMode),
            sourceSessionID: sourceSessionID,
            sourceAnchor: HandoffWorkspaceAnchor(workspace: sourceWorkspace),
            targetAnchor: HandoffWorkspaceAnchor(primary: normalizedTarget),
            editorLocation: editorLocation(
                selectedFilePath: selectedFilePath,
                selectedLine: selectedLine,
                selectedColumn: selectedColumn,
                workspace: sourceWorkspace
            )
        )
    }

    private static func summary(
        scopeAlert: ScopeAlertReminderContext?,
        entries: [ChatEntry],
        targetPath: String
    ) -> String {
        let targetName = URL(fileURLWithPath: targetPath, isDirectory: true).lastPathComponent
        if let scopeAlert {
            return compact("Continue in \(targetName): \(scopeAlert.message)", limit: 900)
        }
        if let lastUser = entries.reversed().first(where: { $0.kind == .userMessage })?.text {
            return compact("Continue this task in \(targetName): \(lastUser)", limit: 900)
        }
        if let lastAssistant = entries.reversed().first(where: { $0.kind == .assistantText && !$0.text.isEmpty })?.text {
            return compact("Continue from the latest assistant context in \(targetName): \(lastAssistant)", limit: 900)
        }
        return "Continue work in \(targetName)."
    }

    private static func filesTouched(
        entries: [ChatEntry],
        selectedFilePath: String?,
        openTabPaths: [String],
        scopeAlert: ScopeAlertReminderContext?
    ) -> [String] {
        var ordered: [String] = []
        append(selectedFilePath, to: &ordered)
        for path in openTabPaths {
            append(path, to: &ordered)
        }
        if let targetPath = scopeAlert?.targetPath {
            append(targetPath, to: &ordered)
        }
        for entry in entries {
            for change in entry.fileChanges {
                append(change.filePath, to: &ordered)
            }
            append(absolutePathCandidate(from: entry.toolInput), to: &ordered)
        }
        return ordered
    }

    private static func evidenceRefs(
        entries: [ChatEntry],
        currentRunRecordPath: String?
    ) -> [HandoffEvidenceRef] {
        var refs: [HandoffEvidenceRef] = []
        if let currentRunRecordPath, !currentRunRecordPath.isEmpty {
            refs.append(HandoffEvidenceRef(kind: "run_record", label: "Current Harn run record", path: currentRunRecordPath))
        }
        for entry in entries.suffix(6) {
            refs.append(HandoffEvidenceRef(
                kind: "chat_entry",
                label: compact(entry.text, limit: 120),
                entryID: entry.id.uuidString
            ))
        }
        return refs
    }

    private static func openQuestions(scopeAlert: ScopeAlertReminderContext?) -> [String] {
        guard let message = scopeAlert?.message, !message.isEmpty else { return [] }
        return ["Confirm the target workspace owns this scope alert: \(compact(message, limit: 240))"]
    }

    private static func allowedSideEffects(for mode: ChatMode) -> [String] {
        switch mode {
        case .agent:
            return ["read files", "edit files", "run commands subject to current approval policy"]
        case .plan, .architect:
            return ["read files", "produce a plan without editing files"]
        case .ask, .research:
            return ["read files", "answer without editing files"]
        }
    }

    private static func editorLocation(
        selectedFilePath: String?,
        selectedLine: Int?,
        selectedColumn: Int?,
        workspace: Workspace
    ) -> HandoffEditorLocation? {
        guard let selectedFilePath,
              selectedFilePath.hasPrefix("/") else {
            return nil
        }
        let file = (selectedFilePath as NSString).standardizingPath
        guard HandoffEditorLocation(file: file).resolvedRegularFilePath(
            in: HandoffWorkspaceAnchor(workspace: workspace)
        ) != nil else {
            return nil
        }
        let relative = relativePath(file, in: workspace.primary.path) ?? file
        return HandoffEditorLocation(
            file: relative,
            line: selectedLine.map { max(1, $0) },
            column: selectedColumn.map { max(1, $0) }
        )
    }

    private static func relativePath(_ path: String, in root: String) -> String? {
        let normalizedPath = (path as NSString).standardizingPath
        let normalizedRoot = (root as NSString).standardizingPath
        guard normalizedPath == normalizedRoot || normalizedPath.hasPrefix(normalizedRoot + "/") else {
            return nil
        }
        let start = normalizedPath.index(normalizedPath.startIndex, offsetBy: normalizedRoot.count)
        return String(normalizedPath[start...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func append(_ rawPath: String?, to paths: inout [String]) {
        guard let rawPath, rawPath.hasPrefix("/") else { return }
        let normalized = (rawPath as NSString).standardizingPath
        guard !paths.contains(normalized) else { return }
        paths.append(normalized)
    }

    private static func absolutePathCandidate(from value: String?) -> String? {
        guard let value else { return nil }
        guard let regex = try? NSRegularExpression(pattern: #"/[^\s'"<>),]+(?:/[^\s'"<>),]+)*"#) else {
            return nil
        }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = regex.firstMatch(in: value, range: range),
              let pathRange = Range(match.range, in: value) else {
            return nil
        }
        return String(value[pathRange]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
    }

    private static func compact(_ text: String, limit: Int) -> String {
        let normalized = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard normalized.count > limit else { return normalized }
        return String(normalized.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines) + "..."
    }
}
