import Foundation

public struct MCPConfigDocument: Equatable, Sendable, Decodable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let defaultEnabled: Bool
    public let servers: [String: MCPConfigServer]
    public let items: [MCPConfigAllowlistItem]

    public init(
        schemaVersion: Int = MCPConfigDocument.currentSchemaVersion,
        defaultEnabled: Bool = true,
        servers: [String: MCPConfigServer] = [:],
        items: [MCPConfigAllowlistItem] = []
    ) {
        self.schemaVersion = schemaVersion
        self.defaultEnabled = defaultEnabled
        self.servers = servers
        self.items = items
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        self.defaultEnabled = try container.decodeIfPresent(Bool.self, forKey: .defaultEnabled) ?? true
        self.servers = try container.decodeIfPresent([String: MCPConfigServer].self, forKey: .mcpServers) ?? [:]
        self.items = try container.decodeIfPresent([MCPConfigAllowlistItem].self, forKey: .items) ?? []
    }

    public static func decode(from data: Data) throws -> MCPConfigDocument {
        try JSONDecoder().decode(MCPConfigDocument.self, from: data)
    }

    /// Servers in the canonical order used by every runtime and settings projection.
    public var orderedServers: [(key: String, value: MCPConfigServer)] {
        servers.sorted { $0.key < $1.key }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case defaultEnabled
        case mcpServers
        case items
    }
}

public struct MCPConfigServer: Equatable, Sendable, Decodable {
    public let command: String?
    public let args: [String]
    public let env: [String: String]
    public let transport: String?
    public let url: String?
    public let clientId: String?
    public let clientSecret: String?
    public let clientSecretID: String?
    public let scopes: String?
    public let protocolMode: String?
    public let protocolVersion: String?
    public let eagerSchemas: Bool

    public init(
        command: String? = nil,
        args: [String] = [],
        env: [String: String] = [:],
        transport: String? = nil,
        url: String? = nil,
        clientId: String? = nil,
        clientSecret: String? = nil,
        clientSecretID: String? = nil,
        scopes: String? = nil,
        protocolMode: String? = nil,
        protocolVersion: String? = nil,
        eagerSchemas: Bool = false
    ) {
        self.command = command
        self.args = args
        self.env = env
        self.transport = transport
        self.url = url
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.clientSecretID = clientSecretID
        self.scopes = scopes
        self.protocolMode = protocolMode
        self.protocolVersion = protocolVersion
        self.eagerSchemas = eagerSchemas
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.command = try container.decodeIfPresent(String.self, forKey: .command)
        self.args = try container.decodeIfPresent([String].self, forKey: .args) ?? []
        self.env = try container.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        self.transport = try container.decodeIfPresent(String.self, forKey: .transport)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        let auth = try container.decodeIfPresent(MCPConfigServerAuth.self, forKey: .auth)
        let clientId = try Self.decodeFirstString(
            from: container,
            keys: [.clientId, .clientIdSnake, .clientIdHyphen]
        )
        self.clientId = auth?.clientId ?? clientId
        self.clientSecret = try container.decodeIfPresent(String.self, forKey: .clientSecret)
        let clientSecretID = try Self.decodeFirstString(
            from: container,
            keys: [.clientSecretID, .clientSecretIDSnake, .clientSecretIDHyphen, .clientSecretRefSnake, .clientSecretRef]
        )
        self.clientSecretID = auth?.clientSecretID ?? clientSecretID
        let scopes = try Self.decodeFirstString(from: container, keys: [.scopes, .scope])
        self.scopes = auth?.scopes ?? scopes
        self.protocolMode = try container.decodeIfPresent(String.self, forKey: .protocolMode)
            ?? container.decodeIfPresent(String.self, forKey: .protocolModeSnake)
        self.protocolVersion = try container.decodeIfPresent(String.self, forKey: .protocolVersion)
            ?? container.decodeIfPresent(String.self, forKey: .protocolVersionSnake)
        self.eagerSchemas = try container.decodeIfPresent(Bool.self, forKey: .eagerSchemas)
            ?? container.decodeIfPresent(Bool.self, forKey: .eagerSchemasSnake)
            ?? false
    }

    public var effectiveTransport: String {
        if let transport = transport?.trimmingCharacters(in: .whitespacesAndNewlines),
           !transport.isEmpty {
            return transport
        }
        if let url = url?.trimmingCharacters(in: .whitespacesAndNewlines),
           !url.isEmpty {
            return "http"
        }
        return "stdio"
    }

    public var isHTTPTransport: Bool {
        effectiveTransport.lowercased().contains("http")
    }

    private enum CodingKeys: String, CodingKey {
        case command
        case args
        case env
        case transport
        case url
        case auth
        case clientId
        case clientIdSnake = "client_id"
        case clientIdHyphen = "client-id"
        case clientSecret
        case clientSecretID
        case clientSecretIDSnake = "client_secret_id"
        case clientSecretIDHyphen = "client-secret-id"
        case clientSecretRefSnake = "client_secret_ref"
        case clientSecretRef
        case scopes
        case scope
        case protocolMode
        case protocolModeSnake = "protocol_mode"
        case protocolVersion
        case protocolVersionSnake = "protocol_version"
        case eagerSchemas
        case eagerSchemasSnake = "eager_schemas"
    }

    private static func decodeFirstString(
        from container: KeyedDecodingContainer<CodingKeys>,
        keys: [CodingKeys]
    ) throws -> String? {
        for key in keys {
            if let value = try container.decodeIfPresent(String.self, forKey: key) {
                return value
            }
        }
        return nil
    }
}

private struct MCPConfigServerAuth: Equatable, Sendable, Decodable {
    let clientId: String?
    let clientSecretID: String?
    let scopes: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.clientId = try Self.decodeFirstString(from: container, keys: [.clientIdSnake, .clientId, .clientIdHyphen])
        self.clientSecretID = try Self.decodeFirstString(
            from: container,
            keys: [.clientSecretIDSnake, .clientSecretID, .clientSecretIDHyphen, .clientSecretRefSnake, .clientSecretRef]
        )
        self.scopes = try Self.decodeFirstString(from: container, keys: [.scopes, .scope])
    }

    private enum CodingKeys: String, CodingKey {
        case clientIdSnake = "client_id"
        case clientId
        case clientIdHyphen = "client-id"
        case clientSecretIDSnake = "client_secret_id"
        case clientSecretID
        case clientSecretIDHyphen = "client-secret-id"
        case clientSecretRefSnake = "client_secret_ref"
        case clientSecretRef
        case scopes
        case scope
    }

    private static func decodeFirstString(
        from container: KeyedDecodingContainer<CodingKeys>,
        keys: [CodingKeys]
    ) throws -> String? {
        for key in keys {
            if let value = try container.decodeIfPresent(String.self, forKey: key) {
                return value
            }
        }
        return nil
    }
}

public enum MCPConfigItemKind: String, CaseIterable, Equatable, Sendable, Codable {
    case tool
    case resource
    case prompt

    public init?(catalogValue: String) {
        switch catalogValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "tool", "tools":
            self = .tool
        case "resource", "resources":
            self = .resource
        case "prompt", "prompts":
            self = .prompt
        default:
            return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard let kind = Self(catalogValue: rawValue) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown MCP item kind '\(rawValue)'"
            )
        }
        self = kind
    }
}

public struct MCPConfigAllowlistItem: Equatable, Sendable, Codable {
    public let server: String
    public let kind: MCPConfigItemKind
    public let name: String
    public let enabled: Bool

    public init(server: String, kind: MCPConfigItemKind, name: String, enabled: Bool) {
        self.server = server
        self.kind = kind
        self.name = name
        self.enabled = enabled
    }
}
