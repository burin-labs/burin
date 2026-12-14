//
//  ConnectedServicesSettings.swift
//  BurinCore
//
//  Typed projection of the service enablement list shared by the IDE and TUI.
//  Credentials and provider behavior remain in their connector packages.
//

import Foundation

public struct ConnectedService: RawRepresentable, Codable, Hashable, Comparable, Sendable {
    public let rawValue: String

    public init?(rawValue: String) {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidIdentifier(normalized) else { return nil }
        self.rawValue = normalized
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let value = Self(rawValue: raw) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid connected-service identifier.")
            )
        }
        self = value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public static let duffel = Self(rawValue: "duffel")!
    public static let googleWorkspace = Self(rawValue: "google_workspace")!

    private static func isValidIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128 else { return false }
        return value.utf8.allSatisfy { byte in
            (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 46 || byte == 95
        }
    }
}

/// The user's explicit choices. Absence from both lists is not a decision: it
/// means "whatever the Harn connector registry reports". The TUI host resolves
/// the two together in `burin_tui_util::connected_services` (bc#6257); this
/// type stays a faithful reader/writer of the same subtree so both surfaces
/// share one file.
public struct ConnectedServicesSettings: Codable, Equatable, Sendable {
    public var enabled: [ConnectedService]
    /// Services the user turned off, recorded explicitly so a later
    /// `harn connect` cannot silently re-admit something they declined.
    public var disabled: [ConnectedService]

    public init(enabled: [ConnectedService] = [], disabled: [ConnectedService] = []) {
        let declined = Set(disabled)
        self.enabled = Array(Set(enabled).subtracting(declined)).sorted { $0.rawValue < $1.rawValue }
        self.disabled = Array(declined).sorted { $0.rawValue < $1.rawValue }
    }

    private enum CodingKeys: String, CodingKey { case enabled, disabled }

    public init(from decoder: Decoder) throws {
        try rejectUnknownExternalActionKeys(decoder, allowed: ["enabled", "disabled"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            enabled: try values.decodeIfPresent([ConnectedService].self, forKey: .enabled) ?? [],
            disabled: try values.decodeIfPresent([ConnectedService].self, forKey: .disabled) ?? []
        )
    }

    public static func load(
        configURL: URL = URL(fileURLWithPath: BurinPlatformPaths.burinFile("config.json"))
    ) -> Self {
        decodeExternalActionSubtree(Self.self, key: "connectedServices", from: configURL) ?? Self()
    }

    /// The services the agent may use, given what Harn reports as usable.
    ///
    /// A connector Harn can actually reach is admitted unless the user turned
    /// it off; `enabled` still force-admits anything Harn cannot vouch for, so
    /// an existing opt-in keeps working when the registry is unavailable. This
    /// is the rule `ConnectedServicesConfig::admitted_ids` applies on the Rust
    /// host, held to it by the shared case table both are tested against
    /// (`contracts/connected_service_admission_cases.json`).
    public func admittedIdentifiers(usable: [ConnectedService]) -> [String] {
        Set(usable + enabled)
            .subtracting(Set(disabled))
            .map(\.rawValue)
            .sorted()
    }

    @discardableResult
    public static func setEnabled(
        _ service: ConnectedService,
        enabled: Bool,
        configURL: URL = URL(fileURLWithPath: BurinPlatformPaths.burinFile("config.json"))
    ) throws -> Self {
        try BurinConfigFile.update(
            path: configURL.path,
            keyPath: ["connectedServices"],
            defaultValue: Self()
        ) { settings in
            settings.enabled.removeAll { $0 == service }
            settings.disabled.removeAll { $0 == service }
            if enabled {
                settings.enabled.append(service)
            } else {
                settings.disabled.append(service)
            }
            settings.enabled.sort { $0.rawValue < $1.rawValue }
            settings.disabled.sort { $0.rawValue < $1.rawValue }
        }
    }
}
