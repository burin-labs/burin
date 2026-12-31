//
//  ConversationManager+SlashCommands.swift
//  burin
//
//  Chat slash-command helpers whose behavior is shared by the IDE input
//  surface and the generated command catalog.
//

import Foundation
import BurinCore

extension ConversationManager {
    static let builtInSlashCommandNames: Set<String> = [
        "/bad",
        "/clear",
        "/compact",
        "/connectors",
        "/goal",
        "/good",
        "/harn-skills",
        "/help",
        "/keys",
        "/learn",
        "/library",
        "/model",
        "/plan",
        "/services",
        "/redo",
        "/report",
        "/skill",
        "/skills",
        "/theme",
        "/undo"
    ]

    func handleModelCommand(_ trimmed: String) {
        appendSystemConversationMessage(renderModelCommand(trimmed))
    }

    func handleKeysCommand(_ trimmed: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            appendSystemConversationMessage(await renderKeysCommand(trimmed))
        }
    }

    func renderModelCommand(_ trimmed: String) -> String {
        let tokens = Self.slashTokens(trimmed)
        let args = Array(tokens.dropFirst())
        guard let first = args.first?.lowercased() else {
            return renderCurrentModel()
        }

        switch first {
        case "current", "status":
            return renderCurrentModel()
        case "list", "ls":
            return renderModelAliases()
        case "set":
            guard let requested = args.dropFirst().first else {
                return "Usage: /model <alias> | /model set <alias> | /model list"
            }
            return selectModel(named: requested)
        default:
            return selectModel(named: args[0])
        }
    }

    func renderKeysCommand(_ trimmed: String, credentials: BurinCredentialProviding? = nil) async -> String {
        let credentials = credentials ?? BurinCredentialClient.shared
        let tokens = Self.slashTokens(trimmed)
        let action = (tokens.dropFirst().first ?? "list").lowercased()

        switch action {
        case "list", "ls":
            let accounts = await BurinCredentialClient.shared.listAccounts()
            return renderCredentialAccounts(accounts)
        case "get", "status":
            guard let provider = tokens.dropFirst(2).first else {
                return "Usage: /keys get <provider>"
            }
            return await renderCredentialStatus(provider)
        case "set":
            guard tokens.count >= 4 else {
                return "Usage: /keys set <provider> <value>"
            }
            let account = credentialAccount(for: tokens[2])
            let value = tokens.dropFirst(3).joined(separator: " ")
            switch await SavedKeyGuard.loss(of: account, whenSaving: value, in: credentials) {
            case .savedKey:
                return "A different key for \(account) is already saved, so nothing changed. "
                    + "To replace it, run /keys delete \(account) first."
            case .unknown:
                return "Burin could not check for a saved \(account) key, so nothing changed. Try again."
            case .none:
                break
            }
            await credentials.set(account, value: value)
            return "Credential for \(account) saved. The value was not echoed."
        case "delete", "rm", "unset":
            guard let provider = tokens.dropFirst(2).first else {
                return "Usage: /keys delete <provider>"
            }
            let account = credentialAccount(for: provider)
            await BurinCredentialClient.shared.delete(account)
            return "Credential for \(account) deleted."
        default:
            return "Usage: /keys list | get <provider> | set <provider> <value> | delete <provider>"
        }
    }

    private func renderCurrentModel() -> String {
        let model = ModelRegistry.shared.selectedModel
        return """
        Current model: \(model.name)
        Provider: \(model.provider.rawValue)
        ID: \(model.id)
        Use /model list to see aliases.
        """
    }

    private func renderModelAliases() -> String {
        let aliases = ProviderRegistry.shared.aliases()
        let grouped = Dictionary(grouping: aliases, by: \.provider)
        var lines = [renderCurrentModel(), "", "Model aliases:"]
        for provider in grouped.keys.sorted() {
            let names = (grouped[provider] ?? []).map(\.name).sorted()
            let shown = names.prefix(10).joined(separator: ", ")
            let more = names.count > 10 ? " (+\(names.count - 10) more)" : ""
            lines.append("  \(provider): \(shown)\(more)")
        }
        lines.append("")
        lines.append("Use /model <alias> or /model set <alias>.")
        return lines.joined(separator: "\n")
    }

    private func selectModel(named requested: String) -> String {
        guard let match = modelMatch(named: requested) else {
            return "Unknown model or alias: \(requested). Use /model list."
        }
        let registry = ModelRegistry.shared
        guard registry.selectModel(match.model) else {
            return registry.selectionRefusal?.message ?? "The model could not be selected."
        }
        let aliasText = match.alias.map { " via alias \($0)" } ?? ""
        return """
        Model switched to \(match.model.name)\(aliasText).
        Provider: \(match.model.provider.rawValue)
        ID: \(match.model.id)
        """
    }

    private func modelMatch(named requested: String) -> (model: LLMModel, alias: String?)? {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowercased = trimmed.lowercased()
        let registry = ModelRegistry.shared

        if let resolved = ProviderRegistry.shared.resolve(modelID: trimmed),
           let provider = LLMProviderType.fromRegistryName(resolved.provider),
           let model = registry.model(id: resolved.modelID, provider: provider)
            ?? registry.allModels.first(where: { $0.id == resolved.modelID && $0.provider == provider }) {
            return (model, resolved.alias)
        }

        if let model = registry.allModels.first(where: {
            $0.id.lowercased() == lowercased || $0.name.lowercased() == lowercased
        }) {
            return (model, nil)
        }
        return nil
    }

    private func renderCredentialAccounts(_ accounts: [String]) -> String {
        let stored = Set(accounts)
        let known = knownCredentialAccounts()
        var lines = ["Credential accounts:"]
        for account in known {
            lines.append("  \(stored.contains(account) ? "set" : "unset") \(account)")
        }
        let extra = stored.subtracting(known).sorted()
        if !extra.isEmpty {
            lines.append("  other stored accounts: \(extra.joined(separator: ", "))")
        }
        lines.append("")
        lines.append("Values are never shown. Use /keys get <provider> to check one account.")
        return lines.joined(separator: "\n")
    }

    private func renderCredentialStatus(_ provider: String) async -> String {
        let account = credentialAccount(for: provider)
        let providerInfo = ProviderRegistry.shared.provider(named: provider)
            ?? ProviderRegistry.shared.provider(named: account)
        if let envKey = providerInfo?.authEnvKeys.first(where: {
            ProcessInfo.processInfo.environment[$0]?.isEmpty == false
        }) {
            return "Credential for \(account) is available from environment variable \(envKey)."
        }
        let stored = await BurinCredentialClient.shared.get(account)
        if stored?.isEmpty == false {
            return "Credential for \(account) is set in the local credential store."
        }
        return "Credential for \(account) is not set."
    }

    private func knownCredentialAccounts() -> [String] {
        let accounts = ProviderRegistry.shared.providers()
            .filter(\.requiresAPIKey)
            .map { provider -> String in
                if let providerType = LLMProviderType.fromRegistryName(provider.name) {
                    return providerType.credentialAccount
                }
                return provider.name
            }
        return Array(Set(accounts)).sorted()
    }

    private func credentialAccount(for provider: String) -> String {
        let normalized = provider
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if let providerType = LLMProviderType.fromRegistryName(normalized) {
            return providerType.credentialAccount
        }
        if let knownProvider = ProviderRegistry.shared.provider(named: normalized),
           let providerType = LLMProviderType.fromRegistryName(knownProvider.name) {
            return providerType.credentialAccount
        }
        return normalized
    }

    static func slashTokens(_ input: String) -> [String] {
        input.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    }
}
