// ConversationManager+MessagingCommands.swift
// Built-in and custom slash-command routing.

import Foundation
import BurinCore

extension ConversationManager {
    func handleBuiltInSlashCommand(_ trimmed: String) -> Bool {
        if trimmed == "/model" || trimmed.hasPrefix("/model ") {
            handleModelCommand(trimmed)
            return true
        }
        if trimmed == "/keys" || trimmed.hasPrefix("/keys ") {
            handleKeysCommand(trimmed)
            return true
        }
        if trimmed == "/undo" {
            undoLastEdits()
            return true
        }
        if trimmed == "/redo" {
            redoLastEdits()
            return true
        }
        if handleFeedbackSlashCommand(trimmed) {
            return true
        }
        if trimmed.hasPrefix("/plan ") {
            startPlanMode(description: String(trimmed.dropFirst(6)))
            return true
        }
        if trimmed == "/help" {
            showSlashCommandHelp()
            return true
        }
        if trimmed == "/compact" || trimmed.hasPrefix("/compact ") {
            handleCompactCommand(trimmed)
            return true
        }
        // `/clear` is canonical; `/new` and `/reset` are aliases for the same
        // "start fresh" action so the scheme matches the TUI command catalog.
        if Self.isClearCommand(trimmed) {
            clearConversation()
            return true
        }
        if trimmed == "/goal" || trimmed.hasPrefix("/goal ") {
            handleGoalCommand(trimmed)
            return true
        }
        if trimmed == "/services" || trimmed.hasPrefix("/services ")
            || trimmed == "/connectors" || trimmed.hasPrefix("/connectors ") {
            handleConnectorsCommand(trimmed)
            return true
        }
        if trimmed == "/learn" || trimmed.hasPrefix("/learn ") {
            handleLearnCommand(trimmed)
            return true
        }
        if trimmed == "/library" || trimmed.hasPrefix("/library ") {
            handleLibraryCommand(trimmed)
            return true
        }
        if handleSkillSlashCommand(trimmed) {
            return true
        }
        if trimmed == "/theme" || trimmed.hasPrefix("/theme ") {
            handleThemeCommand(trimmed)
            return true
        }
        return false
    }

    /// `/good`, `/bad`, and `/report [message]`. `/report` opens the Report a
    /// Problem sheet with the message prefilled; it never reaches the model.
    private func handleFeedbackSlashCommand(_ trimmed: String) -> Bool {
        if let feedbackResult = handleFeedbackCommand(trimmed) {
            recordFeedback(rating: feedbackResult.rating, comment: feedbackResult.comment)
            return true
        }
        guard trimmed == "/report" || trimmed.hasPrefix("/report ") else { return false }
        let message = String(trimmed.dropFirst("/report".count)).trimmingCharacters(in: .whitespaces)
        NotificationCenter.default.post(name: .reportProblem, object: self, userInfo: ["message": message])
        return true
    }

    /// Canonical `/clear` plus its "start fresh" aliases. Kept as one ordered
    /// list so the IDE and the TUI command catalog stay in lockstep, and so the
    /// alias set is unit-testable without standing up a provider.
    static let clearCommandAliases: [String] = ["/clear", "/new", "/reset"]

    /// True iff `trimmed` is `/clear` or one of its aliases. Exact-match only;
    /// the reset commands take no arguments.
    static func isClearCommand(_ trimmed: String) -> Bool {
        clearCommandAliases.contains(trimmed)
    }

    // MARK: - Shared slash-command help

    private func showSlashCommandHelp() {
        let help = SlashCommandRegistry.shared.renderHelp()
        appendSystemConversationMessage(help)
    }

    private func handleThemeCommand(_ trimmed: String) {
        let response = renderThemeCommand(trimmed)
        appendSystemConversationMessage(response)
    }

    private func renderThemeCommand(_ trimmed: String) -> String {
        let tokens = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let arguments = Array(tokens.dropFirst())
        let manager = ThemeManager.shared
        let first = arguments.first?.lowercased()

        switch first {
        case nil, "list":
            return renderThemeList(using: manager)
        case "import":
            guard arguments.count >= 2 else {
                return "Usage: /theme import <path-to-theme.json>"
            }
            return importThemeViaSlashCommand(path: arguments.dropFirst().joined(separator: " "), manager: manager)
        case "reset", "default", "auto":
            manager.selectExtensionTheme(nil)
            manager.themePack = .defaultPack
            manager.colorScheme = .defaultScheme
            return "Reverted to \(manager.themePack.displayName) using system appearance."
        case "dark":
            manager.selectExtensionTheme(nil)
            manager.colorScheme = .dark
            return "Switched \(manager.themePack.displayName) to dark appearance."
        case "light":
            manager.selectExtensionTheme(nil)
            manager.colorScheme = .light
            return "Switched \(manager.themePack.displayName) to light appearance."
        case "system":
            manager.selectExtensionTheme(nil)
            manager.colorScheme = .system
            return "Theme will follow system appearance."
        default:
            let name = arguments.joined(separator: " ")
            return applyThemeByName(name, manager: manager)
        }
    }

    private func renderThemeList(using manager: ThemeManager) -> String {
        let active = manager.selectedExtensionThemeId
        var lines: [String] = ["Available themes (active marked with *):"]
        lines.append("")
        lines.append("  Appearance:")
        for mode in BurinColorScheme.allCases {
            let marker = manager.colorScheme == mode ? "* " : "  "
            lines.append("    \(marker)\(mode.displayName.lowercased())")
        }
        lines.append("")
        lines.append("  Built-in color themes:")
        for pack in BurinThemePack.allCases {
            let marker = (active == nil && manager.themePack == pack) ? "* " : "  "
            lines.append("    \(marker)\(pack.displayName)")
        }
        let extras = manager.loadedThemeRecords
        if !extras.isEmpty {
            lines.append("")
            lines.append("  Installed:")
            for record in extras {
                let marker = (active == record.id) ? "* " : "  "
                lines.append("    \(marker)\(record.id)\t\(record.displayName)")
            }
        }
        lines.append("")
        lines.append("Usage:")
        lines.append("  /theme <name>            switch to a theme")
        lines.append("  /theme list              show this list")
        lines.append("  /theme import <path>     import a VS Code theme JSON")
        return lines.joined(separator: "\n")
    }

    private func applyThemeByName(_ name: String, manager: ThemeManager) -> String {
        let key = name.lowercased()
        if let pack = BurinThemePack.allCases.first(where: {
            $0.rawValue.lowercased() == key || $0.displayName.lowercased() == key
        }) {
            manager.selectExtensionTheme(nil)
            manager.themePack = pack
            return "Applied theme: \(pack.displayName)"
        }
        // Built-in light/dark/system are handled above; match installed themes last.
        let match = manager.loadedThemeRecords.first {
            $0.id.lowercased() == key || $0.displayName.lowercased() == key
        }
        guard let match else {
            return "Theme '\(name)' not found. Try /theme list."
        }
        manager.selectExtensionTheme(match.id)
        return "Applied theme: \(match.displayName)"
    }

    private func importThemeViaSlashCommand(path: String, manager: ThemeManager) -> String {
        let expanded = BurinPlatformPaths.expandHome(in: path)
        guard FileManager.default.fileExists(atPath: expanded) else {
            return "Theme file not found at \(expanded)."
        }
        do {
            let id = try manager.importTheme(from: URL(fileURLWithPath: expanded))
            manager.selectExtensionTheme(id)
            return "Imported and applied theme: \(id)"
        } catch {
            return "Failed to import theme: \(error.localizedDescription)"
        }
    }

    private func handleConnectorsCommand(_ trimmed: String) {
        answer(from: { [self] in await renderConnectorsCommand(trimmed) }, show: appendSystemConversationMessage)
    }

    private func renderConnectorsCommand(_ trimmed: String) async -> String {
        let tokens = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let subcommand = tokens.dropFirst().first ?? "status"
        switch subcommand {
        case "status":
            await MCPConnectionService.shared.refreshConnectorRecovery(projectRoot: projectRoot)
            if let error = MCPConnectionService.shared.connectorRecoveryError {
                return "Connected services could not be checked: \(error)"
            }
            return renderConnectorRows(MCPConnectionService.shared.connectorRecoveryRows)
        case "setup":
            guard tokens.count >= 3 else {
                return "Usage: /services [status] | /services setup <service>"
            }
            await MCPConnectionService.shared.refreshConnectorRecovery(projectRoot: projectRoot)
            guard let connector = ConnectorRecoveryRenderer.connectorID(
                matching: tokens[2],
                in: MCPConnectionService.shared.connectorRecoveryRows
            ) else {
                let available = MCPConnectionService.shared.connectorRecoveryRows.map(\.name).sorted()
                let suffix = available.isEmpty
                    ? "No connected services are installed."
                    : "Available services: \(available.joined(separator: ", "))."
                return "No connected service matches '\(tokens[2])'. \(suffix)"
            }
            let serviceName = MCPConnectionService.shared.connectorRecoveryRows
                .first(where: { $0.id == connector })?.name ?? connector
            let setup = await MCPConnectionService.shared.beginConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                projectRoot: projectRoot
            )
            if setup.needsCredential {
                return "\(setup.message) Open Settings > Tools to enter it in a hidden field."
            }
            return setup.message
        default:
            return "Usage: /services [status] | /services setup <service>"
        }
    }

    private func renderConnectorRows(_ rows: [ConnectorRecoveryRow]) -> String {
        guard !rows.isEmpty else {
            return "No connected services are available in this workspace."
        }
        let ready = rows.filter(\.isUsable).count
        var lines = [
            "\(rows.count) services - \(ready) connected"
                + (ready == rows.count ? "" : " - \(rows.count - ready) blocked")
        ]
        for row in rows {
            lines.append("\(row.isUsable ? "ok" : "fix") \(row.name) - \(row.statusLabel)")
            lines.append("  action: \(row.actionLabel)")
            lines.append("  detail: \(row.detail)")
        }
        return lines.joined(separator: "\n")
    }

    func appendSystemConversationMessage(_ text: String) {
        var entry = ChatEntry(kind: .assistantText, text: text, stream: .conversation)
        entry.origin = .system
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }

    private func handleLearnCommand(_ trimmed: String) {
        let args = trimmed == "/learn" ? "status" : String(trimmed.dropFirst("/learn ".count))
        let tokens = args.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let action = (tokens.first ?? "status").lowercased()
        let pipelineArgs = Array(tokens.dropFirst())
        answer(from: { [projectRoot] in
            let response = await Self.runLearnPipeline(
                projectRoot: projectRoot,
                action: action,
                args: pipelineArgs,
                outputFormat: "text"
            )
            if action == "accept" {
                SkillCatalog.shared.refresh(projectRoot: projectRoot)
            }
            return response
        }, show: appendSystemConversationMessage, failure: { response in
            action == "accept" && response == Self.noLearnResult ? response : nil
        })
    }

    private static let noLearnResult = "learn: Harn pipeline did not return a result."

    static func runLearnPipeline(
        projectRoot: String,
        action: String,
        args: [String],
        outputFormat: String
    ) async -> String {
        let runner = LightweightPipelineRunner(projectRoot: projectRoot)
        let response = try? await runner.run(
            pipeline: "knowledge/learn",
            input: .dict([
                "action": .string(action),
                "args": .list(args.map { HarnValue.string($0) }),
                "output_format": .string(outputFormat)
            ]),
            timeout: 20
        )
        let trimmed = response?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return noLearnResult
        }
        return trimmed
    }

    // MARK: - /library — prompt librarian (#241)

    private func handleLibraryCommand(_ trimmed: String) {
        let args = trimmed == "/library" ? "status" : String(trimmed.dropFirst("/library ".count))
        let tokens = args.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let response = renderLibraryCommand(tokens: tokens)
        appendSystemConversationMessage(response)
    }

    private func renderLibraryCommand(tokens: [String]) -> String {
        let store: PromptLibrarianStore
        do {
            store = try PromptLibrarianStore(projectRoot: projectRoot)
        } catch {
            return "library: \(error.localizedDescription)"
        }
        let action = (tokens.first ?? "status").lowercased()
        switch action {
        case "list", "ls":
            return renderLibraryPendingList(store: store)
        case "accept", "reject":
            return renderLibraryReviewAction(action: action, tokens: tokens, store: store)
        case "opt-out", "opt-in":
            return renderLibraryOptToggle(action: action, tokens: tokens, store: store)
        case "refresh":
            return "Run `burin headless librarian refresh` from a terminal — refresh shells out to the offline k-means pipeline and isn't safe to run from inside an active conversation."
        case "status":
            return renderLibraryStatus(store: store)
        default:
            return "Usage: /library list | accept <id> | reject <id> | opt-out <id> | opt-in <id> | refresh | status"
        }
    }

    private func renderLibraryStatus(store: PromptLibrarianStore) -> String {
        let library = PromptLibrarianLane().query(
            LibrarianQuery(
                lane: .prompts,
                projectRoot: projectRoot,
                filter: LibrarianFilter(status: "accepted")
            )
        ).compactMap { record -> PromptLibrarianFragment? in
            if case let .prompt(value) = record { return value }
            return nil
        }
        let pending = store.loadPending()
        let harvested = store.loadHarvestedConversations()
        let state = store.loadState()
        return """
        Prompt librarian: \(library.count) accepted fragment(s), \(pending.proposals.count) pending, \
        \(state.optedOut.count) opted-out.
        Harvested: \(harvested.count)/\(PromptLibrarianStore.transcriptCap) past conversations.
        Catalog: \(store.libraryPath)
        """
    }

    private func renderLibraryPendingList(store: PromptLibrarianStore) -> String {
        let pending = store.loadPending()
        guard !pending.proposals.isEmpty else { return "No pending prompt-librarian proposals." }
        var lines = ["Pending prompt-librarian proposals (\(pending.proposals.count)):"]
        for proposal in pending.proposals {
            let support = proposal.support ?? proposal.members?.count ?? 0
            lines.append("  \(proposal.id)")
            lines.append("    title=\(proposal.title) support=\(support) tokens_saved=\(proposal.tokensSaved ?? 0)")
        }
        lines.append("Accept: /library accept <id>  Reject: /library reject <id>")
        return lines.joined(separator: "\n")
    }

    private func renderLibraryReviewAction(
        action: String,
        tokens: [String],
        store: PromptLibrarianStore
    ) -> String {
        guard let id = tokens.dropFirst().first else { return "Usage: /library \(action) <id>" }
        do {
            if action == "accept" {
                let fragment = try store.acceptProposal(id: id)
                return "Accepted \(fragment.id) — promoted to the prompt library (status=\(fragment.status))."
            }
            try store.rejectProposal(id: id)
            return "Rejected \(id)."
        } catch {
            return "library \(action) failed: \(error.localizedDescription)"
        }
    }

    private func renderLibraryOptToggle(
        action: String,
        tokens: [String],
        store: PromptLibrarianStore
    ) -> String {
        guard let id = tokens.dropFirst().first else { return "Usage: /library \(action) <id>" }
        let optedOut = action == "opt-out"
        do {
            try store.setOptedOut(fragmentID: id, optedOut: optedOut)
            return optedOut ? "\(id) opted out." : "\(id) opted back in."
        } catch {
            return "library \(action) failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Command Parsing Helpers

    private struct FeedbackCommand {
        let rating: FeedbackRating
        let comment: String
    }

    private func handleFeedbackCommand(_ trimmed: String) -> FeedbackCommand? {
        if trimmed == "/good" || trimmed == "/g" || trimmed.hasPrefix("/good ") || trimmed.hasPrefix("/g ") {
            let comment = trimmed.hasPrefix("/good ") ? String(trimmed.dropFirst(6)) :
                          trimmed.hasPrefix("/g ") ? String(trimmed.dropFirst(3)) : ""
            return FeedbackCommand(rating: .good, comment: comment)
        }
        if trimmed == "/bad" || trimmed == "/b" || trimmed.hasPrefix("/bad ") || trimmed.hasPrefix("/b ") {
            let comment = trimmed.hasPrefix("/bad ") ? String(trimmed.dropFirst(5)) :
                          trimmed.hasPrefix("/b ") ? String(trimmed.dropFirst(3)) : ""
            return FeedbackCommand(rating: .bad, comment: comment)
        }
        return nil
    }

    /// Returns true if a custom slash command was handled
    func handleCustomSlashCommand(_ trimmed: String, typed: TypedMessage? = nil) -> Bool {
        guard trimmed.hasPrefix("/") else { return false }
        let parts = trimmed.dropFirst().components(separatedBy: " ")
        let cmdName = parts[0]
        guard let cmd = CustomCommandService.shared.command(named: cmdName) else { return false }

        let args = Array(parts.dropFirst())
        let resolved = CustomCommandService.shared.resolve(command: cmd, arguments: args)
        sendMessage(resolved, typed: typed)
        return true
    }

    // MARK: - Message Execution

    /// Execute a message immediately (internal)
}
