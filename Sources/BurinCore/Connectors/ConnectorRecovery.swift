//
//  ConnectorRecovery.swift
//  BurinCore
//
//  Host-side adapter for Harn's connector setup/status JSON contract.
//

import Foundation

public struct HarnConnectStatusReport: Decodable, Sendable, Equatable {
    public let schemaVersion: Int
    public let manifest: String?
    public let connectors: [HarnConnectorStatus]

    public init(schemaVersion: Int, manifest: String?, connectors: [HarnConnectorStatus]) {
        self.schemaVersion = schemaVersion
        self.manifest = manifest
        self.connectors = connectors
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case schemaVersion, manifest, connectors }
}

public struct HarnConnectorStatus: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let service: HarnConnectorServiceDescriptor?
    public let installed: Bool
    public let usable: Bool
    public let status: HarnConnectorHealthState
    public let reason: String
    public let authType: String?
    public let flow: String?
    public let requiredScopes: [String]
    public let missingScopes: [String]
    public let requiredSecrets: [String]
    public let missingSecrets: [String]
    public let credentialEnvironment: [HarnConnectorCredentialEnvironment]
    public let secretID: String?
    public let expiresAtUnix: Int64?
    public let healthChecks: [HarnConnectorHealthCheck]
    public let recovery: HarnConnectorRecoveryCopy

    public init(
        id: String,
        service: HarnConnectorServiceDescriptor? = nil,
        installed: Bool,
        usable: Bool,
        status: HarnConnectorHealthState,
        reason: String,
        authType: String? = nil,
        flow: String? = nil,
        requiredScopes: [String] = [],
        missingScopes: [String] = [],
        requiredSecrets: [String] = [],
        missingSecrets: [String] = [],
        credentialEnvironment: [HarnConnectorCredentialEnvironment] = [],
        secretID: String? = nil,
        expiresAtUnix: Int64? = nil,
        healthChecks: [HarnConnectorHealthCheck] = [],
        recovery: HarnConnectorRecoveryCopy = HarnConnectorRecoveryCopy()
    ) {
        self.id = id
        self.service = service
        self.installed = installed
        self.usable = usable
        self.status = status
        self.reason = reason
        self.authType = authType
        self.flow = flow
        self.requiredScopes = requiredScopes
        self.missingScopes = missingScopes
        self.requiredSecrets = requiredSecrets
        self.missingSecrets = missingSecrets
        self.credentialEnvironment = credentialEnvironment
        self.secretID = secretID
        self.expiresAtUnix = expiresAtUnix
        self.healthChecks = healthChecks
        self.recovery = recovery
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        service = try container.decodeIfPresent(HarnConnectorServiceDescriptor.self, forKey: .service)
        installed = try container.decode(Bool.self, forKey: .installed)
        usable = try container.decode(Bool.self, forKey: .usable)
        status = try container.decode(HarnConnectorHealthState.self, forKey: .status)
        reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        authType = try container.decodeIfPresent(String.self, forKey: .authType)
        flow = try container.decodeIfPresent(String.self, forKey: .flow)
        requiredScopes = try container.decodeIfPresent([String].self, forKey: .requiredScopes) ?? []
        missingScopes = try container.decodeIfPresent([String].self, forKey: .missingScopes) ?? []
        requiredSecrets = try container.decodeIfPresent([String].self, forKey: .requiredSecrets) ?? []
        missingSecrets = try container.decodeIfPresent([String].self, forKey: .missingSecrets) ?? []
        credentialEnvironment = try container.decodeIfPresent(
            [HarnConnectorCredentialEnvironment].self,
            forKey: .credentialEnvironment
        ) ?? []
        secretID = try container.decodeIfPresent(String.self, forKey: .secretID)
        expiresAtUnix = try container.decodeIfPresent(Int64.self, forKey: .expiresAtUnix)
        healthChecks = try container.decodeIfPresent([HarnConnectorHealthCheck].self, forKey: .healthChecks) ?? []
        recovery = try container.decodeIfPresent(HarnConnectorRecoveryCopy.self, forKey: .recovery) ?? .init()
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, service, installed, usable, status, reason, authType, flow, requiredScopes, missingScopes,
            requiredSecrets, missingSecrets, credentialEnvironment, secretID, expiresAtUnix, healthChecks,
            recovery
    }
}

public enum HarnConnectorHealthState: String, Decodable, Sendable, Equatable {
    case healthy
    case missingInstall = "missing_install"
    case missingAuth = "missing_auth"
    case expiredCredentials = "expired_credentials"
    case revokedCredentials = "revoked_credentials"
    case missingScopes = "missing_scopes"
    case inaccessibleResource = "inaccessible_resource"
    case transientProviderOutage = "transient_provider_outage"
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = HarnConnectorHealthState(rawValue: raw) ?? .unknown
    }

    public var dashboardLabel: String {
        switch self {
        case .healthy: return "connected"
        case .missingInstall: return "missing install"
        case .missingAuth: return "missing auth"
        case .expiredCredentials: return "expired"
        case .revokedCredentials: return "revoked"
        case .missingScopes: return "missing scope"
        case .inaccessibleResource: return "degraded"
        case .transientProviderOutage: return "transient outage"
        case .unknown: return "unknown"
        }
    }
}

public struct HarnConnectorHealthCheck: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: String
    public let status: String
    public let detail: String?
}

public struct HarnConnectorCredentialEnvironment: Decodable, Sendable, Equatable {
    public let secret: String
    public let environmentNames: [String]

    enum CodingKeys: String, SnakeCaseCodingKey { case secret, environmentNames }
}

public struct HarnConnectorRecoveryCopy: Decodable, Sendable, Equatable {
    public let missingInstall: String?
    public let missingAuth: String?
    public let expiredCredentials: String?
    public let revokedCredentials: String?
    public let missingScopes: String?
    public let inaccessibleResource: String?
    public let transientProviderOutage: String?

    public init(
        missingInstall: String? = nil,
        missingAuth: String? = nil,
        expiredCredentials: String? = nil,
        revokedCredentials: String? = nil,
        missingScopes: String? = nil,
        inaccessibleResource: String? = nil,
        transientProviderOutage: String? = nil
    ) {
        self.missingInstall = missingInstall
        self.missingAuth = missingAuth
        self.expiredCredentials = expiredCredentials
        self.revokedCredentials = revokedCredentials
        self.missingScopes = missingScopes
        self.inaccessibleResource = inaccessibleResource
        self.transientProviderOutage = transientProviderOutage
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case missingInstall, missingAuth, expiredCredentials, revokedCredentials, missingScopes,
            inaccessibleResource, transientProviderOutage
    }

    public func copy(for state: HarnConnectorHealthState) -> String? {
        switch state {
        case .healthy: return nil
        case .missingInstall: return missingInstall
        case .missingAuth: return missingAuth
        case .expiredCredentials: return expiredCredentials
        case .revokedCredentials: return revokedCredentials
        case .missingScopes: return missingScopes
        case .inaccessibleResource: return inaccessibleResource
        case .transientProviderOutage: return transientProviderOutage
        case .unknown: return nil
        }
    }
}

public enum ConnectorRecoveryAction: Sendable, Equatable {
    case connected, install, connect, pasteAPIKey, fixToken, reauthorize, reauthorizeScopes
    case grantAccess, retry, inspect

    public var label: String {
        switch self {
        case .connected: return "Connected"
        case .install: return "Install service"
        case .connect: return "Connect"
        case .pasteAPIKey: return "Paste API key"
        case .fixToken: return "Fix token"
        case .reauthorize: return "Re-authorize"
        case .reauthorizeScopes: return "Re-authorize scopes"
        case .grantAccess: return "Grant access"
        case .retry: return "Retry"
        case .inspect: return "Inspect"
        }
    }
}

public struct ConnectorRecoveryRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?
    public let statusLabel: String
    public let action: ConnectorRecoveryAction
    public var actionLabel: String { action.label }
    public let detail: String
    public let isUsable: Bool

    public init(status: HarnConnectorStatus, availableCredentialAccounts: Set<String>? = nil) {
        let facts = ConnectorRecoveryFacts(
            status: status,
            availableCredentialAccounts: availableCredentialAccounts
        )
        self.id = status.id
        self.name = status.service?.name ?? status.id
        self.description = status.service?.description
        self.statusLabel = facts.status.dashboardLabel
        self.action = Self.action(for: status, facts: facts)
        self.detail = Self.detail(for: status, facts: facts)
        self.isUsable = facts.isUsable
    }

    private static func action(
        for status: HarnConnectorStatus,
        facts: ConnectorRecoveryFacts
    ) -> ConnectorRecoveryAction {
        switch facts.status {
        case .healthy:
            return .connected
        case .missingInstall:
            return .install
        case .missingAuth:
            return status.flow == "paste_api_key" || status.authType == "api_key" ? .pasteAPIKey : .connect
        case .expiredCredentials:
            return .fixToken
        case .revokedCredentials:
            return .reauthorize
        case .missingScopes:
            return .reauthorizeScopes
        case .inaccessibleResource:
            return .grantAccess
        case .transientProviderOutage:
            return .retry
        case .unknown:
            return .inspect
        }
    }

    private static func detail(
        for status: HarnConnectorStatus,
        facts: ConnectorRecoveryFacts
    ) -> String {
        if facts.isUsable {
            return facts.reason
        }
        if let copy = status.recovery.copy(for: facts.status), !copy.isEmpty {
            return copy
        }
        if !status.missingScopes.isEmpty {
            return "Missing scopes: \(status.missingScopes.joined(separator: ", "))"
        }
        if !status.missingSecrets.isEmpty {
            return "Finish setup to connect this service."
        }
        return status.reason
    }
}

private struct ConnectorRecoveryFacts {
    let status: HarnConnectorHealthState
    let isUsable: Bool
    let reason: String

    /// Harn owns the connector-auth fact. `harn connect status` resolves every
    /// declared secret through the same `harn.provider_auth` chain the runtime
    /// injects as `args.secrets` when a connector call dispatches, so a secret
    /// Harn reports as present is a secret the agent gets.
    ///
    /// Burin fills exactly one gap Harn has no view of: pasting an API key
    /// through Burin's setup flow stores a hidden entry in Burin's own
    /// credential store, which Harn does not read. So this clears a
    /// `missingAuth` Harn reported and never adds one Harn did not.
    init(status source: HarnConnectorStatus, availableCredentialAccounts: Set<String>?) {
        guard let availableCredentialAccounts,
            source.status == .missingAuth,
            !source.missingSecrets.isEmpty,
            source.missingSecrets.allSatisfy(availableCredentialAccounts.contains)
        else {
            status = source.status
            isUsable = source.usable
            reason = source.reason
            return
        }
        status = .healthy
        isUsable = true
        reason = "Credentials are available to Burin."
    }
}

public enum ConnectorRecoveryRenderer {
    public static func availableCredentialAccounts(
        in report: HarnConnectStatusReport,
        storedAccounts: Set<String>,
        presentEnvironmentNames: Set<String>
    ) -> Set<String> {
        var available = storedAccounts
        for connector in report.connectors {
            for source in connector.credentialEnvironment
            where !presentEnvironmentNames.isDisjoint(with: source.environmentNames) {
                available.insert(source.secret)
            }
        }
        return available
    }

    public static func rows(
        from report: HarnConnectStatusReport,
        availableCredentialAccounts: Set<String>? = nil
    ) -> [ConnectorRecoveryRow] {
        report.connectors.map {
            ConnectorRecoveryRow(
                status: $0,
                availableCredentialAccounts: availableCredentialAccounts
            )
        }
    }

    public static func inlineBlockerMessage(from report: HarnConnectStatusReport) -> String? {
        let blockers = rows(from: report).filter { !$0.isUsable }
        guard !blockers.isEmpty else { return nil }
        let preview = blockers.prefix(3).map { "\($0.id): \($0.actionLabel) - \($0.detail)" }
        return "Service setup: " + preview.joined(separator: " ")
    }

    public static func connectorID(matching requested: String, in report: HarnConnectStatusReport) -> String? {
        connectorID(matching: requested, in: rows(from: report))
    }

    public static func connectorID(matching requested: String, in rows: [ConnectorRecoveryRow]) -> String? {
        let requested = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = rows.first(where: { $0.id.caseInsensitiveCompare(requested) == .orderedSame }) {
            return exact.id
        }
        let lookup = normalizedServiceLookup(requested)
        return rows.first(where: { normalizedServiceLookup($0.name) == lookup })?.id
    }

    private static func normalizedServiceLookup(_ value: String) -> String {
        value.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
}

public struct HarnConnectorSetupPlan: Decodable, Sendable, Equatable {
    public let schemaVersion: Int
    public let connector: String
    public let service: HarnConnectorServiceDescriptor?
    public let installed: Bool
    public let manifest: String?
    public let authType: String?
    public let flow: String?
    public let requiredScopes: [String]
    public let requiredSecrets: [String]
    public let configurationEnvironment: [HarnConnectorConfigurationEnvironment]
    public let launchCommand: [String]
    public let setupCommand: [String]
    public let validationCommand: [String]
    public let healthChecks: [HarnConnectorHealthCheck]
    public let recovery: HarnConnectorRecoveryCopy
    public let steps: [HarnConnectorSetupStep]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        connector = try container.decode(String.self, forKey: .connector)
        service = try container.decodeIfPresent(HarnConnectorServiceDescriptor.self, forKey: .service)
        installed = try container.decode(Bool.self, forKey: .installed)
        manifest = try container.decodeIfPresent(String.self, forKey: .manifest)
        authType = try container.decodeIfPresent(String.self, forKey: .authType)
        flow = try container.decodeIfPresent(String.self, forKey: .flow)
        requiredScopes = try container.decodeIfPresent([String].self, forKey: .requiredScopes) ?? []
        requiredSecrets = try container.decodeIfPresent([String].self, forKey: .requiredSecrets) ?? []
        configurationEnvironment = try container.decodeIfPresent(
            [HarnConnectorConfigurationEnvironment].self,
            forKey: .configurationEnvironment
        ) ?? []
        launchCommand = try container.decodeIfPresent([String].self, forKey: .launchCommand) ?? []
        setupCommand = try container.decodeIfPresent([String].self, forKey: .setupCommand) ?? []
        validationCommand = try container.decodeIfPresent([String].self, forKey: .validationCommand) ?? []
        healthChecks = try container.decodeIfPresent([HarnConnectorHealthCheck].self, forKey: .healthChecks) ?? []
        recovery = try container.decodeIfPresent(HarnConnectorRecoveryCopy.self, forKey: .recovery) ?? .init()
        steps = try container.decodeIfPresent([HarnConnectorSetupStep].self, forKey: .steps) ?? []
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, connector, service, installed, manifest, authType, flow, requiredScopes,
            requiredSecrets, configurationEnvironment, launchCommand, setupCommand, validationCommand,
            healthChecks, recovery, steps
    }

    /// Harn derives this secret-free command from the installed connector id.
    /// Native hosts accept only the closed shape and replace `harn` with the
    /// already-resolved trusted binary path.
    public var validatedLaunchArguments: [String]? {
        guard launchCommand == ["harn", "connect", connector, "--json"] else {
            return nil
        }
        return Array(launchCommand.dropFirst())
    }

    /// The native interaction Burin can safely offer for this manifest-owned
    /// setup plan. Harn remains the semantic owner: browser setup is available
    /// only through its exact secret-free launch command, while a single
    /// API-key account is stored by Burin through hidden local input.
    public var nativeSetupMethod: ConnectorNativeSetupMethod {
        if let arguments = validatedLaunchArguments {
            return .browser(arguments: arguments)
        }
        let normalizedAuthType = authType?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard normalizedAuthType == "api-key",
              requiredSecrets.count == 1,
              let account = ConnectorCredentialAccount(rawValue: requiredSecrets[0]) else {
            return .instructionsOnly
        }
        return .credential(account: account)
    }
}

/// A connector credential-store account is an identifier, never a value. The
/// closed character set prevents an untrusted manifest from turning it into a
/// path, command fragment, or user-facing secret disclosure.
public struct ConnectorCredentialAccount: RawRepresentable, Sendable, Equatable, Hashable {
    public let rawValue: String

    public init?(rawValue: String) {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 256 else { return nil }
        guard value.utf8.allSatisfy({ byte in
            (97...122).contains(byte)
                || (48...57).contains(byte)
                || byte == 45
                || byte == 46
                || byte == 47
                || byte == 95
        }) else { return nil }
        let pathSegments = value.split(separator: "/", omittingEmptySubsequences: false)
        guard pathSegments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }
        self.rawValue = value
    }
}

public enum ConnectorNativeSetupMethod: Sendable, Equatable {
    case browser(arguments: [String])
    case credential(account: ConnectorCredentialAccount)
    case instructionsOnly
}

public struct HarnConnectorConfigurationEnvironment: Decodable, Sendable, Equatable {
    public let field: String
    public let environmentNames: [String]

    enum CodingKeys: String, SnakeCaseCodingKey { case field, environmentNames }
}

public struct HarnConnectorServiceDescriptor: Decodable, Sendable, Equatable {
    public let name: String
    public let description: String
}

public struct HarnConnectorSetupStep: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let command: [String]
    public let body: String

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        command = try container.decodeIfPresent([String].self, forKey: .command) ?? []
        body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
    }

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case command
        case body
    }
}

public enum ConnectorSetupPlanRenderer {
    public static func lines(from plan: HarnConnectorSetupPlan) -> [String] {
        var lines = ["\(plan.service?.name ?? plan.connector): \(plan.installed ? "installed" : "missing install")"]
        if let description = plan.service?.description, !description.isEmpty {
            lines.append(description)
        }
        if let authType = plan.authType, !authType.isEmpty {
            lines.append("auth: \(authType)")
        }
        if !plan.requiredScopes.isEmpty {
            lines.append("required scopes: \(plan.requiredScopes.joined(separator: ", "))")
        }
        if !plan.requiredSecrets.isEmpty {
            lines.append("credentials: required")
        }
        for source in plan.configurationEnvironment where !source.environmentNames.isEmpty {
            lines.append(
                "\(source.field.replacingOccurrences(of: "_", with: " ")) can be read from: "
                    + source.environmentNames.joined(separator: ", ")
            )
        }
        for step in plan.steps {
            lines.append("\(step.title)")
            if plan.launchCommand.isEmpty && !step.command.isEmpty {
                lines.append("  command: \(step.command.joined(separator: " "))")
            }
            if !step.body.isEmpty {
                lines.append("  \(step.body)")
            }
        }
        if !plan.validationCommand.isEmpty {
            lines.append("validate: \(plan.validationCommand.joined(separator: " "))")
        }
        return lines
    }
}
