import XCTest
@testable import BurinCore

/// Locks down the BURIN_SKIP_KEYCHAIN env-var opt-out so we never
/// regress: when the var is set, the macOS Keychain backend (which
/// triggers an ACL popup whenever the calling binary's code signature
/// has changed) is replaced with an in-memory no-op store.
final class CredentialServiceTests: XCTestCase {

    func testKeychainDisabledByEnvironmentVariable() {
        for affirmative in ["1", "true", "TRUE", "yes", "YES", "on", "On"] {
            XCTAssertTrue(
                CredentialService.isKeychainDisabled(
                    environment: [CredentialService.skipKeychainEnvKey: affirmative],
                    processName: "burin"
                ),
                "Expected isKeychainDisabled() for value '\(affirmative)'"
            )
        }

        for negative in ["0", "false", "no", "off", ""] {
            XCTAssertFalse(
                CredentialService.isKeychainDisabled(
                    environment: [CredentialService.skipKeychainEnvKey: negative],
                    processName: "burin"
                ),
                "Expected !isKeychainDisabled() for value '\(negative)'"
            )
        }

        XCTAssertFalse(CredentialService.isKeychainDisabled(environment: [:], processName: "burin"))
    }

    func testXCTestDisablesSystemCredentialAccessUnlessExplicitlyOptedIn() {
        XCTAssertTrue(CredentialService.isKeychainDisabled(environment: [:], processName: "xctest"))
        XCTAssertTrue(CredentialService.isKeychainDisabled(
            environment: ["XCTestBundlePath": "/tmp/BurinTests.xctest"],
            processName: "BurinTests"
        ))
        XCTAssertFalse(CredentialService.isKeychainDisabled(
            environment: [SystemCredentialAccessPolicy.testOptInEnvironmentKey: "1"],
            processName: "xctest"
        ))
        XCTAssertTrue(CredentialService.isKeychainDisabled(
            environment: [
                SystemCredentialAccessPolicy.testOptInEnvironmentKey: "1",
                SystemCredentialAccessPolicy.skipEnvironmentKey: "1"
            ],
            processName: "xctest"
        ))
    }

    func testLoadedXCTestRuntimeDoesNotDependOnRunnerMetadata() {
        XCTAssertTrue(SystemCredentialAccessPolicy.isDisabled(
            environment: [:], processName: "burin", testRuntimeLoaded: true
        ))
        XCTAssertFalse(SystemCredentialAccessPolicy.isDisabled(
            environment: [:], processName: "burin", testRuntimeLoaded: false
        ))
        XCTAssertFalse(SystemCredentialAccessPolicy.isDisabled(
            environment: [SystemCredentialAccessPolicy.testOptInEnvironmentKey: "1"],
            processName: "burin", testRuntimeLoaded: true
        ))
        XCTAssertTrue(SystemCredentialAccessPolicy.isDisabled(
            environment: [
                SystemCredentialAccessPolicy.testOptInEnvironmentKey: "1",
                SystemCredentialAccessPolicy.skipEnvironmentKey: "1"
            ],
            processName: "burin", testRuntimeLoaded: true
        ))
    }

    func testNoopBackendUsedWhenKeychainDisabled() {
        let originalValue = ProcessInfo.processInfo.environment[CredentialService.skipKeychainEnvKey]
        defer { setSkipKeychain(originalValue) }

        setSkipKeychain("1")
        // Construct a fresh instance so init() sees the env var. The
        // shared singleton may have been built before the var was set.
        let service = CredentialService()

        service.set("anthropic", value: "secret-1234")
        XCTAssertNil(
            service.get("anthropic"),
            "Disabled keychain must report nothing stored even after a write"
        )
        XCTAssertEqual(
            service.listAccounts(),
            [],
            "Disabled keychain must report no accounts"
        )

        let resolved = service.effectiveValue(
            envKey: "TEST_ENV_KEY_THAT_DOES_NOT_EXIST",
            keychainAccount: "anthropic"
        )
        XCTAssertNil(
            resolved,
            "effectiveValue() must not surface keychain values when the store is disabled"
        )
    }

    func testEffectiveValueProcessEnvWinsOverFallback() {
        let envKey = "BURIN_CREDENTIAL_SERVICE_TEST_KEY"
        let originalEnv = ProcessInfo.processInfo.environment[envKey]
        let originalSkip = ProcessInfo.processInfo.environment[CredentialService.skipKeychainEnvKey]
        defer {
            setEnv(envKey, value: originalEnv)
            setSkipKeychain(originalSkip)
        }

        // Force the no-op backend so we never touch real keychain in this
        // test. The precedence chain we want to verify is purely:
        // process env > .env fallback > stored value.
        setSkipKeychain("1")
        setEnv(envKey, value: "from-process-env")

        let service = CredentialService()
        let resolved = service.effectiveValue(
            envKey: envKey,
            keychainAccount: "ignored",
            fallback: [envKey: "from-dotenv-fallback"]
        )
        XCTAssertEqual(resolved, "from-process-env")
    }

    func testEffectiveValueFallbackUsedWhenProcessEnvMissing() {
        let envKey = "BURIN_CREDENTIAL_SERVICE_TEST_KEY_FALLBACK"
        let originalEnv = ProcessInfo.processInfo.environment[envKey]
        let originalSkip = ProcessInfo.processInfo.environment[CredentialService.skipKeychainEnvKey]
        defer {
            setEnv(envKey, value: originalEnv)
            setSkipKeychain(originalSkip)
        }

        setSkipKeychain("1")
        setEnv(envKey, value: nil)

        let service = CredentialService()
        let resolved = service.effectiveValue(
            envKey: envKey,
            keychainAccount: "ignored",
            fallback: [envKey: "from-dotenv-fallback"]
        )
        XCTAssertEqual(resolved, "from-dotenv-fallback")
    }

    private func setSkipKeychain(_ value: String?) {
        setEnv(CredentialService.skipKeychainEnvKey, value: value)
    }

    private func setEnv(_ name: String, value: String?) {
        if let value {
            setenv(name, value, 1)
        } else {
            unsetenv(name)
        }
    }
}
