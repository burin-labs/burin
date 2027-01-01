//
//  LLMPanelView+SessionPortability.swift
//  burin
//

import AppKit
import SwiftUI
import BurinCore
import os

private let sessionPortabilityLogger = Logger(
    subsystem: "com.burin.code",
    category: "SessionPortability"
)

extension LLMPanelView {
    var activeRunRecordPathForSessionPortability: String? {
        let path = runtime.pipelineTrace?.runRecord?.absolutePath
            ?? conversation.currentRunRecordPath
            ?? conversation.savedChatID.flatMap { chatHistory.restoreRunRecordPath(for: $0) }
        guard let path, !path.isEmpty else { return nil }
        return path
    }

    var canShowSessionPortabilityMenu: Bool {
        !conversation.projectRoot.isEmpty || !conversation.entries.isEmpty
    }

    func exportConversation() {
        exportConversation(bundleMode: .sanitized)
    }

    func exportLocalSessionBundle() {
        exportConversation(bundleMode: .local)
    }

    private func exportConversation(bundleMode: HarnSessionBundleExportMode) {
        let runRecordPath = activeRunRecordPathForSessionPortability
        let exportBundle = runRecordPath != nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = exportBundle ? [.json] : [.plainText]
        panel.nameFieldStringValue = exportBundle
            ? suggestedSessionBundleExportName(mode: bundleMode)
            : suggestedConversationMarkdownExportName()
        panel.begin { response in
            if response == .OK, let url = panel.url {
                let includeDebug = conversation.debugMode
                let projectRoot = conversation.projectRoot
                let entries = conversation.entries
                Task {
                    if let runRecordPath, !runRecordPath.isEmpty {
                        await exportSessionBundle(
                            runRecordPath: runRecordPath,
                            to: url,
                            projectRoot: projectRoot,
                            mode: bundleMode
                        )
                        return
                    }
                    let markdown = ConversationExporter.exportMarkdown(
                        entries: entries,
                        includeDebug: includeDebug
                    )
                    do {
                        try markdown.write(to: url, atomically: true, encoding: .utf8)
                    } catch {
                        sessionPortabilityLogger.error(
                            "Failed to export conversation markdown to \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                        )
                    }
                }
            }
        }
    }

    func previewSessionBundleRedactions() {
        guard let runRecordPath = activeRunRecordPathForSessionPortability else {
            showSessionPortabilityMessage(
                title: "No agent run yet",
                message: "Run an agent turn before exporting a portable session bundle."
            )
            return
        }
        let projectRoot = conversation.projectRoot
        Task {
            do {
                let result = try await HarnSessionBundleService().redactionPreview(
                    runRecordPath: runRecordPath,
                    projectRoot: projectRoot
                )
                await MainActor.run {
                    showSessionBundleRedactionSummary(result.summary)
                }
            } catch {
                await MainActor.run {
                    showSessionPortabilityError(title: "Redaction preview failed", error: error)
                }
            }
        }
    }

    /// An import fills the open chat. While that chat's own messages are not
    /// loaded the result could not be saved, so say so instead of losing it.
    var canTakeImport: Bool { unreadState == nil }

    private func refusesImportWhileUnread() -> Bool {
        guard !canTakeImport else { return false }
        showSessionPortabilityMessage(
            title: "This chat is not loaded yet",
            message: "Wait until this chat’s messages appear, or start a new chat, then import the bundle again."
        )
        return true
    }

    func importSessionBundle() {
        guard !conversation.projectRoot.isEmpty else {
            showSessionPortabilityMessage(
                title: "No project folder",
                message: "Open a project before importing a session bundle."
            )
            return
        }
        guard !refusesImportWhileUnread() else { return }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let projectRoot = conversation.projectRoot
            Task {
                do {
                    let result = try await HarnSessionBundleService().importBundle(
                        bundlePath: url.path,
                        outputPath: nil,
                        projectRoot: projectRoot
                    )
                    guard let importedPath = result.outputPath else {
                        await MainActor.run {
                            showSessionPortabilityMessage(
                                title: "Import failed",
                                message: "The agent runtime did not report an imported run record path."
                            )
                        }
                        return
                    }
                    let restoredEntries = await sessionInspector.restoreEntries(
                        path: importedPath,
                        projectRoot: projectRoot
                    ) ?? []
                    let history = await sessionInspector.restoreMessageHistory(
                        path: importedPath,
                        projectRoot: projectRoot
                    ) ?? []
                    await MainActor.run {
                        // Another chat may have been opened since.
                        guard !refusesImportWhileUnread() else { return }
                        conversation.currentRunRecordPath = importedPath
                        if !restoredEntries.isEmpty {
                            conversation.entries = restoredEntries
                            conversation.restoreMessageHistory(history)
                            conversation.updateContextUsage()
                        }
                        if let activeId = conversation.savedChatID {
                            let children = SubagentCheckpointBuilder.checkpointChildren(
                                trace: runtime.pipelineTrace,
                                transcriptStore: transcriptStore,
                                existing: chatHistory.conversation(id: activeId)?.children
                            )
                            chatHistory.saveEntriesImmediately(
                                conversation.entries,
                                for: activeId,
                                tokenCount: runtime.estimatedTokensUsed,
                                lastRunRecordPath: importedPath,
                                children: children
                            )
                        }
                        sessionInspector.inspect(path: importedPath, projectRoot: projectRoot)
                        showSessionPortabilityMessage(
                            title: "Session bundle imported",
                            message: "Imported run record:\n\(importedPath)"
                        )
                    }
                } catch {
                    await MainActor.run {
                        showSessionPortabilityError(
                            title: "Session bundle import failed",
                            error: error
                        )
                    }
                }
            }
        }
    }

    private func exportSessionBundle(
        runRecordPath: String,
        to url: URL,
        projectRoot: String,
        mode: HarnSessionBundleExportMode
    ) async {
        guard !projectRoot.isEmpty else {
            await MainActor.run {
                showSessionPortabilityMessage(
                    title: "No project folder",
                    message: "Open a project before exporting a portable session bundle."
                )
            }
            return
        }

        do {
            let service = HarnSessionBundleService()
            let shouldExport: Bool
            if mode == .sanitized {
                let preview = try await service.redactionPreview(
                    runRecordPath: runRecordPath,
                    projectRoot: projectRoot
                )
                shouldExport = await MainActor.run {
                    confirmSessionBundleExport(mode: mode, summary: preview.summary)
                }
            } else {
                shouldExport = await MainActor.run {
                    confirmSessionBundleExport(mode: mode, summary: nil)
                }
            }
            guard shouldExport else { return }
            let result = try await service.exportBundle(
                runRecordPath: runRecordPath,
                outputPath: url.path,
                projectRoot: projectRoot,
                mode: mode
            )
            await MainActor.run {
                showSessionBundleExportSuccess(summary: result.summary, outputURL: url)
            }
        } catch {
            await MainActor.run {
                showSessionPortabilityError(title: "Session bundle export failed", error: error)
            }
        }
    }

    private func suggestedSessionBundleExportName(mode: HarnSessionBundleExportMode) -> String {
        let modeName = mode.rawValue.replacingOccurrences(of: "_", with: "-")
        return activeConversationTitleSlug() + "-" + timestampForExportName() + "." + modeName + ".bundle.json"
    }

    private func suggestedConversationMarkdownExportName() -> String {
        activeConversationTitleSlug() + "-" + timestampForExportName() + ".md"
    }

    private func timestampForExportName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.string(from: Date())
    }

    private func activeConversationTitleSlug() -> String {
        let title = chatHistory.conversations
            .first(where: { $0.id == conversation.savedChatID })?
            .title ?? "conversation"
        let lowered = title.lowercased()
        let slug = lowered.map { char -> Character in
            if char.isLetter || char.isNumber {
                return char
            }
            return "-"
        }
        var compact = String(slug)
        while compact.contains("--") {
            compact = compact.replacingOccurrences(of: "--", with: "-")
        }
        compact = compact.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return compact.isEmpty ? "conversation" : compact
    }

    private func confirmSessionBundleExport(
        mode: HarnSessionBundleExportMode,
        summary: HarnSessionBundleSummary?
    ) -> Bool {
        let alert = NSAlert()
        alert.messageText = mode == .local
            ? "Export local session bundle?"
            : "Export sanitized session bundle?"
        alert.informativeText = mode == .local
            ? """
            Local bundles preserve prompts, tool results, filesystem paths, and any secret-shaped \
            values recorded during the session. Use sanitized export for sharing.
            """
            : sessionBundleSummaryText(summary)
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "Export Bundle"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showSessionBundleRedactionSummary(_ summary: HarnSessionBundleSummary?) {
        showSessionPortabilityMessage(
            title: "Session bundle redaction preview",
            message: sessionBundleSummaryText(summary)
        )
    }

    private func showSessionBundleExportSuccess(summary: HarnSessionBundleSummary?, outputURL: URL) {
        let details = sessionBundleSummaryText(summary)
        showSessionPortabilityMessage(
            title: "Session bundle exported",
            message: "\(details)\n\nSaved to:\n\(outputURL.path)"
        )
    }

    private func sessionBundleSummaryText(_ summary: HarnSessionBundleSummary?) -> String {
        guard let summary else {
            return "The agent runtime did not return a bundle summary."
        }

        let redactions = sessionBundleRedactionText(summary)
        let replay = summary.replayHasRunRecord ? "included" : "metadata only"
        return """
        Mode: \(summary.mode)
        Run record: \(summary.runRecordID)
        Replay record: \(replay)
        Attachments: \(summary.attachmentCount)

        \(redactions)
        """
    }

    private func sessionBundleRedactionText(_ summary: HarnSessionBundleSummary) -> String {
        if summary.redactionEntryCount == 0 {
            return "No redactions will be applied."
        }
        let suffix = summary.redactionEntryCount == 1 ? "" : "s"
        return """
        \(summary.redactionEntryCount) redaction\(suffix) will be applied: \
        \(redactionClassSummary(summary.redactionEntries)).
        """
    }

    private func redactionClassSummary(_ entries: [HarnSessionBundleRedactionEntry]) -> String {
        let counts = Dictionary(grouping: entries, by: \.redactionClass)
            .map { redactionClass, entries in "\(redactionClass) (\(entries.count))" }
            .sorted()
        return counts.isEmpty ? "none" : counts.joined(separator: ", ")
    }

    private func showSessionPortabilityMessage(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func showSessionPortabilityError(title: String, error: Error) {
        let alert = NSAlert(error: error)
        alert.messageText = title
        alert.runModal()
    }
}
