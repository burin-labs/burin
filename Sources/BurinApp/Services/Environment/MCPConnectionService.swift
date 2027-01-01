//
//  MCPConnectionService.swift
//  burin
//

import Foundation
import AppKit
import os
import BurinCore

private let mcpConnectionLogger = Logger(subsystem: "com.burin.code", category: "MCPConnection")
private let legacyLocalTokenAccountPrefix = "mcp-local-"

private func runHarnCLI(
    arguments: [String],
    projectRoot: String,
    currentDirectory: String? = nil,
    environment: [String: String],
    timeoutSeconds: TimeInterval = 10
) async -> BoundedCLIProcessResult {
    guard let binaryPath = HarnVMBridge.findHarnBinary(config: HarnVMConfig(extraEnvironment: environment)) else {
        return BoundedCLIProcessResult(output: MCPConnectionError.harnBinaryNotFound.localizedDescription, exitCode: -1)
    }
    return await BoundedCLIProcessRunner.run(
        binaryPath: binaryPath,
        arguments: arguments,
        projectRoot: currentDirectory ?? projectRoot,
        environment: environment,
        timeoutSeconds: timeoutSeconds
    )
}

@MainActor
func harnLaunchContext(projectRoot requestedRoot: String) -> HarnLaunchContext {
    let projectRoot = requestedRoot.mcpNilIfBlank ?? NSHomeDirectory()
    var environment = ProcessInfo.processInfo.environment
    for (key, value) in HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot) {
        environment[key] = value
    }
    if environment["TERM"] == nil {
        environment["TERM"] = "dumb"
    }
    if environment["LANG"] == nil {
        environment["LANG"] = "en_US.UTF-8"
    }
    let binaryPath = HarnVMBridge.findHarnBinary(config: HarnVMConfig(extraEnvironment: environment))
    return HarnLaunchContext(
        binaryPath: binaryPath ?? "",
        projectRoot: projectRoot,
        environment: environment
    )
}

/// Fetches Harn's canonical well-known MCP server catalog
/// (`harn mcp presets --json`, backed by `mcp_presets.toml` in harn-vm)
/// and maps HTTP presets into one-click OAuth servers. Harn owns this
/// catalog — the same source the Rust TUI reads — so there is no
/// hardcoded fallback: any failure to find the binary, run it, or decode
/// its output simply leaves the list empty.
@MainActor
func fetchMCPPresetCatalog(projectRoot: String) async -> [PreconfiguredMCPServer] {
    let context = harnLaunchContext(projectRoot: projectRoot)
    guard !context.binaryPath.isEmpty else {
        mcpConnectionLogger.error("harn binary not found; preconfigured MCP server list will be empty.")
        return []
    }
    let result = await runHarnCLI(
        arguments: ["mcp", "presets", "--json"],
        projectRoot: context.projectRoot,
        environment: context.environment,
        timeoutSeconds: 20
    )
    guard result.exitCode == 0 else {
        mcpConnectionLogger.error("harn mcp presets --json failed: \(result.output, privacy: .private(mask: .hash))")
        return []
    }
    do {
        let payload = try HarnJsonEnvelopeDecoder.decode(HarnMCPPresetsPayload.self, from: result.output)
        return payload.presets.compactMap(PreconfiguredMCPServer.init(preset:))
    } catch {
        mcpConnectionLogger.error("Failed to decode harn mcp presets --json: \(error.localizedDescription, privacy: .public)")
        return []
    }
}

@MainActor
final class MCPConnectionService: ObservableObject {
    static let shared = MCPConnectionService()
    nonisolated static let localRedirectURI = "burin://mcp/oauth"

    @Published private(set) var catalog: MCPCatalog = .empty
    @Published private(set) var catalogIsLoading = false
    @Published private(set) var catalogError: String?
    @Published private(set) var connectorRecoveryRows: [ConnectorRecoveryRow] = []
    @Published private(set) var connectorRecoveryError: String?
    @Published private(set) var connectorSetupPresentations: [String: ConnectorSetupPresentation] = [:]

    private let mcpStore: MCPConfigStore
    private var pendingAuthorizations: [String: PendingHarnAuthorization] = [:]
    private var pendingConnectorCredentialAccounts: [String: ConnectorCredentialAccount] = [:]
    private var activeConnectorSetups: Set<String> = []

    init(mcpStore: MCPConfigStore = .shared) {
        self.mcpStore = mcpStore
    }

    func updateConnectorSetupPresentation(_ presentation: ConnectorSetupPresentation) {
        connectorSetupPresentations[presentation.connector] = presentation
    }

    func removeConnectorSetupPresentation(for connector: String) {
        connectorSetupPresentations.removeValue(forKey: connector)
    }

    func pendingConnectorCredentialAccount(for connector: String) -> ConnectorCredentialAccount? {
        pendingConnectorCredentialAccounts[connector]
    }

    func setPendingConnectorCredentialAccount(
        _ account: ConnectorCredentialAccount,
        for connector: String
    ) {
        pendingConnectorCredentialAccounts[connector] = account
    }

    func clearPendingConnectorCredentialAccount(for connector: String) {
        pendingConnectorCredentialAccounts.removeValue(forKey: connector)
    }

    func isConnectorSetupActive(_ connector: String) -> Bool {
        activeConnectorSetups.contains(connector)
    }

    func beginActiveConnectorSetup(_ connector: String) {
        activeConnectorSetups.insert(connector)
    }

    func finishActiveConnectorSetup(_ connector: String) {
        activeConnectorSetups.remove(connector)
    }

    struct RuntimeServerConfig {
        let name: String
        let transport: MCPTransport
        let command: String
        let arguments: [String]
        let environment: [String: String]
        let workingDirectory: String?
        let eagerSchemas: Bool
        let url: String
        /// Resolved wire version for Harn. `protocolMode` is Burin-local only
        /// and must not appear on this Harn-facing DTO.
        let protocolVersion: String?
    }

    var localRedirectURI: String { Self.localRedirectURI }

    func refreshStatuses(projectRoot: String) async {
        await migrateLegacyTokensIfNeeded(projectRoot: projectRoot)
        for server in mcpStore.servers(for: projectRoot) where server.transport == .http {
            await refreshStatus(for: server, projectRoot: projectRoot)
        }
    }

    /// Reloads the tool list Settings shows, while it shows `projectRoot`.
    func refreshCatalog(projectRoot: String) async {
        guard mcpStore.shownProject == projectRoot else { return }
        catalogIsLoading = true
        catalogError = nil
        defer { catalogIsLoading = false }

        do {
            let params = try mcpStore.catalogRequestParams(projectRoot: projectRoot)
            let context = harnLaunchContext(projectRoot: projectRoot)
            guard !context.binaryPath.isEmpty else {
                throw MCPConnectionError.harnBinaryNotFound
            }
            let client = try await HarnMCPAuthACPClient.start(
                binaryPath: context.binaryPath,
                projectRoot: context.projectRoot,
                environment: context.environment
            )
            defer { client.close() }
            let loaded = try await client.catalog(params: params)
            guard mcpStore.shownProject == projectRoot else { return }
            catalog = loaded
        } catch {
            guard mcpStore.shownProject == projectRoot else { return }
            catalog = .empty
            catalogError = error.localizedDescription
        }
    }

    func setCatalogItemEnabled(
        server: String,
        kind: MCPItemKind,
        name: String,
        enabled: Bool,
        projectRoot: String
    ) async {
        do {
            try mcpStore.setUserItemEnabled(
                MCPItemDecision(server: server, kind: kind, name: name, enabled: enabled)
            )
            await refreshCatalog(projectRoot: projectRoot)
        } catch {
            catalogError = error.localizedDescription
        }
    }

    func discoverServer(url: String, projectRoot: String) async throws -> HarnMCPDiscoveryDescriptor {
        guard let url = url.mcpNilIfBlank else {
            throw MCPConnectionError.invalidACPResponse(SettingsL10n.MCP.invalidServerURL)
        }
        let context = harnLaunchContext(projectRoot: projectRoot)
        let result = await runHarnCLI(
            arguments: ["mcp", "discover", url, "--json"],
            projectRoot: context.projectRoot,
            environment: context.environment,
            timeoutSeconds: 20
        )
        guard result.exitCode == 0 else {
            throw MCPConnectionError.invalidACPResponse(
                result.output.isEmpty ? SettingsL10n.MCP.discoveryFailed : result.output
            )
        }
        let report = try HarnJsonEnvelopeDecoder.decode(HarnMCPDiscoveryReport.self, from: result.output)
        guard report.found, let descriptor = report.descriptor else {
            throw MCPConnectionError.invalidACPResponse(SettingsL10n.MCP.discoveryNotFound(report.source))
        }
        return descriptor
    }

    func refreshConnectorRecovery(projectRoot: String) async {
        let context = harnLaunchContext(projectRoot: projectRoot)
        let package: HarnConnectorRuntimePackage
        do {
            package = try HarnConnectorRuntimePackage.prepare(
                projectRoot: context.projectRoot,
                environment: context.environment
            )
        } catch {
            connectorRecoveryRows = []
            connectorRecoveryError = error.localizedDescription
            return
        }
        defer { package.cleanup() }
        let result = await runHarnCLI(
            arguments: ["connect", "status", "--json"],
            projectRoot: context.projectRoot,
            currentDirectory: package.workingDirectory.path,
            environment: context.environment
        )
        guard result.exitCode == 0 else {
            connectorRecoveryRows = []
            connectorRecoveryError = result.output.isEmpty ? "Failed to inspect connector status." : result.output
            return
        }

        do {
            let report = try HarnJsonEnvelopeDecoder.decode(HarnConnectStatusReport.self, from: result.output)
            let storedAccounts = Set(await BurinCredentialClient.shared.listAccounts())
            let presentEnvironmentNames = Set(
                context.environment.compactMap { key, value in value.isEmpty ? nil : key }
            )
            let availableAccounts = ConnectorRecoveryRenderer.availableCredentialAccounts(
                in: report,
                storedAccounts: storedAccounts,
                presentEnvironmentNames: presentEnvironmentNames
            )
            connectorRecoveryRows = ConnectorRecoveryRenderer.rows(
                from: report,
                availableCredentialAccounts: availableAccounts
            )
            connectorRecoveryError = nil
        } catch {
            connectorRecoveryRows = []
            connectorRecoveryError = "Failed to decode connector status: \(error.localizedDescription)"
        }
    }

    func connectorSetupPlan(
        connector: String,
        projectRoot: String
    ) async throws -> HarnConnectorSetupPlan {
        let context = harnLaunchContext(projectRoot: projectRoot)
        guard !context.binaryPath.isEmpty else {
            throw MCPConnectionError.harnBinaryNotFound
        }
        let package = try HarnConnectorRuntimePackage.prepare(
            projectRoot: context.projectRoot,
            environment: context.environment
        )
        defer { package.cleanup() }
        let result = await runHarnCLI(
            arguments: ["connect", "setup-plan", "--connector", connector, "--json"],
            projectRoot: context.projectRoot,
            currentDirectory: package.workingDirectory.path,
            environment: context.environment
        )
        guard result.exitCode == 0 else {
            throw MCPConnectionError.processExited
        }
        let plan = try HarnJsonEnvelopeDecoder.decode(HarnConnectorSetupPlan.self, from: result.output)
        guard plan.schemaVersion == 1, plan.connector == connector else {
            throw MCPConnectionError.invalidACPResponse(
                "Connected-service setup returned an unexpected plan. Refresh services and try again."
            )
        }
        return plan
    }

}

extension MCPConnectionService {

    func connect(_ preconfigured: PreconfiguredMCPServer, projectRoot: String) async {
        var server = mcpStore.server(named: preconfigured.id, transport: .http)
            .flatMap { mcpStore.isUserConfigured($0) ? $0 : nil } ?? MCPServerConfig()
        server.name = preconfigured.id
        server.displayName = preconfigured.name
        server.transport = .http
        server.url = preconfigured.url
        server.oauthScopes = preconfigured.scopes ?? server.oauthScopes
        server.clientId = preconfigured.clientId ?? server.clientId
        server.isPreconfigured = true
        mcpStore.saveUserServer(server, projectRoot: projectRoot)
        await connect(server, projectRoot: projectRoot)
    }

    func connect(_ server: MCPServerConfig, projectRoot: String) async {
        guard server.transport == .http else { return }
        guard let serverURL = server.url.mcpNilIfBlank else {
            updateError(serverName: server.name, projectRoot: projectRoot, message: SettingsL10n.MCP.invalidServerURL)
            return
        }
        closePendingAuthorization(for: server.name, projectRoot: projectRoot)

        var connecting = server
        connecting.url = serverURL
        connecting.connectionState = .connecting
        connecting.statusMessage = SettingsL10n.MCP.openingBrowserAuthorization
        connecting.lastError = nil
        connecting.identityString = nil
        mcpStore.updateShownServer(connecting, projectRoot: projectRoot)

        do {
            let context = harnLaunchContext(projectRoot: projectRoot)
            guard !context.binaryPath.isEmpty else {
                throw MCPConnectionError.harnBinaryNotFound
            }
            let client = try await HarnMCPAuthACPClient.start(
                binaryPath: context.binaryPath,
                projectRoot: context.projectRoot,
                environment: context.environment
            )
            let clientSecret = try mcpStore.clientSecret(for: connecting, projectRoot: projectRoot)
            let authorization = try await client.authorize(
                serverURL: serverURL,
                redirectURI: localRedirectURI,
                clientID: connecting.clientId.mcpNilIfBlank,
                clientSecret: clientSecret,
                scopes: connecting.oauthScopes.mcpNilIfBlank
            )
            guard let authorizeURL = URL(string: authorization.authorizeURL) else {
                client.close()
                throw MCPConnectionError.invalidACPResponse("mcp/authorize returned an invalid authorizeUrl.")
            }
            pendingAuthorizations[authorization.state] = PendingHarnAuthorization(
                serverName: connecting.name,
                projectRoot: projectRoot,
                client: client
            )
            guard NSWorkspace.shared.open(authorizeURL) else {
                pendingAuthorizations.removeValue(forKey: authorization.state)
                client.close()
                throw MCPConnectionError.processLaunchFailed("Failed to open the browser authorization URL.")
            }
            updateServer(named: connecting.name, projectRoot: projectRoot) {
                $0.connectionState = .connecting
                $0.statusMessage = SettingsL10n.MCP.waitingForBrowserAuthorization
            }
        } catch {
            updateError(serverName: connecting.name, projectRoot: projectRoot, message: error.localizedDescription)
        }
    }

    /// Bulk-connect every OAuth-backed HTTP MCP server that isn't already
    /// connected. Each server runs the same single-server
    /// flow — `connect(_:)` opens its browser consent and registers a pending
    /// authorization keyed by `state`; redirects complete independently via
    /// `handleOAuthCallback`, so multiple consents can be in flight at once.
    /// Browser tabs open serially (each `connect` awaits discovery first) to
    /// avoid a popup storm, and every row updates live through the existing
    /// per-server `connectionState`. Returns the number of servers started.
    @discardableResult
    func connectAll(projectRoot: String) async -> Int {
        guard mcpStore.shownProject == projectRoot else { return 0 }
        let pending = mcpStore.servers.filter { server in
            server.transport == .http
                && server.url.mcpNilIfBlank != nil
                && server.connectionState != .connected
                && server.connectionState != .connecting
        }
        for server in pending {
            await connect(server, projectRoot: projectRoot)
        }
        return pending.count
    }

    func disconnect(_ server: MCPServerConfig, projectRoot: String) async {
        if server.transport == .stdio {
            mcpStore.removeServer(id: server.id)
            return
        }

        closePendingAuthorization(for: server.name, projectRoot: projectRoot)
        if let url = server.url.mcpNilIfBlank {
            let context = harnLaunchContext(projectRoot: projectRoot)
            let result = await runHarnCLI(
                arguments: ["mcp", "logout", "--url", url],
                projectRoot: context.projectRoot,
                environment: context.environment,
                timeoutSeconds: 20
            )
            if result.exitCode != 0 {
                mcpConnectionLogger.error("Failed Harn MCP logout for \(server.name, privacy: .public): \(result.output, privacy: .private(mask: .hash))")
            }
        }
        await BurinCredentialClient.shared.delete(legacyLocalTokenAccount(for: server.name))

        var updated = server
        updated.connectionState = .disconnected
        updated.isOAuthConnected = false
        updated.statusMessage = SettingsL10n.MCP.disconnected
        updated.lastError = nil
        updated.sessionId = nil
        updated.negotiatedProtocolVersion = nil
        updated.tokenExpiresAt = nil
        updated.identityString = nil
        mcpStore.updateShownServer(updated, projectRoot: projectRoot)
    }

    func handleOAuthCallback(url: URL) async -> Bool {
        guard url.scheme == "burin", url.host == "mcp" else { return false }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard components?.path == "/oauth" else { return false }

        guard let state = components?.queryItems?.first(where: { $0.name == "state" })?.value,
              let pending = pendingAuthorizations.removeValue(forKey: state) else {
            return false
        }

        if let error = components?.queryItems?.first(where: { $0.name == "error" })?.value {
            pending.client.close()
            updateError(serverName: pending.serverName, projectRoot: pending.projectRoot, message: error)
            return true
        }

        do {
            let completion = try await pending.client.completeOAuthCallback(redirectURL: url.absoluteString)
            pending.client.close()
            updateConnected(
                serverName: pending.serverName,
                projectRoot: pending.projectRoot,
                expiresAt: completion.expiresAt,
                identity: completion.displayIdentity
            )
        } catch {
            pending.client.close()
            updateError(serverName: pending.serverName, projectRoot: pending.projectRoot, message: error.localizedDescription)
        }
        return true
    }

    /// The servers a turn in `projectRoot` may use, read when it asks.
    func runtimeServerConfigs(projectRoot: String) -> [RuntimeServerConfig] {
        mcpStore.servers(for: projectRoot).compactMap { server -> RuntimeServerConfig? in
            if server.transport == .stdio {
                let configuredCommand = server.command.trimmingCharacters(in: .whitespacesAndNewlines)
                let command: String
                if configuredCommand == "harn" {
                    command = harnLaunchContext(projectRoot: projectRoot).binaryPath.mcpNilIfBlank
                        ?? configuredCommand
                } else {
                    command = configuredCommand
                }
                return RuntimeServerConfig(
                    name: server.name,
                    transport: .stdio,
                    command: command,
                    arguments: server.arguments,
                    environment: server.environmentVariables,
                    workingDirectory: projectRoot.mcpNilIfBlank,
                    eagerSchemas: server.eagerSchemas,
                    url: "",
                    protocolVersion: effectiveProtocolVersion(for: server)
                )
            }

            guard let url = server.url.mcpNilIfBlank else { return nil }
            return RuntimeServerConfig(
                name: server.name,
                transport: .http,
                command: "",
                arguments: [],
                environment: [:],
                workingDirectory: nil,
                eagerSchemas: server.eagerSchemas,
                url: url,
                protocolVersion: effectiveProtocolVersion(for: server)
            )
        }
    }

    private func refreshStatus(for server: MCPServerConfig, projectRoot: String) async {
        guard let url = server.url.mcpNilIfBlank else {
            updateError(serverName: server.name, projectRoot: projectRoot, message: SettingsL10n.MCP.invalidServerURL)
            return
        }
        let context = harnLaunchContext(projectRoot: projectRoot)
        let result = await runHarnCLI(
            arguments: ["mcp", "status", "--url", url, "--json"],
            projectRoot: context.projectRoot,
            environment: context.environment,
            timeoutSeconds: 20
        )

        var updated = server
        if result.exitCode != 0 {
            updated.connectionState = .error
            updated.isOAuthConnected = false
            updated.statusMessage = result.output.isEmpty ? SettingsL10n.MCP.notConnected : result.output
            updated.lastError = updated.statusMessage
            updated.tokenExpiresAt = nil
            updated.identityString = nil
            mcpStore.updateShownServer(updated, projectRoot: projectRoot)
            return
        }

        let status: HarnMCPStatusServer
        do {
            status = try HarnMCPStatusReport.decode(output: result.output)
        } catch {
            updated.connectionState = .error
            updated.isOAuthConnected = false
            updated.statusMessage = error.localizedDescription
            updated.lastError = updated.statusMessage
            updated.tokenExpiresAt = nil
            updated.identityString = nil
            mcpStore.updateShownServer(updated, projectRoot: projectRoot)
            return
        }

        mcpStore.updateShownServer(
            MCPConnectionStatusMapper.apply(status: status, to: updated),
            projectRoot: projectRoot
        )
    }

    private func migrateLegacyTokensIfNeeded(projectRoot: String) async {
        for server in mcpStore.servers(for: projectRoot) where server.transport == .http {
            await migrateLegacyTokenIfNeeded(for: server, projectRoot: projectRoot)
        }
    }

    private func migrateLegacyTokenIfNeeded(for server: MCPServerConfig, projectRoot: String) async {
        let account = legacyLocalTokenAccount(for: server.name)
        guard let encoded = await BurinCredentialClient.shared.get(account),
              let data = encoded.data(using: .utf8) else {
            return
        }
        let token: LegacyLocalOAuthToken
        do {
            token = try JSONDecoder().decode(LegacyLocalOAuthToken.self, from: data)
        } catch {
            updateError(serverName: server.name, projectRoot: projectRoot, message: "Failed to decode saved MCP token: \(error.localizedDescription)")
            return
        }
        let serverURL = server.url.mcpNilIfBlank ?? token.resource
        guard serverURL.mcpNilIfBlank != nil else {
            updateError(serverName: server.name, projectRoot: projectRoot, message: SettingsL10n.MCP.invalidServerURL)
            return
        }

        do {
            let context = harnLaunchContext(projectRoot: projectRoot)
            guard !context.binaryPath.isEmpty else {
                throw MCPConnectionError.harnBinaryNotFound
            }
            let client = try await HarnMCPAuthACPClient.start(
                binaryPath: context.binaryPath,
                projectRoot: context.projectRoot,
                environment: context.environment
            )
            defer { client.close() }
            let imported = try await client.importToken(serverURL: serverURL, token: token)
            await BurinCredentialClient.shared.delete(account)
            updateConnected(
                serverName: server.name,
                projectRoot: projectRoot,
                expiresAt: imported.expiresAt ?? token.expiresAt,
                identity: imported.displayIdentity
            )
        } catch {
            updateError(serverName: server.name, projectRoot: projectRoot, message: "Failed to migrate saved MCP token into Harn: \(error.localizedDescription)")
        }
    }

    private func effectiveProtocolVersion(for server: MCPServerConfig) -> String? {
        if let configured = server.configuredProtocolVersion.mcpNilIfBlank {
            return configured
        }
        // Harn v0.10.58 publishes one MCP protocol version; draft/stable aliases
        // were removed from HarnProtocolConstants.
        return HarnProtocolConstants.mcpProtocolVersion
    }

    private func updateConnected(
        serverName: String,
        projectRoot: String,
        expiresAt: Date?,
        identity: String? = nil
    ) {
        updateServer(named: serverName, projectRoot: projectRoot) {
            $0.isOAuthConnected = true
            $0.connectionState = .connected
            $0.statusMessage = SettingsL10n.MCP.connectedLocally
            $0.tokenExpiresAt = expiresAt
            $0.identityString = identity.mcpNilIfBlank
            $0.lastError = nil
        }
    }

    private func updateError(serverName: String, projectRoot: String, message: String) {
        updateServer(named: serverName, projectRoot: projectRoot) {
            $0.connectionState = .error
            $0.statusMessage = message
            $0.lastError = message
            $0.isOAuthConnected = false
            $0.tokenExpiresAt = nil
            $0.identityString = nil
        }
    }

    private func updateServer(
        named serverName: String,
        projectRoot: String,
        _ mutate: (inout MCPServerConfig) -> Void
    ) {
        guard var server = mcpStore.server(named: serverName, transport: .http) else { return }
        mutate(&server)
        mcpStore.updateShownServer(server, projectRoot: projectRoot)
    }

    private func legacyLocalTokenAccount(for serverName: String) -> String {
        "\(legacyLocalTokenAccountPrefix)\(serverName)"
    }

    private func closePendingAuthorization(for serverName: String, projectRoot: String) {
        let states = pendingAuthorizations.compactMap { entry in
            entry.value.serverName == serverName && entry.value.projectRoot == projectRoot ? entry.key : nil
        }
        for state in states {
            pendingAuthorizations.removeValue(forKey: state)?.client.close()
        }
    }
}

private struct PendingHarnAuthorization {
    let serverName: String
    let projectRoot: String
    let client: HarnMCPAuthACPClient
}

struct HarnLaunchContext {
    let binaryPath: String
    let projectRoot: String
    let environment: [String: String]
}

/// `data` payload of `harn mcp presets --json` — the canonical catalog of
/// well-known MCP servers Harn ships (`mcp_presets.toml` in harn-vm).
struct HarnMCPPresetsPayload: Decodable {
    let schemaVersion: Int
    let presets: [HarnMCPPreset]
}

struct HarnMCPPreset: Decodable {
    let id: String
    let name: String
    let description: String
    let icon: String
    let transport: String
    let url: String
    let oauthScopes: String?
}

extension PreconfiguredMCPServer {
    /// Maps a Harn preset catalog entry to the one-click OAuth server
    /// shape. Only remote HTTP presets support the one-click connect flow
    /// today; stdio presets aren't representable here.
    init?(preset: HarnMCPPreset) {
        guard preset.transport == "http" else { return nil }
        self.init(
            id: preset.id,
            name: preset.name,
            url: preset.url,
            description: preset.description,
            icon: preset.icon,
            scopes: preset.oauthScopes,
            clientId: nil
        )
    }
}

struct HarnMCPStatusReport: Decodable {
    let servers: [HarnMCPStatusServer]

    static func decode(output: String) throws -> HarnMCPStatusServer {
        let data = Data(output.utf8)
        let report = try JSONDecoder().decode(Self.self, from: data)
        guard let server = report.servers.first else {
            throw MCPConnectionError.invalidACPResponse("Harn MCP status JSON did not include a server.")
        }
        return server
    }
}

struct HarnMCPStatusServer: Decodable {
    let state: String
    let lastError: String?
    let tokenExpiresAtUnix: Int?
    let displayIdentity: String?

    var tokenExpiresAt: Date? {
        tokenExpiresAtUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case state, lastError, tokenExpiresAtUnix, displayIdentity }
}

enum MCPConnectionStatusMapper {
    static func apply(status: HarnMCPStatusServer, to server: MCPServerConfig) -> MCPServerConfig {
        var updated = server
        updated.tokenExpiresAt = status.tokenExpiresAt
        updated.lastError = nil

        switch status.state {
        case "connected":
            updated.isOAuthConnected = true
            updated.connectionState = .connected
            updated.statusMessage = SettingsL10n.MCP.connectedLocally
            updated.identityString = status.displayIdentity.mcpNilIfBlank
        case "error":
            updated.isOAuthConnected = false
            updated.connectionState = .error
            updated.statusMessage = status.lastError ?? SettingsL10n.MCP.notConnected
            updated.lastError = updated.statusMessage
            updated.identityString = nil
        case "auth_required":
            updated.isOAuthConnected = false
            updated.connectionState = .needsAuth
            updated.statusMessage = SettingsL10n.MCP.authorizationRequired
            updated.identityString = nil
        default:
            updated.isOAuthConnected = false
            updated.connectionState = .disconnected
            updated.statusMessage = SettingsL10n.MCP.notConnected
            updated.identityString = nil
        }

        return updated
    }
}
