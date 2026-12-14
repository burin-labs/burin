//
//  HarnSecretKey.swift
//  BurinCore
//
//  One owner for how a `HarnSecretID` becomes storage identity. The Keychain
//  backend splits an id across a service name and an account name; the
//  file backend needs a single flat key. Both must agree on component
//  encoding and on how an explicit version is spelled, so the rules live here
//  rather than being restated per backend.
//

import Foundation

enum HarnSecretKey {
    static let allowedComponentCharacters = CharacterSet.alphanumerics.union(
        CharacterSet(charactersIn: "-._~/")
    )

    static func encodeComponent(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: allowedComponentCharacters) ?? raw
    }

    /// Keychain account component: the name plus any explicit version.
    static func accountName(for id: HarnSecretID) -> String {
        let base = encodeComponent(id.name)
        switch id.version {
        case .latest:
            return base
        case .exact(let version):
            return "\(base)#v\(version)"
        }
    }

    static func decodeAccountName(_ raw: String) -> (name: String, version: HarnSecretVersion)? {
        let (encodedName, version) = splitVersion(raw)
        guard let name = encodedName.removingPercentEncoding else {
            return nil
        }
        return (name, version)
    }

    static func splitVersion(_ value: String) -> (String, HarnSecretVersion) {
        guard let marker = value.range(of: "#v", options: .backwards) else {
            return (value, .latest)
        }
        let suffix = value[marker.upperBound...]
        guard let version = UInt64(suffix) else {
            return (value, .latest)
        }
        return (String(value[..<marker.lowerBound]), .exact(version))
    }

    /// Component characters for the namespace half of a flat storage key.
    /// "/" is the key separator there, so it must not survive encoding even
    /// though the Keychain backend tolerates it inside a service name.
    private static let allowedKeyNamespaceCharacters = allowedComponentCharacters
        .subtracting(CharacterSet(charactersIn: "/"))

    /// Flat key for single-file backends. The namespace is encoded without a
    /// literal "/", so splitting on the first separator recovers both halves
    /// even when the namespace or the name itself contains a slash.
    static func storageKey(for id: HarnSecretID) -> String {
        let namespace = id.namespace
            .addingPercentEncoding(withAllowedCharacters: allowedKeyNamespaceCharacters)
            ?? id.namespace
        return "\(namespace)/\(accountName(for: id))"
    }

    static func decodeStorageKey(_ raw: String) -> HarnSecretID? {
        guard let separator = raw.firstIndex(of: "/") else { return nil }
        let encodedNamespace = String(raw[..<separator])
        let account = String(raw[raw.index(after: separator)...])
        guard let namespace = encodedNamespace.removingPercentEncoding,
              let decoded = decodeAccountName(account) else {
            return nil
        }
        return HarnSecretID(namespace: namespace, name: decoded.name, version: decoded.version)
    }
}
