import XCTest
@testable import BurinApp
@testable import BurinCore

/// The settings pane and a turn have to give the same answer about whether a
/// provider is configured. Before bc#6682 the pane asked whether a value was
/// stored, which is a different question — and the two questions disagree in
/// both directions.
@MainActor
final class ProviderCredentialReadinessTests: XCTestCase {

    private func keyedProvider() throws -> ProviderRegistry.Provider {
        try XCTUnwrap(
            ProviderRegistry.shared.providers().first {
                $0.requiresAPIKey && !$0.authEnvKeys.isEmpty
            }
        )
    }

    /// The bc#6651 shape. A credential resolves, so a stored-value check calls
    /// the provider ready, but credential access is off for this process and
    /// projection drops the raw value before any turn receives it. The pane
    /// must not call that ready.
    func testResolvedCredentialThatProjectionWillDropReadsAsBlocked() throws {
        let provider = try keyedProvider()

        let readiness = HarnLLMEnvironment.credentialReadiness(
            keychainDisabled: true,
            credentialResolver: { candidate, _, _ in
                guard candidate.name == provider.name else { return nil }
                return .init(envKey: candidate.authEnvKeys[0], value: "sk-raw-value", supply: .saved)
            }
        )

        XCTAssertEqual(
            readiness[provider.name.lowercased()],
            .blockedByDisabledCredentialAccess(.saved)
        )
        XCTAssertEqual(
            APIKeyStatusBadge.badge(for: readiness[provider.name.lowercased()] ?? .absent),
            .problem(SettingsL10n.APIKeys.keyCannotReachTasks)
        )
    }

    /// The paired positive: the same credential, with credential access on,
    /// reaches the runtime and reads as ready. Without this the test above
    /// would pass on an implementation that called everything blocked.
    func testSameCredentialReadsAsUsableWhenProjectionIsEnabled() throws {
        let provider = try keyedProvider()

        let readiness = HarnLLMEnvironment.credentialReadiness(
            keychainDisabled: false,
            credentialResolver: { candidate, _, _ in
                guard candidate.name == provider.name else { return nil }
                return .init(envKey: candidate.authEnvKeys[0], value: "sk-raw-value", supply: .saved)
            }
        )

        XCTAssertEqual(readiness[provider.name.lowercased()], .usable(.saved))
        XCTAssertEqual(
            APIKeyStatusBadge.badge(for: readiness[provider.name.lowercased()] ?? .absent),
            .ready(SettingsL10n.APIKeys.keySaved)
        )
    }

    /// A value that is already an opaque reference survives projection even
    /// with credential access off, because the broker forwards references
    /// untouched. Reporting it blocked would be the opposite error.
    func testOpaqueReferenceSurvivesDisabledCredentialAccess() throws {
        let provider = try keyedProvider()
        let reference = "\(HarnProviderCredentialBroker.referencePrefix)burin.provider_auth/key"

        let readiness = HarnLLMEnvironment.credentialReadiness(
            keychainDisabled: true,
            credentialResolver: { candidate, _, _ in
                guard candidate.name == provider.name else { return nil }
                return .init(envKey: candidate.authEnvKeys[0], value: reference, supply: .saved)
            }
        )

        XCTAssertEqual(readiness[provider.name.lowercased()], .usable(.saved))
    }

    /// The other direction of the same divergence: a key supplied by the
    /// process environment outranks storage, so a turn uses it while a
    /// stored-value check reports nothing. The pane used to tell that user to
    /// add a key they already had.
    func testProcessEnvironmentKeyReadsAsUsableWithNothingStored() throws {
        let provider = try keyedProvider()

        let readiness = HarnLLMEnvironment.credentialReadiness(
            keychainDisabled: false,
            credentialResolver: { candidate, _, _ in
                guard candidate.name == provider.name else { return nil }
                return .init(
                    envKey: candidate.authEnvKeys[0],
                    value: "sk-from-env",
                    supply: .processEnvironment
                )
            }
        )

        XCTAssertEqual(readiness[provider.name.lowercased()], .usable(.processEnvironment))
        XCTAssertEqual(
            APIKeyStatusBadge.badge(for: readiness[provider.name.lowercased()] ?? .absent),
            .ready(SettingsL10n.APIKeys.keyFromEnvironment)
        )
    }

    /// The badge names its source rather than claiming every ready key was
    /// saved here, so nobody goes looking for a stored value to change.
    func testEveryReadySupplyGetsItsOwnWording() {
        let texts: [String] = [
            HarnLLMEnvironment.CredentialSupply.processEnvironment,
            .environmentFile(path: "/tmp/keys.env"),
            .saved
        ].compactMap {
            guard case .ready(let text) = APIKeyStatusBadge.badge(for: .usable($0)) else {
                return nil
            }
            return text
        }

        XCTAssertEqual(Set(texts).count, 3, "each supply must read differently")
        XCTAssertEqual(APIKeyStatusBadge.badge(for: .absent), APIKeyStatusBadge.none)
    }

    /// The file tier is a pointer file, a project's `.env` or `~/.burin/.env`.
    /// The pane called every one of them "this project's .env", so a key read
    /// from a shared file outside the project was reported as the project's.
    /// It must name the file that answered.
    func testAKeyFromAFileNamesThatFile() throws {
        let provider = try XCTUnwrap(
            ProviderRegistry.shared.providers().first { candidate in
                candidate.requiresAPIKey && !candidate.authEnvKeys.isEmpty
                    && candidate.authEnvKeys.allSatisfy { ProcessInfo.processInfo.environment[$0] == nil }
            }
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("key-source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("shared.env")
        try "\(provider.authEnvKeys[0])=sk-from-shared-file\n".write(to: file, atomically: true, encoding: .utf8)

        let readiness = HarnLLMEnvironment.credentialReadiness(
            keychainDisabled: false,
            secrets: SecretsManager(envCandidates: [file.path], credentialClient: EmptyCredentialClient())
        )

        let path = (file.path as NSString).standardizingPath
        XCTAssertEqual(readiness[provider.name.lowercased()], .usable(.environmentFile(path: path)))
        guard case .ready(let text) = APIKeyStatusBadge.badge(
            for: readiness[provider.name.lowercased()] ?? .absent
        ) else {
            return XCTFail("a key read from a file is ready")
        }
        XCTAssertTrue(text.contains("shared.env"), text)
        XCTAssertFalse(text.contains("this project"), text)
    }

    /// A provider that resolves nothing must read absent rather than fall out
    /// of the answer entirely, so a caller cannot mistake a missing key for a
    /// provider the pane forgot to ask about.
    func testEveryKeyedCatalogProviderIsAnswered() {
        let readiness = HarnLLMEnvironment.credentialReadiness(
            keychainDisabled: false,
            credentialResolver: { _, _, _ in nil }
        )
        let keyed = ProviderRegistry.shared.providers().filter(\.requiresAPIKey)

        XCTAssertFalse(keyed.isEmpty)
        for provider in keyed {
            XCTAssertEqual(
                readiness[provider.name.lowercased()],
                .absent,
                "\(provider.name) went unanswered"
            )
        }
    }

    /// The pane must not keep its own provider-name table. If a row's
    /// `LLMProviderType` did not map onto the catalog key readiness reports
    /// under, every badge would silently read absent.
    func testSettingsRowsLookUpUnderTheCatalogKey() {
        let rows: [LLMProviderType] = [
            .anthropic, .openai, .openrouter, .vercelAIGateway, .huggingface, .together
        ]
        let catalogKeys = Set(ProviderRegistry.shared.providers().map { $0.name.lowercased() })

        for row in rows {
            XCTAssertTrue(
                catalogKeys.contains(row.harnName),
                "\(row.rawValue) has no catalog provider under '\(row.harnName)'"
            )
        }
    }
}
