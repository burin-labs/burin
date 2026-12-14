//
//  HarnMCPAuthACPClient.swift
//  burin
//

import Foundation
import BurinCore

protocol HarnMCPAuthACPTransport: Sendable {
    func sendRequest(method: String, params: ACPValue, timeoutSeconds: TimeInterval) async throws -> ACPValue
    func close()
}

final class HarnMCPAuthACPClient: @unchecked Sendable {
    private let transport: HarnMCPAuthACPTransport
    private let decoder = JSONDecoder()

    static func start(
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async throws -> HarnMCPAuthACPClient {
        let transport: ACPStdioClient
        do {
            transport = try ACPStdioClient(
                label: "Harn ACP client",
                executable: binaryPath,
                arguments: ["serve", "acp"],
                currentDirectory: projectRoot,
                environment: environment
            )
        } catch {
            throw mapped(error)
        }
        let client = HarnMCPAuthACPClient(transport: transport)
        _ = try await client.sendRequest(method: "initialize", params: .object([:]), timeoutSeconds: 30)
        _ = try? await client.sendRequest(
            method: "authenticate",
            params: .object(["methodId": .string("none")]),
            timeoutSeconds: 30
        )
        return client
    }

    init(transport: HarnMCPAuthACPTransport) {
        self.transport = transport
    }

    deinit {
        close()
    }

    func authorize(
        serverURL: String,
        redirectURI: String,
        clientID: String?,
        clientSecret: String?,
        scopes: String?
    ) async throws -> HarnMCPAuthorizeResult {
        var params: [String: ACPValue] = [
            "url": .string(serverURL),
            "redirectUri": .string(redirectURI)
        ]
        if let clientID {
            params["clientId"] = .string(clientID)
        }
        if let clientSecret {
            params["clientSecret"] = .string(clientSecret)
        }
        if let scopes {
            params["scope"] = .string(scopes)
        }
        let result = try await sendRequest(
            method: "mcp/authorize",
            params: .object(params),
            timeoutSeconds: 45
        )
        guard let object = result.objectValue,
              let authorizeURL = object["authorizeUrl"]?.stringValue,
              let state = object["state"]?.stringValue else {
            throw MCPConnectionError.invalidACPResponse("mcp/authorize response was missing authorizeUrl or state.")
        }
        return HarnMCPAuthorizeResult(authorizeURL: authorizeURL, state: state)
    }

    func completeOAuthCallback(redirectURL: String) async throws -> HarnMCPOAuthCallbackResult {
        let result = try await sendRequest(
            method: "mcp/oauth_callback",
            params: .object(["redirectUrl": .string(redirectURL)]),
            timeoutSeconds: 45
        )
        guard let object = result.objectValue,
              object["ok"]?.boolValue == true else {
            throw MCPConnectionError.invalidACPResponse("mcp/oauth_callback response did not confirm completion.")
        }
        return HarnMCPOAuthCallbackResult(
            expiresAt: object["expiresAt"]?.mcpDateValue,
            displayIdentity: object["displayIdentity"]?.stringValue?.mcpNilIfBlank
        )
    }

    func importToken(serverURL: String, token: LegacyLocalOAuthToken) async throws -> HarnMCPOAuthCallbackResult {
        var params: [String: ACPValue] = [
            "url": .string(serverURL),
            "accessToken": .string(token.accessToken),
            "clientId": .string(token.clientID),
            "tokenEndpoint": .string(token.tokenEndpoint)
        ]
        if let refreshToken = token.refreshToken.mcpNilIfBlank {
            params["refreshToken"] = .string(refreshToken)
        }
        if let expiresAt = token.expiresAt {
            params["expiresAt"] = .int(Int(expiresAt.timeIntervalSince1970))
        }
        if let clientSecret = token.clientSecret.mcpNilIfBlank {
            params["clientSecret"] = .string(clientSecret)
        }
        let result = try await sendRequest(
            method: "mcp/import_token",
            params: .object(params),
            timeoutSeconds: 45
        )
        guard let object = result.objectValue,
              object["ok"]?.boolValue == true else {
            throw MCPConnectionError.invalidACPResponse("mcp/import_token response did not confirm migration.")
        }
        return HarnMCPOAuthCallbackResult(
            expiresAt: object["expiresAt"]?.mcpDateValue,
            displayIdentity: object["displayIdentity"]?.stringValue?.mcpNilIfBlank
        )
    }

    func catalog(params: ACPValue) async throws -> MCPCatalog {
        let result = try await sendRequest(
            method: "mcp/catalog",
            params: params,
            timeoutSeconds: 30
        )
        guard let object = result.jsonObject else {
            throw MCPConnectionError.invalidACPResponse("mcp/catalog response was not JSON-decodable.")
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        do {
            return try decoder.decode(MCPCatalog.self, from: data)
        } catch {
            throw MCPConnectionError.invalidACPResponse("mcp/catalog response did not match the catalog schema: \(error.localizedDescription)")
        }
    }

    func close() {
        transport.close()
    }

    private func sendRequest(
        method: String,
        params: ACPValue,
        timeoutSeconds: TimeInterval
    ) async throws -> ACPValue {
        do {
            return try await transport.sendRequest(method: method, params: params, timeoutSeconds: timeoutSeconds)
        } catch {
            throw Self.mapped(error)
        }
    }

    private static func mapped(_ error: Error) -> Error {
        guard let error = error as? ACPStdioClientError else { return error }
        switch error {
        case .launchFailed(let message): return MCPConnectionError.processLaunchFailed(message)
        case .processExited: return MCPConnectionError.processExited
        case .writeFailed(let message): return MCPConnectionError.processWriteFailed(message)
        case .timedOut(let method, let diagnostic):
            let suffix = diagnostic.isEmpty ? "" : "\n\(diagnostic)"
            return MCPConnectionError.requestTimedOut("Timed out waiting for Harn ACP \(method).\(suffix)")
        case .rpcError(let message): return MCPConnectionError.acpError(message)
        }
    }
}

private extension ACPValue {
    var mcpDateValue: Date? {
        guard let seconds = intValue else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}

extension ACPStdioClient: HarnMCPAuthACPTransport {}
