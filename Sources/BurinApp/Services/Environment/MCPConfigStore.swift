//
//  MCPConfigStore.swift
//  burin
//
//  Thin file-backed store for MCP server definitions and item allowlist
//  decisions. Harn owns live MCP connections, auth, catalog projection, and
//  dispatch; this store only reads and writes mcp.json.
//
//  Several projects can be open at once. What a project gets is read from its
//  own files and its own trust each time it asks. `servers` is only the list
//  Settings shows, for the project of the window Settings follows.
//

import Foundation
import os
import SwiftUI
import BurinCore

private let mcpConfigLog = Logger(subsystem: "com.burin.code", category: "MCPConfig")

// MARK: - MCP server config

enum MCPTransport: String, Codable, Equatable {
    case stdio
    case http
}

enum MCPServerProtocolMode: String, Codable, Equatable {
    case legacy
    case rc
}

enum MCPConnectionState: String, Codable, Equatable {
    case disconnected
    case connecting
    case connected
    case needsAuth
    case error

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .disconnected
    }
}

struct MCPServerConfig: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String = ""
    var displayName: String = ""
    var transport: MCPTransport = .stdio
    // stdio fields
    var command: String = ""
    var arguments: [String] = []
    var environmentVariables: [String: String] = [:]
    // http fields (Harn owns live auth + token storage)
    var url: String = ""
    var connectionState: MCPConnectionState = .disconnected
    var isOAuthConnected: Bool = false
    var statusMessage: String = ""
    var lastError: String?
    var protocolMode: MCPServerProtocolMode?
    var configuredProtocolVersion: String?
    var eagerSchemas: Bool = false
    var negotiatedProtocolVersion: String?
    var sessionId: String?
    var tokenExpiresAt: Date?
    /// "Logged in as …" identity resolved by Harn on a successful connect
    /// `nil` when unknown. Optional → decodes as
    /// `nil` for configs written before this field existed.
    var identityString: String?
    var requiredScopes: [String] = []
    var clientId: String = ""
    var clientSecretID: String = ""
    /// Pending replacement entered in the editor. Saved to Harn's secret store,
    /// then cleared from memory; never written to mcp.json.
    var clientSecret: String = ""
    var oauthScopes: String = ""
    var isPreconfigured: Bool = false

    var effectiveDisplayName: String {
        displayName.isEmpty ? name : displayName
    }

    var hasAdvancedOAuthConfig: Bool {
        clientId.mcpNilIfBlank != nil ||
            clientSecretID.mcpNilIfBlank != nil ||
            clientSecret.mcpNilIfBlank != nil ||
            oauthScopes.mcpNilIfBlank != nil
    }
}

/// Preconfigured HTTP MCP servers available for one-click setup. Harn owns
/// the canonical catalog of well-known MCP servers (`mcp_presets.toml` in
/// harn-vm, surfaced via `harn mcp presets --json`); Burin has no hardcoded
/// list of its own so the IDE and the Rust TUI read the same source of
/// truth. See `MCPConfigStore.loadPreconfiguredServers()`.
struct PreconfiguredMCPServer: Identifiable {
    let id: String
    let name: String
    let url: String
    let description: String
    let icon: String
    let scopes: String?
    let clientId: String?
}

// MARK: - Config store

@MainActor
class MCPConfigStore: ObservableObject {
    static let shared = MCPConfigStore()

    /// The servers Settings shows for `shownProject`. Never what a turn gets.
    @Published private(set) var servers: [MCPServerConfig] = []
    @Published private(set) var preconfiguredServers: [PreconfiguredMCPServer] = []

    private let fileManager: FileManager
    private let userConfigURL: URL
    private let clientSecretStore: MCPClientSecretStoring
    private let trustStore: WorkspaceTrustStore
    private var userServerNames = Set<String>()
    private var projectServerNames = Set<String>()
    private(set) var shownProject: String?

    private init() {
        self.fileManager = .default
        self.userConfigURL = URL(fileURLWithPath: BurinPlatformPaths.burinDirectory, isDirectory: true)
            .appendingPathComponent("mcp.json")
        self.clientSecretStore = HarnMCPClientSecretStore()
        self.trustStore = .shared
        loadConfigs()
    }

    init(
        configDirectory: URL,
        fileManager: FileManager = .default,
        clientSecretStore: MCPClientSecretStoring = HarnMCPClientSecretStore(),
        trustStore: WorkspaceTrustStore = .shared
    ) {
        self.fileManager = fileManager
        self.userConfigURL = configDirectory.appendingPathComponent("mcp.json")
        self.clientSecretStore = clientSecretStore
        self.trustStore = trustStore
        loadConfigs()
    }

    // MARK: - Persistence

    func loadConfigs() {
        shownProject = nil
        projectServerNames = []
        userServerNames = serverNames(in: userConfigURL)
        servers = loadServers(from: [userConfigURL], projectRoot: nil)
    }

    // MARK: - CRUD

    /// Adds or replaces one of the person's own servers. Only that entry is
    /// written, so a project's server never reaches the person's file. A new
    /// sign-in secret is stored for `projectRoot`.
    func saveUserServer(_ server: MCPServerConfig, projectRoot: String) {
        var saved = server
        if saved.transport == .http,
           saved.clientSecretID.mcpNilIfBlank == nil,
           saved.clientSecret.mcpNilIfBlank != nil {
            saved.clientSecretID = HarnMCPClientSecretStore.defaultSecretID(serverName: saved.name)
        }
        let previousName = servers.first { $0.id == server.id && isUserConfigured($0) }?.name
        do {
            let entry = try serverObject(saved, projectRoot: projectRoot)
            try editUserServers { entries in
                if let previousName { entries.removeValue(forKey: previousName) }
                entries[saved.name] = entry
            }
        } catch {
            logSaveFailure(error)
            return
        }
        if let previousName { userServerNames.remove(previousName) }
        userServerNames.insert(saved.name)
        saved.clientSecret = ""
        guard !projectServerNames.contains(saved.name) else { return }
        servers.removeAll { $0.id != saved.id && $0.name == saved.name }
        if let index = servers.firstIndex(where: { $0.id == saved.id }) {
            servers[index] = saved
        } else {
            servers.append(saved)
        }
    }

    /// Shows a server's new connection state. Does nothing when Settings has
    /// moved to another project, which may have a server of the same name.
    func updateShownServer(_ server: MCPServerConfig, projectRoot: String) {
        guard shownProject == projectRoot,
              let index = servers.firstIndex(where: { $0.id == server.id })
                ?? servers.firstIndex(where: { $0.name == server.name }) else { return }
        var shown = server
        shown.id = servers[index].id
        servers[index] = shown
    }

    func removeServer(id: UUID) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        if isUserConfigured(server) {
            do {
                try editUserServers { $0.removeValue(forKey: server.name) }
            } catch {
                logSaveFailure(error)
                return
            }
            userServerNames.remove(server.name)
        }
        servers.removeAll { $0.id == id }
    }

    private func editUserServers(_ edit: (inout [String: Any]) -> Void) throws {
        var object = try loadConfigObject(at: userConfigURL) ?? [:]
        var entries = object["mcpServers"] as? [String: Any] ?? [:]
        edit(&entries)
        object["mcpServers"] = entries
        try writeJSONObject(object, to: userConfigURL)
    }

    private func logSaveFailure(_ error: Error) {
        mcpConfigLog.error("Failed to save MCP config file \(self.userConfigURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
    }

    func server(named name: String, transport: MCPTransport) -> MCPServerConfig? {
        servers.first(where: { $0.name == name && $0.transport == transport })
    }

    func isUserConfigured(_ server: MCPServerConfig) -> Bool {
        userServerNames.contains(server.name) && !projectServerNames.contains(server.name)
    }

    /// Loads Harn's one-click MCP server catalog (`harn mcp presets
    /// --json`). Harn is the single source of truth for well-known MCP
    /// servers, so there is no hardcoded fallback here: a fetch failure
    /// simply leaves `preconfiguredServers` empty.
    func loadPreconfiguredServers(projectRoot: String) async {
        preconfiguredServers = await fetchMCPPresetCatalog(projectRoot: projectRoot)
    }

    func clientID(for preconfiguredServerID: String) -> String? {
        preconfiguredServers.first(where: { $0.id == preconfiguredServerID })?.clientId
    }

    // MARK: - File-based config loading

    /// The servers `projectRoot` may use now: the person's own, and the
    /// project's while that folder is trusted.
    func servers(for projectRoot: String) -> [MCPServerConfig] {
        loadServers(from: configURLs(projectRoot: projectRoot), projectRoot: projectRoot)
    }

    /// Shows a project's servers in Settings.
    func showServers(of projectRoot: String) {
        shownProject = projectRoot
        userServerNames = serverNames(in: userConfigURL)
        projectServerNames = trustedProjectConfigURL(projectRoot: projectRoot).map(serverNames(in:)) ?? []
        servers = servers(for: projectRoot)
    }

    /// Rereads the shown list after a project's trust changed.
    func reloadShownServers(of projectRoot: String) {
        if shownProject == projectRoot { showServers(of: projectRoot) }
    }

    func clientSecret(for server: MCPServerConfig, projectRoot: String) throws -> String? {
        guard let secretID = server.clientSecretID.mcpNilIfBlank else {
            return nil
        }
        return try clientSecretStore.clientSecret(
            secretID: secretID,
            projectRoot: projectRoot
        )?.mcpNilIfBlank
    }

    func catalogRequestParams(projectRoot: String) throws -> ACPValue {
        let paths = configURLs(projectRoot: projectRoot)
        let documents = try paths.compactMap { try loadConfigObject(at: $0) }

        var params: [String: Any] = [:]
        if let userDocument = try loadConfigObject(at: userConfigURL) {
            params["allowlist"] = userDocument
        }
        if let projectURL = trustedProjectConfigURL(projectRoot: projectRoot),
           let projectDocument = try loadConfigObject(at: projectURL) {
            params["overlay"] = projectDocument
        }
        params["advertised"] = advertisedCatalogItems(from: documents)

        guard let value = ACPValue(jsonObject: params) else {
            throw MCPConnectionError.invalidACPResponse("Could not encode mcp/catalog params.")
        }
        return value
    }

    func setUserItemEnabled(_ decision: MCPItemDecision) throws {
        var object = try loadConfigObject(at: userConfigURL) ?? [:]
        object["schemaVersion"] = object["schemaVersion"] ?? 1
        object["defaultEnabled"] = object["defaultEnabled"] ?? true
        let defaultEnabled = object["defaultEnabled"] as? Bool ?? true

        let existing = object["items"] as? [[String: Any]] ?? []
        var items: [[String: Any]] = []
        for item in existing where !sameItem(item, as: decision) {
            try validateAllowlistItem(item)
            items.append(item)
        }
        if decision.enabled != defaultEnabled {
            items.append([
                "server": decision.server,
                "kind": decision.kind.rawValue,
                "name": decision.name,
                "enabled": decision.enabled
            ])
        }
        items.sort { left, right in
            allowlistSortKey(left) < allowlistSortKey(right)
        }
        object["items"] = items
        try writeJSONObject(object, to: userConfigURL)
    }

    /// Validate a config has minimum required fields.
    func validate(_ config: MCPServerConfig) -> String? {
        if config.name.trimmingCharacters(in: .whitespaces).isEmpty { return SettingsL10n.MCP.nameRequired }
        if config.transport == .stdio,
           config.command.trimmingCharacters(in: .whitespaces).isEmpty {
            return SettingsL10n.MCP.commandRequired
        }
        if config.transport == .http,
           config.url.trimmingCharacters(in: .whitespaces).isEmpty {
            return SettingsL10n.MCP.urlRequired
        }
        if config.transport == .http,
           config.clientId.mcpNilIfBlank == nil,
           config.clientSecretID.mcpNilIfBlank != nil || config.clientSecret.mcpNilIfBlank != nil {
            return SettingsL10n.MCP.clientIdRequiredForSecret
        }
        return nil
    }

    // MARK: - JSON helpers

    private func configURLs(projectRoot: String) -> [URL] {
        [userConfigURL] + [trustedProjectConfigURL(projectRoot: projectRoot)].compactMap(\.self)
    }

    private func trustedProjectConfigURL(projectRoot: String) -> URL? {
        guard !projectRoot.isEmpty, trustStore.allowsProjectPrograms(in: projectRoot) else { return nil }
        return Self.projectConfigURL(projectRoot: projectRoot)
    }

    private static func projectConfigURL(projectRoot: String) -> URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("mcp.json")
    }

    private func loadServers(from urls: [URL], projectRoot: String?) -> [MCPServerConfig] {
        var orderedNames: [String] = []
        var byName: [String: MCPServerConfig] = [:]

        for url in urls {
            guard let document = try? loadConfigDocument(at: url) else {
                continue
            }
            for (name, entry) in document.orderedServers {
                guard let server = serverConfig(name: name, entry: entry, projectRoot: projectRoot) else {
                    continue
                }
                if byName[name] == nil {
                    orderedNames.append(name)
                }
                byName[name] = server
            }
        }

        return orderedNames.compactMap { byName[$0] }
    }

    private func serverNames(in url: URL) -> Set<String> {
        guard let document = try? loadConfigDocument(at: url) else {
            return []
        }
        return Set(document.servers.keys)
    }

    private func loadConfigObject(at url: URL) throws -> [String: Any]? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MCPConnectionError.invalidACPResponse("\(url.path) must contain a JSON object.")
        }
        return object
    }

    private func loadConfigDocument(at url: URL) throws -> MCPConfigDocument? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try MCPConfigDocument.decode(from: Data(contentsOf: url))
    }

    private func writeJSONObject(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        var body = data
        body.append(0x0A)

        let directory = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporaryURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        try body.write(to: temporaryURL, options: .atomic)
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: temporaryURL)
        } else {
            try fileManager.moveItem(at: temporaryURL, to: url)
        }
    }

    private func serverConfig(name: String, entry: MCPConfigServer, projectRoot: String?) -> MCPServerConfig? {
        let transport: MCPTransport = entry.isHTTPTransport ? .http : .stdio
        if transport == .stdio {
            guard let command = entry.command else { return nil }
            let args = projectRoot.map {
                MCPFilesystemConfig.normalizedArguments(entry.args, projectRoot: $0)
            } ?? entry.args
            var server = MCPServerConfig(
                name: name,
                displayName: name,
                command: command,
                arguments: args,
                environmentVariables: entry.env
            )
            server.eagerSchemas = entry.eagerSchemas
            applyProtocolConfig(entry, to: &server)
            return server
        }

        guard let url = entry.url else { return nil }
        var server = MCPServerConfig(
            name: name,
            displayName: name,
            transport: .http,
            url: url,
            clientId: entry.clientId ?? "",
            clientSecretID: entry.clientSecretID ?? "",
            oauthScopes: entry.scopes ?? "",
            isPreconfigured: false
        )
        server.eagerSchemas = entry.eagerSchemas
        applyProtocolConfig(entry, to: &server)
        return server
    }

    private func serverObject(_ server: MCPServerConfig, projectRoot: String) throws -> [String: Any] {
        var object: [String: Any] = [:]
        switch server.transport {
        case .stdio:
            object["command"] = server.command
            object["args"] = server.arguments
            if !server.environmentVariables.isEmpty {
                object["env"] = server.environmentVariables
            }
        case .http:
            object["transport"] = "http"
            object["url"] = server.url
            var auth: [String: Any] = [:]
            let pendingSecret = server.clientSecret.mcpNilIfBlank
            let secretID = server.clientSecretID.mcpNilIfBlank
            if let clientId = server.clientId.mcpNilIfBlank {
                auth["mode"] = "byo"
                auth["client_id"] = clientId
            }
            if let secretID {
                auth["mode"] = "byo"
                auth["client_secret_id"] = secretID
                if let pendingSecret {
                    try clientSecretStore.setClientSecret(
                        pendingSecret,
                        secretID: secretID,
                        projectRoot: projectRoot
                    )
                }
            }
            if let scopes = server.oauthScopes.mcpNilIfBlank {
                auth["scopes"] = scopes
            }
            if !auth.isEmpty {
                object["auth"] = auth
            }
        }
        if let protocolMode = server.protocolMode {
            object["protocolMode"] = protocolMode.rawValue
        }
        if let protocolVersion = server.configuredProtocolVersion.mcpNilIfBlank {
            object["protocolVersion"] = protocolVersion
        }
        if server.eagerSchemas {
            object["eagerSchemas"] = true
        }
        return object
    }

    private func advertisedCatalogItems(from documents: [[String: Any]]) -> [String: [[String: String]]] {
        var byServer: [String: [[String: String]]] = [:]
        var seen = Set<String>()
        for document in documents {
            guard let items = document["items"] as? [[String: Any]] else { continue }
            for item in items {
                guard let server = item["server"] as? String,
                      let kindRaw = item["kind"] as? String,
                      let kind = MCPItemKind(catalogValue: kindRaw),
                      let name = item["name"] as? String else {
                    continue
                }
                let key = "\(server)\u{0}\(kind.rawValue)\u{0}\(name)"
                guard seen.insert(key).inserted else { continue }
                byServer[server, default: []].append([
                    "kind": kind.rawValue,
                    "name": name
                ])
            }
        }
        return byServer
    }

    private func sameItem(_ item: [String: Any], as decision: MCPItemDecision) -> Bool {
        guard let server = item["server"] as? String,
              let kindRaw = item["kind"] as? String,
              let kind = MCPItemKind(catalogValue: kindRaw),
              let name = item["name"] as? String else {
            return false
        }
        return server == decision.server && kind == decision.kind && name == decision.name
    }

    private func validateAllowlistItem(_ item: [String: Any]) throws {
        guard item["server"] is String,
              (item["kind"] as? String).flatMap(MCPItemKind.init(catalogValue:)) != nil,
              item["name"] is String,
              item["enabled"] is Bool else {
            throw MCPConnectionError.invalidACPResponse("mcp.json items must contain server, kind, name, and enabled.")
        }
    }

    private func allowlistSortKey(_ item: [String: Any]) -> String {
        let server = item["server"] as? String ?? ""
        let kind = item["kind"] as? String ?? ""
        let name = item["name"] as? String ?? ""
        return "\(server)\u{0}\(kind)\u{0}\(name)"
    }

    private func applyProtocolConfig(_ entry: MCPConfigServer, to server: inout MCPServerConfig) {
        let protocolMode = entry.protocolMode
        let protocolVersion = entry.protocolVersion
        if let protocolMode,
           let mode = MCPServerProtocolMode(rawValue: protocolMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            server.protocolMode = mode
        } else if protocolVersion == HarnProtocolConstants.mcpProtocolVersion {
            // The unified published version is the former draft wire shape.
            server.protocolMode = .rc
        }
        server.configuredProtocolVersion = protocolVersion
    }
}
