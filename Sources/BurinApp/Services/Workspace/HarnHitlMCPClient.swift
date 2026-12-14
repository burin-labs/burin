//
//  HarnHitlMCPClient.swift
//  burin
//
//  Minimal JSON-RPC client for `harn mcp-serve` used by the HITL inbox.
//

import Foundation
import BurinCore

enum HarnHitlMCPClientError: LocalizedError {
    case missingScript
    case invalidPayload
    case processExited(summary: String)
    case responseError(message: String)

    var errorDescription: String? {
        switch self {
        case .missingScript:
            return String(localized: "Missing bundled HITL MCP server script.")
        case .invalidPayload:
            return String(localized: "Invalid HITL MCP response payload.")
        case .processExited(let summary):
            return summary
        case .responseError(let message):
            return message
        }
    }
}

final class HarnHitlMCPClient: @unchecked Sendable {
    private struct LaunchConfiguration: Equatable {
        let binaryPath: String
        let projectRoot: String
        let scriptPath: String
    }

    /// One launched `harn mcp-serve` child and its in-flight `initialize` handshake.
    private struct Session {
        let configuration: LaunchConfiguration
        let client: ACPStdioClient
        let ready: Task<Void, Error>
    }

    private static let requestTimeoutSeconds: TimeInterval = 30

    private let lock = NSLock()
    private var session: Session?

    deinit {
        invalidate()
    }

    func invalidate() {
        lock.lock()
        let old = session
        session = nil
        lock.unlock()
        old?.client.close()
    }

    func sendResponse(
        _ payload: HitlResponsePayload,
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async throws {
        let scriptPath = try Self.responderScriptPath()
        guard let params = ACPValue(jsonEncodable: payload) else {
            throw HarnHitlMCPClientError.invalidPayload
        }
        do {
            let session = try ensureSession(
                configuration: LaunchConfiguration(
                    binaryPath: binaryPath,
                    projectRoot: projectRoot,
                    scriptPath: scriptPath
                ),
                environment: environment
            )
            try await session.ready.value
            _ = try await session.client.sendRequest(
                method: "harn.hitl.respond",
                params: params,
                timeoutSeconds: Self.requestTimeoutSeconds
            )
        } catch let error as ACPStdioClientError {
            throw Self.mapped(error)
        }
    }

    private static func responderScriptPath() throws -> String {
        guard let url = BurinAppResources.bundle.url(
            forResource: "hitl_mcp_server",
            withExtension: "harn",
            subdirectory: "harn-scripts"
        ) else {
            throw HarnHitlMCPClientError.missingScript
        }
        return url.path
    }

    private func ensureSession(
        configuration: LaunchConfiguration,
        environment: [String: String]
    ) throws -> Session {
        lock.lock()
        defer { lock.unlock() }
        if let session, session.configuration == configuration, session.client.isRunning {
            return session
        }
        session?.client.close()
        session = nil

        let client = try ACPStdioClient(
            label: "HITL MCP client",
            executable: configuration.binaryPath,
            arguments: ["mcp-serve", configuration.scriptPath],
            currentDirectory: configuration.projectRoot,
            environment: environment
        )
        let ready = Task {
            _ = try await client.sendRequest(
                method: "initialize",
                params: Self.legacyInitializeParams(),
                timeoutSeconds: Self.requestTimeoutSeconds
            )
        }
        let started = Session(configuration: configuration, client: client, ready: ready)
        session = started
        return started
    }

    static func legacyInitializeParams() -> ACPValue {
        .object([
            "protocolVersion": .string(HarnProtocolConstants.mcpProtocolVersion),
            "clientInfo": .object(["name": .string("burin"), "version": .string("1.0")]),
            "capabilities": .object([:])
        ])
    }

    private static func mapped(_ error: ACPStdioClientError) -> HarnHitlMCPClientError {
        switch error {
        case .launchFailed(let message), .writeFailed(let message), .rpcError(let message):
            return .responseError(message: message)
        case .processExited(let summary):
            return .processExited(summary: summary)
        case .timedOut(let method, let diagnostic):
            let suffix = diagnostic.isEmpty ? "" : " \(diagnostic)"
            return .responseError(message: "Timed out waiting for HITL MCP \(method).\(suffix)")
        }
    }
}
