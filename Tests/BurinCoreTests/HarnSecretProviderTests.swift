import AcceptanceSupport
import XCTest
@testable import BurinCore

final class HarnSecretProviderTests: XCTestCase {
    func testCredentialStorePreconditionReadsTheKeychainUnlockBit() {
        XCTAssertFalse(HarnSecretProvider.keychainStatusIsUnlocked(0))
        XCTAssertTrue(
            HarnSecretProvider.keychainStatusIsUnlocked(HarnSecretProvider.keychainUnlockFlag)
        )
        XCTAssertTrue(
            HarnSecretProvider.keychainStatusIsUnlocked(
                HarnSecretProvider.keychainUnlockFlag | 0b110
            )
        )
    }

    func testCredentialStorePreconditionNarrowsTheHeadlessSplitToSelfHostedCI() {
        let error = HarnSecretError.notFound(
            provider: HarnSecretProvider.keychainProviderName,
            id: HarnSecretID(namespace: "", name: "synthetic")
        )
        XCTAssertTrue(
            CredentialStorePrecondition.isHeadlessSelfHostedKeychainSplit(
                error,
                environment: ["CI": "true", "RUNNER_ENVIRONMENT": "self-hosted"]
            )
        )
        XCTAssertFalse(
            CredentialStorePrecondition.isHeadlessSelfHostedKeychainSplit(
                error,
                environment: ["CI": "true", "RUNNER_ENVIRONMENT": "github-hosted"]
            )
        )
        XCTAssertFalse(
            CredentialStorePrecondition.isHeadlessSelfHostedKeychainSplit(
                HarnSecretError.backend(provider: "keychain", message: "unexpected"),
                environment: ["CI": "true", "RUNNER_ENVIRONMENT": "self-hosted"]
            )
        )
    }

    func testSystemProviderIsDeniedByDefaultUnderXCTest() async throws {
        if InMemorySecretProvider.useRealKeychain {
            throw XCTSkip("BURIN_TEST_KEYCHAIN explicitly enables the real integration lane")
        }
        XCTAssertTrue(SystemCredentialAccessPolicy.isDisabled())
        let provider = HarnSecretProvider(servicePrefix: "com.burin.test.system-access.")

        do {
            _ = try await provider.get(HarnSecretID(namespace: "", name: "prompt-canary"))
            XCTFail("Default XCTest process unexpectedly reached the system credential store")
        } catch let error as HarnSecretError {
            XCTAssertEqual(error, .unsupported(provider: "keychain", operation: "get"))
        }
    }

    func testRoundTripSetGetDelete() async throws {
        try await withProvider { provider in
            try await assertSecretProviderRoundTrip(provider)
        }
    }

    func testListByPrefixReturnsMatchingSecrets() async throws {
        try await withProvider { provider in
            let first = HarnSecretID(namespace: "github", name: "installation-1")
            let second = HarnSecretID(namespace: "github", name: "installation-2")
            let third = HarnSecretID(namespace: "github", name: "webhook-secret")

            try await provider.setString(first, value: "a")
            try await provider.setString(second, value: "b")
            try await provider.setString(third, value: "c")

            let items = try await provider.list(
                prefix: HarnSecretID(namespace: "github", name: "installation-")
            )
            XCTAssertEqual(items.map(\.id), [first, second])
            XCTAssertTrue(items.allSatisfy { $0.provider == provider.providerName })
        }
    }

    func testMissingKeyReturnsNotFoundError() async throws {
        try await withProvider { provider in
            let id = HarnSecretID(namespace: "missing", name: "secret")
            do {
                _ = try await provider.get(id)
                XCTFail("Expected missing secret error")
            } catch let error as HarnSecretError {
                XCTAssertEqual(
                    error,
                    .notFound(provider: provider.providerName, id: id)
                )
            }
        }
    }

    func testConcurrentAccessIsSafe() async throws {
        try await withProvider { provider in
            let namespace = "concurrent"
            let ids = (0..<24).map {
                HarnSecretID(namespace: namespace, name: "item-\($0)")
            }

            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, id) in ids.enumerated() {
                    group.addTask {
                        let expected = "value-\(index)"
                        try await provider.setString(id, value: expected)
                        let roundTrip = try await provider.getString(id)
                        XCTAssertEqual(roundTrip, expected)
                    }
                }
                try await group.waitForAll()
            }

            let items = try await provider.list(
                prefix: HarnSecretID(namespace: namespace, name: "item-")
            )
            XCTAssertEqual(items.count, ids.count)
        }
    }

    private func withProvider(
        _ body: @escaping (any SecretProvider) async throws -> Void
    ) async throws {
        #if canImport(Security)
        if InMemorySecretProvider.useRealKeychain {
            let provider = HarnSecretProvider(
                servicePrefix: TestKeychainScope.servicePrefix()
            )
            // Teardown has to run on the failure path too. Nothing else can
            // clean up a per-run service prefix once this instance is gone,
            // which is how an earlier run accumulated ~11k items.
            do {
                try await body(provider)
            } catch {
                try? provider.deleteAllCreatedItems()
                throw error
            }
            try provider.deleteAllCreatedItems()
            return
        }
        #endif
        try await body(InMemorySecretProvider())
    }
}

final class HarnSecretIntegrationTests: XCTestCase {
    // Exercises live host boundaries in the non-required integration lane. A
    // Harn child crash cannot SIGBUS the required `swift test` run, and a
    // locked login Keychain is classified separately from product failure.
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    func testRealProviderRoundTripSetGetDelete() async throws {
        #if canImport(Security)
        guard InMemorySecretProvider.useRealKeychain else {
            throw XCTSkip("BURIN_TEST_KEYCHAIN=1 enables the real Keychain boundary")
        }
        try await CredentialStorePrecondition.requireWritableStore()
        let provider = HarnSecretProvider(servicePrefix: TestKeychainScope.servicePrefix())
        defer { try? provider.deleteAllCreatedItems() }
        try await assertSecretProviderRoundTrip(provider)
        #else
        throw XCTSkip("The Keychain provider is available only on Apple platforms")
        #endif
    }

    func testLightweightPipelineRunnerUsesInjectedProviderForKeychainReference() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")

        // The Harn child never reads the macOS Keychain. It sends `secret.*`
        // host calls back to this process, where the injected provider owns
        // storage. Keep this bridge assertion hermetic so a locked or changing
        // login Keychain cannot masquerade as lost runner state. The
        // Keychain-backed provider and Harn's cross-process credential helpers
        // have their own live round-trip tests at their respective boundaries.
        let provider = InMemorySecretProvider()

        let sourceID = HarnSecretID(namespace: "", name: "source-\(UUID().uuidString)")
        let targetID = HarnSecretID(namespace: "", name: "target-\(UUID().uuidString)")
        let sourceRef = "keychain://\(sourceID.name)"
        let targetRef = "keychain://\(targetID.name)"
        let expected = "pipeline-secret-\(UUID().uuidString)"

        try await provider.setString(sourceID, value: expected)

        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-secret-\(UUID().uuidString)", isDirectory: true)
        let pipelineDirectory = projectRoot.appendingPathComponent(".burin/pipelines", isDirectory: true)
        let pipelineURL = pipelineDirectory.appendingPathComponent("keychain-smoke.harn")

        try FileManager.default.createDirectory(at: pipelineDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }
        try SubprocessIntegrationTestSupport.writeTrustedHostDispatchManifest(at: projectRoot)
        let hostRuntime = try SubprocessIntegrationTestSupport.hostRuntimeModuleLiteral(
            projectRoot: projectRoot.path
        )

        // ACP entries keep ordinary source authority. Exercise the privileged
        // wire through a fixture-owned adapter, as bundled host modules do.
        let secretAdapter = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent("Fixtures/SecretProvider/secret-adapter.harn"),
            encoding: .utf8
        )
        try secretAdapter.write(
            to: pipelineDirectory.appendingPathComponent("secret-fixture.harn"),
            atomically: true,
            encoding: .utf8
        )

        let source = """
        import { host_pipeline_input, host_set_result } from \(hostRuntime)
        import { secret_get, secret_set, secret_delete } from "./secret-fixture"

        pipeline keychain_smoke(harness: Harness) {
          const input = host_pipeline_input(harness.env)
          const source_ref = to_string(input?.source_ref ?? "")
          const target_ref = to_string(input?.target_ref ?? "")
          const source_value = secret_get(source_ref)
          const _ = secret_set(target_ref, source_value)
          const roundtrip = secret_get(target_ref)
          const _ = secret_delete(target_ref)

          if source_value == input?.expected && roundtrip == input?.expected {
            host_set_result(harness, "ok")
            return
          }

          host_set_result(harness, "mismatch")
        }
        """
        try source.write(to: pipelineURL, atomically: true, encoding: .utf8)

        let runner = LightweightPipelineRunner(
            projectRoot: projectRoot.path,
            secretProvider: provider,
            workspaceTrust: .trusted
        )
        let result = try await runner.run(
            pipeline: "keychain-smoke",
            input: .dict([
                "source_ref": .string(sourceRef),
                "target_ref": .string(targetRef),
                "expected": .string(expected)
            ]),
            timeout: 10
        )

        XCTAssertEqual(result, "ok")
        let sourceAfterRun = try await provider.getString(sourceID)
        XCTAssertEqual(sourceAfterRun, expected)
        do {
            _ = try await provider.get(targetID)
            XCTFail("The pipeline must delete its copied secret from the injected provider")
        } catch let error as HarnSecretError {
            XCTAssertEqual(error, .notFound(provider: provider.providerName, id: targetID))
        }
    }
}

private func assertSecretProviderRoundTrip(_ provider: any SecretProvider) async throws {
    let id = HarnSecretID(namespace: "", name: "roundtrip-\(UUID().uuidString)")

    try await provider.setString(id, value: "roundtrip-secret")
    let roundTrip = try await provider.getString(id)
    XCTAssertEqual(roundTrip, "roundtrip-secret")

    try await provider.delete(id)

    do {
        _ = try await provider.get(id)
        XCTFail("Expected missing secret error after delete")
    } catch let error as HarnSecretError {
        XCTAssertEqual(
            error,
            .notFound(provider: provider.providerName, id: id)
        )
    }
}
