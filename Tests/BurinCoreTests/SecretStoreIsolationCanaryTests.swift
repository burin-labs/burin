import XCTest
@testable import BurinCore

/// Canaries for the "a test run must not leave durable residue on this
/// machine" contract.
///
/// These assert on the *seam that decides*, not on any individual test's
/// discipline. A test that forgets to inject a temp path is a bug in that
/// test; a resolver that reaches for the login Keychain when it was told not
/// to is a bug that silently affects every test at once, which is the class
/// that once leaked keychain items.
final class SecretStoreIsolationCanaryTests: XCTestCase {

    // MARK: - Resolver precedence

    func testSkipEnvironmentSelectsDisabledStore() {
        let resolved = HarnSecretStoreResolver.resolve(
            environment: [SystemCredentialAccessPolicy.skipEnvironmentKey: "1"]
        )
        XCTAssertEqual(
            resolved.providerName,
            "disabled",
            "BURIN_SKIP_KEYCHAIN must switch off secret storage entirely"
        )
    }

    func testSkipEnvironmentWinsOverConfiguredPath() {
        let resolved = HarnSecretStoreResolver.resolve(
            environment: [
                SystemCredentialAccessPolicy.skipEnvironmentKey: "1",
                HarnSecretStoreResolver.storePathEnvironmentKey: "/tmp/should-not-be-used.json"
            ]
        )
        XCTAssertEqual(resolved.providerName, "disabled")
    }

    func testConfiguredPathSelectsFileStore() {
        let resolved = HarnSecretStoreResolver.resolve(
            environment: [
                HarnSecretStoreResolver.storePathEnvironmentKey: "/tmp/burin-secrets.json"
            ],
            allowsTestOnlyOverrides: true
        )
        XCTAssertEqual(
            resolved.providerName,
            FileSecretStore.fileProviderName,
            "an explicit store path must keep secrets out of the login Keychain"
        )
    }

    func testBlankConfiguredPathFallsBackRatherThanWritingToEmptyPath() {
        let resolved = HarnSecretStoreResolver.resolve(
            environment: [HarnSecretStoreResolver.storePathEnvironmentKey: "   "],
            allowsTestOnlyOverrides: true,
            systemStoreReachable: true
        )
        XCTAssertEqual(resolved.providerName, HarnSecretProvider.keychainProviderName)
    }

    func testDefaultEnvironmentSelectsKeychainBackend() {
        // The keychain backend still refuses to act inside a test process; this
        // asserts only which backend the resolver picks. Reachability is
        // injected because the answer is a property of the host otherwise, and
        // this assertion is about precedence, not about this machine.
        let resolved = HarnSecretStoreResolver.resolve(
            environment: [:],
            systemStoreReachable: true
        )
        XCTAssertEqual(resolved.providerName, HarnSecretProvider.keychainProviderName)
    }

    func testCredentialServiceHonoursTheSameStorePathVariableAsTheRustHost() {
        XCTAssertEqual(
            CredentialService.configuredStorePath(
                environment: [CredentialService.storePathEnvKey: "/tmp/creds.json"],
                allowsTestOnlyOverrides: true
            ),
            "/tmp/creds.json"
        )
        XCTAssertNil(
            CredentialService.configuredStorePath(
                environment: [:],
                allowsTestOnlyOverrides: true
            )
        )
        XCTAssertNil(
            CredentialService.configuredStorePath(
                environment: [CredentialService.storePathEnvKey: "  "],
                allowsTestOnlyOverrides: true
            )
        )
    }

    // MARK: - the store-path overrides are test-only

    // These assert the *release* direction. Every assertion below that names a
    // release build passes `isDebugBuild: false` / `allowsTestOnlyOverrides:
    // false` explicitly, because `swift test` builds DEBUG: a test that only
    // observed the ambient gate would report "allowed" forever and prove
    // nothing about a shipped build.

    func testReleaseBuildUnlocksTestOnlyOverridesOnlyOnExplicitBurinTesting() {
        XCTAssertFalse(
            TestOnlyOverridePolicy.isAllowed(isDebugBuild: false, burinTesting: nil),
            "a release build with no opt-in must not honor a test-only override"
        )
        XCTAssertTrue(
            TestOnlyOverridePolicy.isAllowed(isDebugBuild: false, burinTesting: "1"),
            "BURIN_TESTING=1 is the deliberate release-build escape hatch"
        )
        // The exact-match rule is the point: a variable that merely exists,
        // or carries a truthy-looking spelling, must not unlock anything.
        for spelling in ["", "0", "true", "yes", "on", "test", "TRUE", " 1"] {
            XCTAssertFalse(
                TestOnlyOverridePolicy.isAllowed(isDebugBuild: false, burinTesting: spelling),
                "BURIN_TESTING=\(spelling) must not unlock a release build"
            )
        }
        XCTAssertTrue(TestOnlyOverridePolicy.isAllowed(isDebugBuild: true, burinTesting: nil))
    }

    /// The decoy for `BURIN_HARN_SECRET_STORE_PATH`, the one override in the
    /// test-only override audit that had no gate at all. Ambient non-Burin test
    /// sentinels are present and the store path names a file that must never be
    /// opened; a release build must still choose the Keychain backend.
    func testReleaseBuildIgnoresTheHarnSecretStorePathOverride() {
        let decoy = "/tmp/burin-6476-decoy-harn-secrets.json"
        let hostile = [
            HarnSecretStoreResolver.storePathEnvironmentKey: decoy,
            "NODE_ENV": "test",
            "VITEST": "true",
            "CI": "1",
            "TEST": "1"
        ]

        let released = HarnSecretStoreResolver.resolve(
            environment: hostile,
            allowsTestOnlyOverrides: false,
            systemStoreReachable: true
        )
        XCTAssertEqual(
            released.providerName,
            HarnSecretProvider.keychainProviderName,
            "a release build must not let an environment variable choose the file "
                + "every Harn secret is written to"
        )

        // The other direction, so the gate is a targeted denial rather than a
        // blanket one: a hermetic run still gets its fixture store.
        let hermetic = HarnSecretStoreResolver.resolve(
            environment: hostile,
            allowsTestOnlyOverrides: true,
            systemStoreReachable: true
        )
        XCTAssertEqual(hermetic.providerName, FileSecretStore.fileProviderName)

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: decoy),
            "the decoy path must never be opened or created"
        )
    }

    /// `BURIN_SKIP_KEYCHAIN` keeps its precedence over the store path in both
    /// directions. This PR may only make the override harder to reach.
    func testSkipKeychainStillWinsOverTheStorePathInAReleaseBuild() {
        for allowed in [true, false] {
            let resolved = HarnSecretStoreResolver.resolve(
                environment: [
                    SystemCredentialAccessPolicy.skipEnvironmentKey: "1",
                    HarnSecretStoreResolver.storePathEnvironmentKey: "/tmp/should-not-be-used.json"
                ],
                allowsTestOnlyOverrides: allowed
            )
            XCTAssertEqual(resolved.providerName, "disabled")
        }
    }

    /// The decoy for `BURIN_CREDENTIAL_STORE_PATH`, which also had no gate.
    func testReleaseBuildIgnoresTheCredentialStorePathOverride() {
        let decoy = "/tmp/burin-6476-decoy-credentials.json"
        let hostile = [
            CredentialService.storePathEnvKey: decoy,
            "NODE_ENV": "test",
            "VITEST": "true",
            "CI": "1",
            "TEST": "1"
        ]

        XCTAssertNil(
            CredentialService.configuredStorePath(
                environment: hostile,
                allowsTestOnlyOverrides: false
            ),
            "a release build must not let an environment variable choose where "
                + "every provider credential is read from and written to"
        )
        XCTAssertEqual(
            CredentialService.configuredStorePath(
                environment: hostile,
                allowsTestOnlyOverrides: true
            ),
            decoy,
            "hermetic runs must still get their fixture store"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: decoy))
    }

    /// The decoy for `BURIN_HOOKS_USER_SETTINGS_PATH`. This override was already
    /// gated; the assertion pins that the gate survives being moved to the
    /// shared owner, because a hooks `settings.json` runs shell commands on
    /// session start.
    func testReleaseBuildIgnoresTheHooksUserSettingsPathOverride() {
        let decoy = "/tmp/burin-6476-decoy-settings.json"
        let hostile = [
            HooksEngine.hooksUserSettingsPathEnvironmentKey: decoy,
            "NODE_ENV": "test",
            "VITEST": "true",
            "CI": "1",
            "TEST": "1"
        ]

        let released = HooksEngine.userSettingsPath(
            environment: hostile,
            allowsTestOnlyOverrides: false
        )
        XCTAssertNotEqual(released, decoy)
        XCTAssertEqual(released, BurinPlatformPaths.burinFile("settings.json"))
        XCTAssertEqual(
            HooksEngine.userSettingsPath(environment: hostile, allowsTestOnlyOverrides: true),
            decoy
        )
    }

    /// The decoy for `BURIN_PERMISSION_POLICY_USER_PATH`, the override
    /// the audit fixed. Asserted here so all of them are pinned by one
    /// rule with one owner rather than four inline copies.
    func testReleaseBuildIgnoresThePermissionPolicyUserPathOverride() {
        let decoy = "/tmp/burin-6476-decoy-permission-policy.json"
        let hostile = [
            "BURIN_PERMISSION_POLICY_USER_PATH": decoy,
            "NODE_ENV": "test",
            "VITEST": "true"
        ]

        XCTAssertEqual(
            PermissionPolicyStore.userPolicyPath(
                environment: hostile,
                allowsTestOnlyOverrides: false
            ),
            BurinPlatformPaths.burinFile("permission-policy.json")
        )
        XCTAssertEqual(
            PermissionPolicyStore.userPolicyPath(
                environment: hostile,
                allowsTestOnlyOverrides: true
            ),
            decoy
        )
    }

    // MARK: - File-backed store behaviour

    func testFileStoreRoundTripsWithoutTouchingTheKeychain() async throws {
        let directory = try makeTemporaryDirectory()
        let store = FileSecretStore(fileURL: directory.appendingPathComponent("secrets.json"))
        let id = HarnSecretID(namespace: "github", name: "installation-1")

        try await store.setString(id, value: "value-one")
        let read = try await store.getString(id)
        XCTAssertEqual(read, "value-one")

        try await store.delete(id)
        do {
            _ = try await store.get(id)
            XCTFail("deleted secret should not be readable")
        } catch let error as HarnSecretError {
            XCTAssertEqual(error, .notFound(provider: "file", id: id))
        }
    }

    func testFileStoreSeparatesNamespacesAndListsByPrefix() async throws {
        let directory = try makeTemporaryDirectory()
        let store = FileSecretStore(fileURL: directory.appendingPathComponent("secrets.json"))

        try await store.setString(
            HarnSecretID(namespace: "github", name: "installation-1"), value: "a"
        )
        try await store.setString(
            HarnSecretID(namespace: "github", name: "installation-2"), value: "b"
        )
        try await store.setString(
            HarnSecretID(namespace: "other", name: "installation-3"), value: "c"
        )

        let listed = try await store.list(
            prefix: HarnSecretID(namespace: "github", name: "installation-")
        )
        XCTAssertEqual(listed.map(\.id.name), ["installation-1", "installation-2"])
    }

    /// A namespace containing the key separator must not be able to
    /// impersonate another namespace's entry.
    func testFileStoreKeepsSlashBearingNamespacesDistinct() async throws {
        let directory = try makeTemporaryDirectory()
        let store = FileSecretStore(fileURL: directory.appendingPathComponent("secrets.json"))

        let nested = HarnSecretID(namespace: "a/b", name: "token")
        let spoofed = HarnSecretID(namespace: "a", name: "b/token")
        try await store.setString(nested, value: "nested")
        try await store.setString(spoofed, value: "spoofed")

        let nestedValue = try await store.getString(nested)
        let spoofedValue = try await store.getString(spoofed)
        XCTAssertEqual(nestedValue, "nested")
        XCTAssertEqual(spoofedValue, "spoofed")
    }

    func testFileStoreWritesOwnerOnlyPermissions() async throws {
        let directory = try makeTemporaryDirectory()
        let fileURL = directory.appendingPathComponent("secrets.json")
        let store = FileSecretStore(fileURL: fileURL)
        try await store.setString(HarnSecretID(namespace: "", name: "token"), value: "value")

        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(permissions, 0o600, "a secret file must not be group or world readable")
    }

    func testFileStoreWritesOnlyWhereItWasTold() async throws {
        let directory = try makeTemporaryDirectory()
        let fileURL = directory.appendingPathComponent("nested/secrets.json")
        let store = FileSecretStore(fileURL: fileURL)
        try await store.setString(HarnSecretID(namespace: "", name: "token"), value: "value")

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertTrue(
            fileURL.path.hasPrefix(NSTemporaryDirectory())
                || fileURL.path.hasPrefix("/private\(NSTemporaryDirectory())"),
            "the canary's own fixture must live under the temporary directory"
        )
    }

    func testDisabledStoreReportsUnsupportedRatherThanEmpty() async throws {
        let store = DisabledSecretProvider()
        let id = HarnSecretID(namespace: "", name: "token")
        do {
            _ = try await store.get(id)
            XCTFail("a disabled store must not answer reads")
        } catch let error as HarnSecretError {
            XCTAssertEqual(error, .unsupported(provider: "disabled", operation: "get"))
        }
    }

    // MARK: - Shared identity encoding

    // The Keychain backend and the file backend derive storage identity from
    // the same rules. Those rules are exercised here directly because the
    // default test lane never reaches the Keychain backend, so nothing else
    // would notice if the two backends drifted apart.

    func testAccountNameCarriesAnExplicitVersion() {
        XCTAssertEqual(
            HarnSecretKey.accountName(for: HarnSecretID(namespace: "ns", name: "token")),
            "token"
        )
        XCTAssertEqual(
            HarnSecretKey.accountName(
                for: HarnSecretID(namespace: "ns", name: "token", version: .exact(7))
            ),
            "token#v7"
        )
    }

    func testAccountNameRoundTripsThroughDecode() {
        for id in [
            HarnSecretID(namespace: "ns", name: "token"),
            HarnSecretID(namespace: "ns", name: "token", version: .exact(42)),
            HarnSecretID(namespace: "ns", name: "path/with spaces & symbols")
        ] {
            let decoded = HarnSecretKey.decodeAccountName(HarnSecretKey.accountName(for: id))
            XCTAssertEqual(decoded?.name, id.name, "name should survive encoding")
            XCTAssertEqual(decoded?.version, id.version, "version should survive encoding")
        }
    }

    func testSplitVersionOnlyTreatsNumericSuffixesAsVersions() {
        XCTAssertEqual(HarnSecretKey.splitVersion("token").1, .latest)
        XCTAssertEqual(HarnSecretKey.splitVersion("token#vbeta").1, .latest)
        XCTAssertEqual(HarnSecretKey.splitVersion("token#v3").1, .exact(3))
        // The marker is matched from the end, so an earlier "#v" is part of
        // the name rather than a second version.
        XCTAssertEqual(HarnSecretKey.splitVersion("a#v1#v2").0, "a#v1")
        XCTAssertEqual(HarnSecretKey.splitVersion("a#v1#v2").1, .exact(2))
    }

    func testStorageKeyRoundTripsIncludingSlashBearingComponents() {
        for id in [
            HarnSecretID(namespace: "", name: "token"),
            HarnSecretID(namespace: "github", name: "installation-1"),
            HarnSecretID(namespace: "a/b", name: "token"),
            HarnSecretID(namespace: "a", name: "b/token"),
            HarnSecretID(namespace: "a/b", name: "c/d", version: .exact(9))
        ] {
            let decoded = HarnSecretKey.decodeStorageKey(HarnSecretKey.storageKey(for: id))
            XCTAssertEqual(decoded, id, "storage key should round-trip \(id)")
        }
    }

    func testKeychainReferenceParsingStillResolvesVersions() throws {
        let plain = try HarnSecretProvider.parseReference("keychain://token")
        XCTAssertEqual(plain.name, "token")
        XCTAssertEqual(plain.version, .latest)

        let versioned = try HarnSecretProvider.parseReference(
            "keychain://github/installation%23v4"
        )
        XCTAssertEqual(versioned.namespace, "github")
        XCTAssertEqual(versioned.name, "installation")
        XCTAssertEqual(versioned.version, .exact(4))
    }

    /// A bare "#v4" is a URL fragment, so `URLComponents`
    /// used to drop it and the reference resolved to `.latest` — a silently
    /// different secret than the caller pinned. The version is now split off
    /// the raw string before URL parsing, so the bare spelling and the
    /// percent-encoded one name the same secret.
    func testBareFragmentVersionMarkerResolvesToTheRequestedVersion() throws {
        let reference = try HarnSecretProvider.parseReference("keychain://token#v4")
        XCTAssertEqual(reference.namespace, "")
        XCTAssertEqual(reference.name, "token")
        XCTAssertEqual(reference.version, .exact(4))

        let namespaced = try HarnSecretProvider.parseReference(
            "keychain://github/installation#v4"
        )
        XCTAssertEqual(namespaced.namespace, "github")
        XCTAssertEqual(namespaced.name, "installation")
        XCTAssertEqual(namespaced.version, .exact(4))
        XCTAssertEqual(
            namespaced,
            try HarnSecretProvider.parseReference("keychain://github/installation%23v4"),
            "both spellings of one pin must name the same secret"
        )
    }

    /// Reference syntax this parser does not model is refused, not discarded:
    /// resolving a different secret than the reference asked for, with no
    /// error, is the failure shape this check guards against.
    func testUnmodelledReferenceSyntaxIsRejectedRatherThanIgnored() {
        for reference in [
            "keychain://token#vbeta",                  // fragment is not a version
            "keychain://token#",                       // empty fragment
            "keychain://token#v1#v2",                  // ambiguous double marker
            "keychain://github/installation%23v2#v4",  // two pins that disagree
            "keychain://token?version=4",              // query
            "keychain://user@token"                    // userinfo
        ] {
            XCTAssertThrowsError(
                try HarnSecretProvider.parseReference(reference),
                "\(reference) should be refused rather than silently reinterpreted"
            ) { error in
                XCTAssertEqual(error as? HarnSecretError, .invalidReference(reference))
            }
        }
    }

    // MARK: - Helpers

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-secret-canary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }
}
