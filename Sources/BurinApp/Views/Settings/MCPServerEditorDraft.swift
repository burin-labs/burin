import Foundation

struct MCPServerEnvironmentPair: Identifiable, Equatable {
    let id: UUID
    var key: String
    var value: String

    init(id: UUID = UUID(), key: String, value: String) {
        self.id = id
        self.key = key
        self.value = value
    }
}

struct MCPServerEditorDraft: Equatable {
    var config: MCPServerConfig
    var validationError: String?
    var argsText: String
    var envPairs: [MCPServerEnvironmentPair]
    var advancedOAuthExpanded: Bool

    init(config: MCPServerConfig) {
        self.config = config
        self.validationError = nil
        self.argsText = config.arguments.joined(separator: "\n")
        self.envPairs = config.environmentVariables
            .sorted { $0.key < $1.key }
            .map { MCPServerEnvironmentPair(key: $0.key, value: $0.value) }
        self.advancedOAuthExpanded = config.hasAdvancedOAuthConfig
    }

    var inferredTransport: MCPTransport {
        config.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .stdio : .http
    }

    mutating func addEnvironmentVariable() {
        envPairs.append(MCPServerEnvironmentPair(key: "", value: ""))
    }

    mutating func removeEnvironmentVariable(id: UUID) {
        envPairs.removeAll { $0.id == id }
    }

    mutating func applyDiscovery(_ descriptor: HarnMCPDiscoveryDescriptor) {
        config.url = descriptor.endpoint
        if config.name.mcpNilIfBlank == nil {
            config.name = descriptor.name
        }
        if config.displayName.mcpNilIfBlank == nil {
            config.displayName = descriptor.name
        }
    }

    func materializedConfig() -> MCPServerConfig {
        var updated = config
        updated.transport = inferredTransport
        updated.arguments = argsText
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        updated.environmentVariables = Dictionary(
            uniqueKeysWithValues: envPairs.compactMap { pair in
                let key = pair.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { return nil }
                return (key, pair.value)
            }
        )
        if updated.transport == .http,
           updated.clientSecretID.mcpNilIfBlank == nil,
           updated.clientSecret.mcpNilIfBlank != nil {
            updated.clientSecretID = HarnMCPClientSecretStore.defaultSecretID(serverName: updated.name)
        }
        return updated
    }
}
