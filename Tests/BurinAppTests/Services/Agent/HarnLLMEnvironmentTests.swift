import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class HarnLLMEnvironmentTests: XCTestCase {
    func testRoutePreviewAgreesWithTheEnvironmentSecretProvider() {
        let keys = ["BURIN_SKIP_KEYCHAIN", "HARN_SECRET_PROVIDERS"]
        let prior = keys.map { key in getenv(key).map { String(cString: $0) } }
        defer {
            for (key, value) in zip(keys, prior) {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        setenv("BURIN_SKIP_KEYCHAIN", "1", 1)
        setenv("HARN_SECRET_PROVIDERS", "env", 1)
        let credentials = ["OPENAI_API_KEY": "public-environment-provider-fixture"]
        let preview = RouteOnlyCredentialProjector().references(for: credentials)
        let execution = HarnProviderCredentialBroker(referenceNamespace: "preview-\(UUID())", environment: ProcessInfo.processInfo.environment).references(for: credentials)
        XCTAssertEqual(Set(execution.keys), Set(credentials.keys), "the selected environment provider must grant the known input")
        XCTAssertEqual(Set(preview.keys), Set(execution.keys), "readiness must not reject supply that execution can grant")
        XCTAssertFalse(preview.values.contains(credentials["OPENAI_API_KEY"]!))
    }

    func testRoutePreviewHasTheSameDisabledCredentialEligibilityAsExecution() {
        let credentials = [
            "RAW_KEY": "fixture-raw-key",
            "REFERENCE_KEY": HarnProviderCredentialBroker.referencePrefix + "fixture-reference"
        ]
        let preview = RouteOnlyCredentialProjector(keychainDisabled: true).references(for: credentials)
        let execution = HarnProviderCredentialBroker(
            stageCredentials: { _ in
                XCTFail("Disabled credential access must never stage a raw key")
                return .failed(reason: "unexpected staging")
            },
            keychainDisabled: { true }
        ).references(for: credentials)
        XCTAssertEqual(Set(preview.keys), Set(execution.keys))
        XCTAssertEqual(Set(preview.keys), ["REFERENCE_KEY"])
        XCTAssertFalse(preview.values.contains("fixture-raw-key"))
        let enabled = RouteOnlyCredentialProjector(keychainDisabled: false).references(for: credentials)
        XCTAssertEqual(Set(enabled.keys), Set(credentials.keys))
    }

    func testFixtureResolutionKeepsRouteButNeverProjectsProviderSupply() async throws {
        let selected = try XCTUnwrap(
            ProviderRegistry.shared.providers().first {
                $0.requiresAPIKey && !$0.authEnvKeys.isEmpty
            }
        )
        let selectedKey = try XCTUnwrap(selected.authEnvKeys.first)
        let selectedValue = "selected-\(UUID().uuidString)"
        setenv(selectedKey, selectedValue, 1)
        defer { unsetenv(selectedKey) }
        let projector = RecordingProviderCredentialProjector()

        let resolution = await HarnLLMEnvironment.resolve(
            providerName: selected.name,
            modelName: "fixture-model",
            includeEscalationCandidates: true,
            modelSource: .fixture,
            credentialProjector: projector
        )

        XCTAssertTrue(projector.credentials.isEmpty)
        XCTAssertEqual(resolution.environment["HARN_LLM_PROVIDER"], selected.name)
        XCTAssertEqual(resolution.environment["HARN_LLM_MODEL"], "fixture-model")
        XCTAssertNil(resolution.environment[selectedKey])
        XCTAssertEqual(resolution.route.runtimeProvider, selected.name)
        XCTAssertEqual(resolution.route.supply, .fixture)
    }

    func testPersonalKeyKeepsDirectProviderRoute() async throws {
        let selected = try XCTUnwrap(
            ProviderRegistry.shared.providers().first {
                $0.requiresAPIKey && !$0.authEnvKeys.isEmpty
            }
        )
        let selectedKey = try XCTUnwrap(selected.authEnvKeys.first)
        let selectedValue = "selected-\(UUID().uuidString)"
        setenv(selectedKey, selectedValue, 1)
        defer { unsetenv(selectedKey) }
        let projector = RecordingProviderCredentialProjector()

        let resolution = await HarnLLMEnvironment.resolve(
            providerName: selected.name,
            credentialProjector: projector
        )
        let env = resolution.environment

        XCTAssertEqual(env["HARN_LLM_PROVIDER"], selected.name)
        XCTAssertEqual(projector.credentials, [selectedKey: selectedValue])
        XCTAssertEqual(resolution.route.supply, .direct)
        XCTAssertEqual(resolution.route.runtimeProvider, env["HARN_LLM_PROVIDER"])
    }

    func testLocalProviderKeepsDirectRoute() async throws {
        let selected = try XCTUnwrap(
            ProviderRegistry.shared.provider(named: "ollama")
        )
        let projector = RecordingProviderCredentialProjector()
        let priorHost = getenv("OLLAMA_HOST").map { String(cString: $0) }
        defer {
            if let priorHost { setenv("OLLAMA_HOST", priorHost, 1) } else { unsetenv("OLLAMA_HOST") }
        }
        setenv("OLLAMA_HOST", " \n127.0.0.1:11439\t ", 1)

        let resolution = await HarnLLMEnvironment.resolve(
            providerName: selected.name,
            credentialProjector: projector
        )
        let env = resolution.environment
        setenv("OLLAMA_HOST", "http://127.0.0.1:11440", 1)

        XCTAssertEqual(env["OLLAMA_HOST"], "http://127.0.0.1:11439", "assembly must freeze the normalized endpoint")
        XCTAssertEqual(env["HARN_LLM_PROVIDER"], selected.name)
        XCTAssertTrue(projector.credentials.isEmpty)
        XCTAssertEqual(resolution.route.supply, .local)
        XCTAssertEqual(resolution.route.runtimeProvider, env["HARN_LLM_PROVIDER"])
    }

    func testOnlyAModelOnThisMacIsLeftToHarnsTimeLimit() async throws {
        let keys = ["OLLAMA_HOST", "HARN_LLM_TIMEOUT"]
        let prior = keys.map { key in getenv(key).map { String(cString: $0) } }
        defer {
            for (key, value) in zip(keys, prior) {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        unsetenv("HARN_LLM_TIMEOUT")
        let hosted = try XCTUnwrap(ProviderRegistry.shared.providers().first(where: \.requiresAPIKey))
        func limit(_ provider: String, server: String) async -> String? {
            setenv("OLLAMA_HOST", server, 1)
            return await HarnLLMEnvironment.build(
                providerName: provider,
                credentialProjector: RecordingProviderCredentialProjector(),
                requestLimitSeconds: 180
            )["HARN_LLM_TIMEOUT"]
        }

        let here = await limit("ollama", server: "http://127.0.0.1:11439")
        let otherComputer = await limit("ollama", server: "http://models.example.com:11434")
        let online = await limit(hosted.name, server: "http://127.0.0.1:11439")
        setenv("HARN_LLM_TIMEOUT", "900", 1)
        let named = await limit("ollama", server: "http://127.0.0.1:11439")
        XCTAssertNil(here)
        XCTAssertEqual(named, "900", "a limit set when starting Burin must reach the session")
        XCTAssertEqual(otherComputer, "180")
        XCTAssertEqual(online, "180")
    }

    func testOneShotBuildIncludesOnlySelectedProviderCredential() async throws {
        let providers = ProviderRegistry.shared.providers().filter {
            $0.requiresAPIKey && !$0.authEnvKeys.isEmpty
        }
        let selected = try XCTUnwrap(providers.first)
        let unrelated = try XCTUnwrap(providers.dropFirst().first {
            $0.authEnvKeys.first != selected.authEnvKeys.first
        })
        let selectedKey = try XCTUnwrap(selected.authEnvKeys.first)
        let unrelatedKey = try XCTUnwrap(unrelated.authEnvKeys.first)
        let selectedValue = "selected-\(UUID().uuidString)"
        let unrelatedValue = "unrelated-\(UUID().uuidString)"
        setenv(selectedKey, selectedValue, 1)
        setenv(unrelatedKey, unrelatedValue, 1)
        defer {
            unsetenv(selectedKey)
            unsetenv(unrelatedKey)
        }
        let projector = RecordingProviderCredentialProjector()

        let env = await HarnLLMEnvironment.build(
            providerName: selected.name,
            credentialProjector: projector
        )

        let projected = try XCTUnwrap(env[selectedKey])
        XCTAssertTrue(projected.hasPrefix("harn-secret://"))
        XCTAssertNotEqual(projected, selectedValue)
        XCTAssertFalse(env.values.contains(selectedValue))
        XCTAssertEqual(projector.credentials, [selectedKey: selectedValue])
        XCTAssertNil(
            env[unrelatedKey],
            "a one-shot session must not receive another configured provider's credential"
        )
    }

    func testAgentBuildIncludesConfiguredEscalationCandidateCredential() async throws {
        let providers = ProviderRegistry.shared.providers().filter {
            $0.requiresAPIKey && !$0.authEnvKeys.isEmpty
        }
        let selected = try XCTUnwrap(providers.first)
        let candidate = try XCTUnwrap(providers.dropFirst().first {
            $0.authEnvKeys.first != selected.authEnvKeys.first
        })
        let selectedKey = try XCTUnwrap(selected.authEnvKeys.first)
        let candidateKey = try XCTUnwrap(candidate.authEnvKeys.first)
        let selectedValue = "selected-\(UUID().uuidString)"
        let candidateValue = "candidate-\(UUID().uuidString)"
        setenv(selectedKey, selectedValue, 1)
        setenv(candidateKey, candidateValue, 1)
        defer {
            unsetenv(selectedKey)
            unsetenv(candidateKey)
        }
        let projector = RecordingProviderCredentialProjector()

        let env = await HarnLLMEnvironment.build(
            providerName: selected.name,
            includeEscalationCandidates: true,
            credentialProjector: projector
        )

        XCTAssertTrue(try XCTUnwrap(env[selectedKey]).hasPrefix("harn-secret://"))
        XCTAssertTrue(
            try XCTUnwrap(env[candidateKey]).hasPrefix("harn-secret://"),
            "the full agent must declare usable candidates before Harn ranks its escalation target"
        )
        XCTAssertFalse(env.values.contains(selectedValue))
        XCTAssertFalse(env.values.contains(candidateValue))
        XCTAssertEqual(projector.credentials[selectedKey], selectedValue)
        XCTAssertEqual(projector.credentials[candidateKey], candidateValue)
        let credentialKeys = Set(providers.flatMap(\.authEnvKeys))
        XCTAssertTrue(
            env.allSatisfy { key, value in
                !credentialKeys.contains(key) || value.hasPrefix("harn-secret://")
            },
            "every provider credential admitted to the Harn session must be an opaque reference"
        )
    }

    func testBuildFailsClosedWhenCredentialCannotBeProjected() async throws {
        let selected = try XCTUnwrap(
            ProviderRegistry.shared.providers().first {
                $0.requiresAPIKey && !$0.authEnvKeys.isEmpty
            }
        )
        let selectedKey = try XCTUnwrap(selected.authEnvKeys.first)
        let selectedValue = "selected-\(UUID().uuidString)"
        setenv(selectedKey, selectedValue, 1)
        defer { unsetenv(selectedKey) }

        let env = await HarnLLMEnvironment.build(
            providerName: selected.name,
            credentialProjector: RejectingProviderCredentialProjector()
        )

        XCTAssertNil(env[selectedKey])
        XCTAssertFalse(env.values.contains(selectedValue))
    }
}

private final class RecordingProviderCredentialProjector: @unchecked Sendable,
    HarnProviderCredentialProjecting {
    private(set) var credentials: [String: String] = [:]

    func references(for credentials: [String: String]) -> [String: String] {
        self.credentials.merge(credentials) { _, new in new }
        return credentials.mapValues { _ in "harn-secret://test/projected" }
    }
}

private struct RejectingProviderCredentialProjector: HarnProviderCredentialProjecting {
    func references(for _: [String: String]) -> [String: String] {
        [:]
    }
}
