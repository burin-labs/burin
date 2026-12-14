//
//  HarnMCPClientSecretStore.swift
//  burin
//

import Foundation
import BurinCore
#if canImport(Security)
import Security
#endif

protocol MCPClientSecretStoring: AnyObject {
    func setClientSecret(_ value: String, secretID: String, projectRoot: String?) throws
    func clientSecret(secretID: String, projectRoot: String?) throws -> String?
}

final class HarnMCPClientSecretStore: MCPClientSecretStoring {
    private static let secretNamespaceEnvironmentKey = "HARN_SECRET_NAMESPACE"
    private static let manifestName = "harn.toml"
    private static let maxParentDirectories = 16

    func setClientSecret(_ value: String, secretID: String, projectRoot: String?) throws {
        let reference = try Self.parseSecretID(secretID)
        #if canImport(Security)
        guard !SystemCredentialAccessPolicy.isDisabled() else {
            throw MCPConnectionError.invalidACPResponse(
                "Harn MCP client secret storage is disabled for this process."
            )
        }
        let query = keychainQuery(reference: reference, projectRoot: projectRoot, value: Data(value.utf8))
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        switch addStatus {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            let updateStatus = SecItemUpdate(
                keychainQuery(reference: reference, projectRoot: projectRoot) as CFDictionary,
                [kSecValueData as String: Data(value.utf8)] as CFDictionary
            )
            guard updateStatus == errSecSuccess else {
                throw MCPConnectionError.invalidACPResponse("Failed to update Harn MCP client secret (status \(updateStatus)).")
            }
        default:
            throw MCPConnectionError.invalidACPResponse("Failed to store Harn MCP client secret (status \(addStatus)).")
        }
        #else
        throw MCPConnectionError.invalidACPResponse("Harn MCP client secret storage is not available on this platform.")
        #endif
    }

    func clientSecret(secretID: String, projectRoot: String?) throws -> String? {
        let reference = try Self.parseSecretID(secretID)
        #if canImport(Security)
        guard !SystemCredentialAccessPolicy.isDisabled() else { return nil }
        var result: AnyObject?
        let status = SecItemCopyMatching(
            keychainQuery(reference: reference, projectRoot: projectRoot, returnData: true) as CFDictionary,
            &result
        )
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw MCPConnectionError.invalidACPResponse("Failed to read Harn MCP client secret (status \(status)).")
        }
        guard let value = String(data: data, encoding: .utf8) else {
            throw MCPConnectionError.invalidACPResponse("Harn MCP client secret is not valid UTF-8.")
        }
        return value
        #else
        throw MCPConnectionError.invalidACPResponse("Harn MCP client secret storage is not available on this platform.")
        #endif
    }

    static func defaultSecretID(serverName: String) -> String {
        "mcp/\(slug(serverName))-client-secret"
    }

    private static func parseSecretID(_ raw: String) throws -> SecretReference {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCPConnectionError.invalidACPResponse("MCP OAuth client secret reference is required.")
        }

        let base: String
        let version: UInt64?
        if let marker = trimmed.range(of: "@", options: .backwards) {
            let suffix = trimmed[marker.upperBound...]
            guard let parsed = UInt64(suffix) else {
                throw MCPConnectionError.invalidACPResponse("MCP OAuth client secret reference has an invalid version.")
            }
            base = String(trimmed[..<marker.lowerBound])
            version = parsed
        } else {
            base = trimmed
            version = nil
        }

        let components = base.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard components.count == 2,
              !components[0].isEmpty,
              !components[1].isEmpty else {
            throw MCPConnectionError.invalidACPResponse("MCP OAuth client secret reference must use namespace/name.")
        }
        return SecretReference(
            namespace: String(components[0]),
            name: String(components[1]),
            version: version
        )
    }

    private static func slug(_ raw: String) -> String {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .map { character in
                character.isASCII && (character.isLetter || character.isNumber) ? character : "-"
            }
        let collapsed = String(normalized)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "server" : collapsed
    }

    private func serviceName(projectRoot: String?) -> String {
        if let namespace = ProcessInfo.processInfo.environment[Self.secretNamespaceEnvironmentKey]?.mcpNilIfBlank {
            return namespace
        }
        let root = URL(fileURLWithPath: projectRoot?.mcpNilIfBlank ?? NSHomeDirectory())
        let manifestDirectory = Self.nearestManifestDirectory(from: root) ?? root
        let leaf = manifestDirectory.lastPathComponent.mcpNilIfBlank ?? "workspace"
        return "harn/\(leaf)"
    }

    private static func nearestManifestDirectory(from root: URL) -> URL? {
        var cursor = root
        for _ in 0..<maxParentDirectories {
            let base = directoryURL(cursor)
            if FileManager.default.fileExists(atPath: base.appendingPathComponent(manifestName).path) {
                return base
            }
            if FileManager.default.fileExists(atPath: base.appendingPathComponent(".git").path) {
                return nil
            }
            let parent = base.deletingLastPathComponent()
            guard parent.path != base.path else { return nil }
            cursor = parent
        }
        return nil
    }

    private static func directoryURL(_ url: URL) -> URL {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
           !isDirectory.boolValue {
            return url.deletingLastPathComponent()
        }
        return url
    }

    private func accountName(reference: SecretReference) -> String {
        var account = "\(sanitizeComponent(reference.namespace))/\(sanitizeComponent(reference.name))"
        if let version = reference.version {
            account += "#v\(version)"
        }
        return account
    }

    private func sanitizeComponent(_ value: String) -> String {
        let sanitized = value.map { character in
            if character.isASCII,
               character.isLetter || character.isNumber || character == "-" || character == "_" ||
                character == "." || character == ":" || character == "/" {
                return character
            }
            return "_"
        }
        let rendered = String(sanitized)
        return rendered.isEmpty ? "_" : rendered
    }

    #if canImport(Security)
    private func keychainQuery(
        reference: SecretReference,
        projectRoot: String?,
        value: Data? = nil,
        returnData: Bool = false
    ) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName(projectRoot: projectRoot),
            kSecAttrAccount as String: accountName(reference: reference)
        ]
        if let value {
            query[kSecValueData as String] = value
        }
        if returnData {
            query[kSecReturnData as String] = true
        }
        return query
    }
    #endif
}

private struct SecretReference {
    let namespace: String
    let name: String
    let version: UInt64?
}
