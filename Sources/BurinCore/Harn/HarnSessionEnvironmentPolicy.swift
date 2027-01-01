//
//  HarnSessionEnvironmentPolicy.swift
//  BurinCore
//
//  Typed projection of Harn's ACP session environment authority.
//

import Foundation

/// Typed projection of Harn's ACP `environmentPolicy` session extension.
///
/// Harn owns resolution, confinement, and receipts. Burin only declares the
/// value-free launch contract and places env-backed values in the child
/// process long enough for Harn to snapshot them.
public struct HarnSessionEnvironmentPolicy: Sendable, Equatable {
    enum PreparationError: Error { case grantsRequireGrantedPolicy }
    public enum Kind: String, Sendable {
        case inherited
        case isolated
        case granted
    }

    public enum Audience: String, Sendable {
        case session
        case inProcess = "in_process"
    }

    public enum GrantSource: Sendable, Equatable {
        case environment(String)
        case literal(String)
    }

    public struct Grant: Sendable, Equatable {

        public let name: String
        public let source: GrantSource
        public let exposedEnvironmentVariable: String
        public let audience: Audience

        public init(
            name: String,
            sourceEnvironmentVariable: String,
            exposedEnvironmentVariable: String,
            audience: Audience = .session
        ) {
            self.name = name
            self.source = .environment(sourceEnvironmentVariable)
            self.exposedEnvironmentVariable = exposedEnvironmentVariable
            self.audience = audience
        }

        public init(name: String, literalValue: String, exposedEnvironmentVariable: String, audience: Audience) {
            self.name = name
            self.source = .literal(literalValue)
            self.exposedEnvironmentVariable = exposedEnvironmentVariable
            self.audience = audience
        }

        var acpSource: ACPValue {
            switch source {
            case .environment(let variable):
                // A child's copy of a credential is filtered from what it prints.
                .object([
                    audience == .session && Self.namesCredential(variable) ? "secret_env" : "env":
                        .object(["var": .string(variable)])
                ])
            case .literal(let value):
                .object(["literal": .object(["value": .string(value)])])
            }
        }

        /// The TUI declares the same list;
        /// `test-fixtures/credential-environment-names.json` holds both to it.
        static func namesCredential(_ variable: String) -> Bool {
            let name = variable.uppercased()
            return ["TOKEN", "SECRET", "PASSWORD", "API_KEY", "OAUTH_KEY", "HEADERS", "PRIVATE_KEY"]
                .contains { name.contains($0) }
        }
    }

    public static let inherited = HarnSessionEnvironmentPolicy(kind: .inherited)
    public static let isolated = HarnSessionEnvironmentPolicy(kind: .isolated)

    public let kind: Kind
    public let grants: [Grant]
    private let optionalInheritedSources: Set<String>

    public init(kind: Kind, grants: [Grant] = []) {
        self.kind = kind
        self.grants = grants
        self.optionalInheritedSources = []
    }

    private init(kind: Kind, grants: [Grant], optionalInheritedSources: Set<String>) {
        self.kind = kind
        self.grants = grants
        self.optionalInheritedSources = optionalInheritedSources
    }

    var optionalInheritedSourceCount: Int { optionalInheritedSources.count }

    func replacingGrants(_ grants: [Grant]) -> Self {
        let retained = Set(grants.compactMap { grant -> String? in
            guard case .environment(let variable) = grant.source,
                  grant.name == "burin-env:\(variable)",
                  grant.exposedEnvironmentVariable == variable else { return nil }
            return variable
        })
        return Self(kind: kind, grants: grants, optionalInheritedSources: optionalInheritedSources.intersection(retained))
    }

    /// Only synthesized inherited sources may follow a launcher's measured
    /// omission. Explicit grants and the required literal never become optional.
    func omittingUnavailableInheritedSource(_ variable: String, grantName: String) -> Self? {
        // Harn reports normalized wire names. Correlate both structured fields
        // with exactly one synthesized inherited source; a source name alone
        // cannot authorize dropping an explicit or ambiguous grant.
        let matching = grants.filter { grant in
            guard case .environment(let source) = grant.source,
                  optionalInheritedSources.contains(source) else { return false }
            return source.trimmingCharacters(in: .whitespacesAndNewlines) == variable
                && grant.name.trimmingCharacters(in: .whitespacesAndNewlines) == grantName
        }
        guard matching.count == 1, let missing = matching.first else { return nil }
        let retained = grants.filter { $0 != missing }
        guard retained.count == grants.count - 1 else { return nil }
        return replacingGrants(retained)
    }

    /// The machine's model ceiling is required even for isolated sessions.
    func requiringInferenceBoundary(_ boundary: String, environment: [String: String]) throws -> Self {
        guard kind == .granted || grants.isEmpty else { throw PreparationError.grantsRequireGrantedPolicy }
        let key = PrivacyProfile.hostBoundaryEnvironmentKey
        // Harn forbids grants on inherited/isolated policies. Name the exact
        // inherited snapshot through the existing grant owner, excluding the
        // reserved ceiling, so the ceiling can stay in-process in every case.
        let declared = kind == .inherited
            ? Self.granting(environmentVariables: environment.keys.filter { $0 != key }) : self
        let retained = declared.grants.filter { $0.exposedEnvironmentVariable != key && $0.name != "burin-inference-boundary" }
        return Self(kind: .granted, grants: retained + [
            Grant(name: "burin-inference-boundary", literalValue: boundary,
                  exposedEnvironmentVariable: key, audience: .inProcess)
        ], optionalInheritedSources: kind == .inherited ? Set(environment.keys.filter { $0 != key }) : [])
    }

    /// Declare an exact environment overlay. Provider credentials stay inside
    /// Harn's process; ordinary settings remain available to session
    /// children. Sorting makes grant receipts deterministic.
    public static func granting(environmentVariables names: some Sequence<String>) -> Self {
        let inProcess = HarnVMBridge.providerCredentialEnvironmentKeys
        let grants = Set(names)
            .filter { !$0.isEmpty }
            .sorted()
            .map {
                Grant(
                    name: "burin-env:\($0)",
                    sourceEnvironmentVariable: $0,
                    exposedEnvironmentVariable: $0,
                    audience: inProcess.contains($0) ? .inProcess : .session
                )
            }
        return Self(kind: .granted, grants: grants)
    }

    /// Adds settings Burin itself chose for this launch to a granted policy.
    func alsoGranting(environmentVariables names: some Sequence<String>) -> Self {
        guard kind == .granted else { return self }
        let added = Self.granting(environmentVariables: names).grants
        let replaced = Set(added.map(\.exposedEnvironmentVariable))
        return replacingGrants(
            (grants.filter { !replaced.contains($0.exposedEnvironmentVariable) } + added).sorted { $0.name < $1.name }
        )
    }

    /// The wire shape, always stating the kind by name. Omission is not a
    /// synonym for `inherited`: what an omitted `environmentPolicy` resolves
    /// to is Harn's default, and v0.10.140 flipped that default to `isolated`.
    /// A surface that means "the launching process's own environment, on
    /// purpose" says so, and a later default flip is then a behavior change
    /// Harn owns rather than one Burin absorbs silently.
    var acpValue: ACPValue {
        .object([
            "kind": .string(kind.rawValue),
            "grants": .array(grants.map { grant in
                .object([
                    "name": .string(grant.name),
                    "source": grant.acpSource,
                    "expose_as_env": .string(grant.exposedEnvironmentVariable),
                    "expose_to": .string(grant.audience.rawValue)
                ])
            })
        ])
    }
}

extension HarnVMBridge {
    static func sessionNewParams(
        cwd: String,
        environmentPolicy: HarnSessionEnvironmentPolicy,
        workspaceCheckpoint: Bool
    ) -> ACPValue {
        .object([
            "cwd": .string(cwd),
            "environmentPolicy": environmentPolicy.acpValue,
            "workspaceCheckpoint": .bool(workspaceCheckpoint)
        ])
    }
}
