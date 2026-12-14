//
//  ProviderCredentialProjection.swift
//  BurinCore
//
//  Partitioned outcome of projecting host-resolved provider credentials
//  into Harn references. A bare `[String: String]` cannot tell "no key
//  was configured" from "staging dropped every key" (bc#6679).
//

import Foundation

/// Why a discovered credential did not become a session grant.
public enum ProviderCredentialOmissionKind: String, Sendable, Equatable {
    /// `BURIN_SKIP_KEYCHAIN` / hermetic-run contract: raw values are withheld
    /// on purpose. Distinct from a staging failure.
    case keychainDisabled
    /// The helper could not stage the value. `reason` is redacted helper text.
    case stagingFailed
    /// The env value was present but empty after trim.
    case emptyValue
}

public struct ProviderCredentialOmission: Sendable, Equatable {
    public let envKey: String
    public let kind: ProviderCredentialOmissionKind
    public let reason: String
}

public struct ProviderCredentialProjection: Sendable, Equatable {
    public let granted: [String: String]
    public let omitted: [ProviderCredentialOmission]

    public var omittedEnvKeys: [String] {
        omitted.map(\.envKey).sorted()
    }

    public var isStagingFailure: Bool {
        omitted.contains { $0.kind == .stagingFailed }
    }

    public var isKeychainDisabled: Bool {
        omitted.contains { $0.kind == .keychainDisabled }
    }
}
