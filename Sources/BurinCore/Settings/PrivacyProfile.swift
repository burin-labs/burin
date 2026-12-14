//
//  PrivacyProfile.swift
//  BurinCore
//
//  The machine's inference destination ceiling. The TUI reads and writes the
//  same `privacy` block in ~/.burin/config.json. Hosts resolve it outside the
//  Harn sandbox and pass it to the inference boundary for enforcement. Before
//  a person saves a destination choice, inference stays on this machine.
//

import Foundation

public enum InferenceReach: String, Codable, Equatable, Sendable, CaseIterable {
    case localOnly
    case hostedOpenWeight
    case anyHosted
}

public struct PrivacyProfile: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case inferenceReach, allowTrainingDiscounts
    }

    private struct FieldKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public var inferenceReach: InferenceReach
    public var allowTrainingDiscounts: Bool
    public init(
        inferenceReach: InferenceReach = .localOnly,
        allowTrainingDiscounts: Bool = false
    ) {
        self.inferenceReach = inferenceReach
        self.allowTrainingDiscounts = allowTrainingDiscounts
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: FieldKey.self)
        let declared = Set(CodingKeys.allCases.map(\.rawValue))
        let keys = Set(fields.allKeys.map(\.stringValue))
        guard keys.isSubset(of: declared),
              keys.contains(CodingKeys.inferenceReach.rawValue),
              keys.contains(CodingKeys.allowTrainingDiscounts.rawValue) else {
            throw PrivacyProfileError.invalidConfiguration
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        inferenceReach = try container.decode(InferenceReach.self, forKey: .inferenceReach)
        allowTrainingDiscounts = try container.decode(Bool.self, forKey: .allowTrainingDiscounts)
    }

    public static let rootKey = "privacy"

    public static let hostBoundaryEnvironmentKey = "HARN_INFERENCE_BOUNDARY_JSON"

    /// Harn owns admission, route facts, training controls, and nested ceilings.
    public var hostBoundaryJSON: String {
        let reach: String = switch inferenceReach {
        case .localOnly: "local_only"
        case .hostedOpenWeight: "hosted_open_weight"
        case .anyHosted: "any_hosted"
        }
        return "{\"reach\":\"\(reach)\",\"allow_training_discounts\":\(allowTrainingDiscounts)}"
    }

    /// Unattested remote services cannot promise either destination or training restrictions.
    public func requireUnattestedRemoteInference() throws {
        guard inferenceReach == .anyHosted, allowTrainingDiscounts else {
            throw PrivacyProfileError.remoteCeilingUnavailable
        }
    }

    public static func configPath() -> String {
        BurinPlatformPaths.burinFile("config.json")
    }

    /// The effective boundary: saved consent, or local-only before a choice.
    public static func loadValidated(path: String = configPath()) throws -> PrivacyProfile {
        try loadSaved(path: path) ?? PrivacyProfile()
    }

    /// The persisted choice. `nil` means no destination choice was saved.
    /// Inference hosts use `loadValidated` to enforce the local-only floor.
    /// A supplied damaged profile stops launch rather than reading as absent.
    public static func loadSaved(path: String = configPath()) throws -> PrivacyProfile? {
        do {
            switch try BurinConfigFile.read(path: path, keyPath: [rootKey], defaultValue: Stored.absent) {
            case .absent: return nil
            case .saved(let profile): return profile
            }
        } catch {
            // Decoder errors may quote user-supplied values. Never surface them.
            throw PrivacyProfileError.invalidConfiguration
        }
    }

    private enum Stored: Decodable {
        case absent
        case saved(PrivacyProfile)

        init(from decoder: Decoder) throws {
            self = .saved(try PrivacyProfile(from: decoder))
        }
    }

    @discardableResult
    public static func update(
        path: String = configPath(),
        _ mutate: (inout PrivacyProfile) -> Void
    ) throws -> PrivacyProfile {
        try BurinConfigFile.update(
            path: path,
            keyPath: [rootKey],
            defaultValue: PrivacyProfile(),
            mutate
        )
    }
}

/// Presentation history, separate from the inference authority enforced by the runtime.
public enum HostedProviderDisclosure {
    private static let key = "hostedProviderDisclosure"

    public static func load(path: String = PrivacyProfile.configPath()) throws -> [String]? {
        try BurinConfigFile.read(path: path, keyPath: [key], defaultValue: Optional<[String]>.none)
    }

    public static func save(_ providers: [String], path: String = PrivacyProfile.configPath()) throws {
        _ = try BurinConfigFile.update(path: path, keyPath: [key], defaultValue: [String]()) {
            $0 = Array(Set($0 + providers)).sorted()
        }
    }
}

public enum PrivacyProfileError: Error, LocalizedError {
    case invalidConfiguration
    case remoteCeilingUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "Burin's privacy settings could not be read. Repair the privacy profile before starting model requests."
        case .remoteCeilingUnavailable:
            "This remote service cannot confirm your privacy settings. Use a supervised local server, or allow all hosted inference and training discounts in Settings. Your prompt and code have not been sent."
        }
    }
}
