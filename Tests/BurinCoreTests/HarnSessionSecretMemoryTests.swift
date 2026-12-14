import XCTest
@testable import BurinCore

final class HarnSessionSecretMemoryTests: XCTestCase {
    func testDefaultKeyringRuntimeReceivesHostCredentialWithoutAHelperOwnedEntry() {
        let namespace = "burin.test_default_grant_\(UUID().uuidString.prefix(8).lowercased())"
        let broker = HarnProviderCredentialBroker(
            referenceNamespace: namespace,
            environment: ["HARN_SECRET_PROVIDERS": "env"]
        )
        let projection = broker.project(["OPENAI_API_KEY": "synthetic-default-grant"])
        defer { _ = broker.delete(references: Array(projection.granted.values)) }
        XCTAssertEqual(projection.granted.count, 1)
        let payload = HarnSessionSecretMemory.shared.payloadEnvironment(forReferencesIn: projection.granted)
        let child = HarnSessionSecretMemory.runtimeHandoff(
            payload: payload, requestedChain: "", runtimeChain: "keyring"
        )
        let payloadKey = HarnProviderCredentialBroker.secretEnvironmentKey(
            for: "\(namespace)/openai_api_key"
        )
        XCTAssertEqual(child["HARN_SECRET_PROVIDERS"], "env,keyring")
        XCTAssertEqual(child[payloadKey], "synthetic-default-grant")
        XCTAssertNil(child["OPENAI_API_KEY"])
    }

    func testMemoryHandoffPreservesExplicitStoresAndRequiresAnActualGrant() {
        let payload = ["HARN_SECRET_BURIN_TEST_KEY": "synthetic-only"]
        for chain in ["keyring", "file"] {
            XCTAssertTrue(HarnSessionSecretMemory.runtimeHandoff(
                payload: payload, requestedChain: chain, runtimeChain: chain
            ).isEmpty)
        }
        XCTAssertTrue(HarnSessionSecretMemory.runtimeHandoff(
            payload: [:], requestedChain: "", runtimeChain: "keyring"
        ).isEmpty)
    }

    /// bc#9356. The person chose `HARN_SECRET_PROVIDERS=env`, and the fleet
    /// depends on it. The grant must succeed without a helper or a system
    /// store, and the Harn child must be able to resolve the reference it gets.
    /// Falsifier: route `env` to the helper path and the grant fails with the
    /// helper refusal; drop the payload from the child environment and the
    /// reference has nothing to resolve through.
    func testAnExplicitEnvChainGrantsIntoSessionMemoryAndReachesTheChild() {
        let environment = [
            "HARN_SECRET_PROVIDERS": "env",
            "BURIN_SKIP_KEYCHAIN": "1"
        ]
        let namespace = "burin.test_env_grant_\(UUID().uuidString.prefix(8).lowercased())"
        let broker = HarnProviderCredentialBroker(
            referenceNamespace: namespace,
            environment: environment
        )
        let projection = broker.project(["OPENAI_API_KEY": "synthetic-env-grant"])
        XCTAssertTrue(projection.omitted.isEmpty, "\(projection.omitted)")
        let reference = try? XCTUnwrap(projection.granted["OPENAI_API_KEY"])
        XCTAssertEqual(reference, "harn-secret://\(namespace)/openai_api_key")

        let child = HarnVMBridge.harnProcessEnvironment(
            extra: projection.granted,
            baseEnvironment: environment
        )
        XCTAssertEqual(child["OPENAI_API_KEY"], reference)
        XCTAssertEqual(child["HARN_SECRET_PROVIDERS"], "env")
        let payloadKey = HarnProviderCredentialBroker.secretEnvironmentKey(
            for: "\(namespace)/openai_api_key"
        )
        XCTAssertEqual(child[payloadKey], "synthetic-env-grant")

        XCTAssertTrue(broker.delete(references: [reference ?? ""]))
        let revoked = HarnVMBridge.harnProcessEnvironment(
            extra: projection.granted,
            baseEnvironment: environment
        )
        XCTAssertNil(revoked[payloadKey], "a revoked grant must not reach a later child")
    }

    /// Without an `env` chain nothing is held in session memory, so a child
    /// environment never carries a payload variable.
    func testADurableChainNeverPutsAPayloadInTheChildEnvironment() {
        let reference = ["OPENAI_API_KEY": "harn-secret://burin.provider_auth/openai_api_key"]
        let child = HarnVMBridge.harnProcessEnvironment(
            extra: reference,
            baseEnvironment: ["HARN_SECRET_PROVIDERS": "keyring"]
        )
        XCTAssertFalse(child.keys.contains { $0.hasPrefix("HARN_SECRET_BURIN_") })
    }

    /// A reference granted under `env` can later ride into a child whose chain
    /// is a durable store. That child resolves through its store, so it must
    /// not get the raw value. Falsifier: project payloads without checking the
    /// child's chain and the payload variable appears.
    func testAnEnvGrantDoesNotReachAChildOnAnotherChain() {
        let environment = ["HARN_SECRET_PROVIDERS": "env", "BURIN_SKIP_KEYCHAIN": "1"]
        let namespace = "burin.test_env_scope_\(UUID().uuidString.prefix(8).lowercased())"
        let broker = HarnProviderCredentialBroker(
            referenceNamespace: namespace,
            environment: environment
        )
        let projection = broker.project(["OPENAI_API_KEY": "synthetic-env-scope"])
        defer { _ = broker.delete(references: Array(projection.granted.values)) }
        let payloadKey = HarnProviderCredentialBroker.secretEnvironmentKey(
            for: "\(namespace)/openai_api_key"
        )
        for chain in ["keyring", "file"] {
            let child = HarnVMBridge.harnProcessEnvironment(
                extra: projection.granted,
                baseEnvironment: ["HARN_SECRET_PROVIDERS": chain]
            )
            XCTAssertNil(child[payloadKey], "a \(chain) child must not get the raw value")
        }
    }
}
