//
//  HarnHostServer+Secrets.swift
//  BurinCore
//
//  Typed secret-provider host capabilities exposed to Harn pipelines.
//

import Foundation

extension HarnHostServer {
    /// Dispatch a `secret.*` host capability call by op name. The ops list
    /// is declared in `secretHostHandlers()` inside
    /// `HarnHostServer+HostCapabilities.swift` so the drift check in
    /// `scripts/check-harn-host-surface.ts` can discover it by parsing that
    /// single file. Keeping the body here lets the `private` helpers below
    /// stay file-scoped.
    func handleSecretInvoke(op: String, params: ACPValue) async throws -> ACPValue {
        switch op {
        case "get":
            let id = try resolveSecretID(from: params)
            let value = try await secretProvider().getString(id)
            return .string(value)
        case "set":
            let object = params.objectValue ?? [:]
            let id = try resolveSecretID(from: params)
            guard let value = object["value"]?.stringValue else {
                throw HarnSecretError.backend(
                    provider: HarnSecretProvider.keychainProviderName,
                    message: "secret write requires a UTF-8 string value"
                )
            }
            try await secretProvider().setString(id, value: value)
            return .bool(true)
        case "delete":
            let id = try resolveSecretID(from: params)
            try await secretProvider().delete(id)
            return .bool(true)
        case "list":
            let prefix = try resolveSecretID(from: params, allowEmptyName: true)
            let items = try await secretProvider().list(prefix: prefix)
            return .array(items.map(secretMetaValue))
        default:
            throw HarnSecretError.backend(
                // The provider actually serving this host, not the keychain by
                // assumption. On a file-backed host the hard-coded name blamed
                // a mechanism that was never involved, which is the same class
                // of misreport this stage exists to remove.
                provider: secretProvider().providerName,
                message: "unsupported secret op: \(op)"
            )
        }
    }

    private func secretProvider() -> any SecretProvider {
        if let provider = context.secretProvider {
            return provider
        }
        // The resolver, not the keychain directly. On a host with no reachable
        // system store it hands back the user-scope file store, which is where
        // the grant staged the secret — the read and the write have to agree on
        // the backend or a reference resolves to nothing.
        return HarnSecretStoreResolver.resolve()
    }

    private func resolveSecretID(
        from params: ACPValue,
        allowEmptyName: Bool = false
    ) throws -> HarnSecretID {
        let object = params.objectValue ?? [:]
        if let reference = object["ref"]?.stringValue {
            return try HarnSecretProvider.parseReference(reference)
        }

        if let provider = object["provider"]?.stringValue,
           !provider.isEmpty,
           provider != HarnSecretProvider.keychainProviderName {
            throw HarnSecretError.unsupported(provider: provider, operation: "host bridging")
        }

        let idObject = object["id"]?.objectValue ?? [:]
        let namespace = object["namespace"]?.stringValue
            ?? idObject["namespace"]?.stringValue
            ?? ""
        let name = object["name"]?.stringValue
            ?? idObject["name"]?.stringValue
            ?? ""
        let versionValue = object["version"] ?? idObject["version"] ?? .null
        let version = try secretVersion(from: versionValue)

        if !allowEmptyName && name.isEmpty {
            throw HarnSecretError.backend(
                provider: HarnSecretProvider.keychainProviderName,
                message: "secret id requires a non-empty name"
            )
        }

        return HarnSecretID(namespace: namespace, name: name, version: version)
    }

    private func secretVersion(from value: ACPValue) throws -> HarnSecretVersion {
        if value == .null {
            return .latest
        }
        if let intValue = value.intValue, intValue >= 0 {
            return .exact(UInt64(intValue))
        }
        if let stringValue = value.stringValue, stringValue.isEmpty {
            return .latest
        }
        if let stringValue = value.stringValue,
           let intValue = UInt64(stringValue) {
            return .exact(intValue)
        }
        throw HarnSecretError.backend(
            provider: HarnSecretProvider.keychainProviderName,
            message: "secret version must be an integer"
        )
    }

    private func secretMetaValue(_ meta: HarnSecretMeta) -> ACPValue {
        let version: ACPValue
        switch meta.id.version {
        case .latest:
            version = .null
        case .exact(let rawVersion):
            version = .int(Int(rawVersion))
        }

        let payload: [String: ACPValue] = [
            "id": .object([
                "namespace": .string(meta.id.namespace),
                "name": .string(meta.id.name),
                "version": version
            ]),
            "provider": .string(meta.provider)
        ]
        return .object(payload)
    }
}
