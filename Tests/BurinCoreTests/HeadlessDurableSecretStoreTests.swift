//
//  HeadlessDurableSecretStoreTests.swift
//  BurinCoreTests
//
//  A host with no reachable system secret store still has a durable one, and
//  it is Burin's (bc#8489).
//

import AcceptanceSupport
import XCTest
@testable import BurinCore

final class HeadlessDurableSecretStoreTests: XCTestCase {

    // MARK: - The backend is chosen by reachability, not by platform

    func testAnUnreachableSystemStoreSelectsTheOwnedFileStore() {
        let resolved = HarnSecretStoreResolver.resolve(
            environment: [:],
            systemStoreReachable: false
        )
        XCTAssertEqual(resolved.providerName, FileSecretStore.fileProviderName)
    }

    func testAReachableSystemStoreKeepsTheSystemBackend() {
        let resolved = HarnSecretStoreResolver.resolve(
            environment: [:],
            systemStoreReachable: true
        )
        XCTAssertNotEqual(
            resolved.providerName,
            FileSecretStore.fileProviderName,
            "the helper path stays the default wherever a system store answers"
        )
    }

    /// Missing-item reads and idempotent deletes can succeed on a locked store.
    /// Selection requires a successful write and readback of our own probe.
    func testAMissingProbeDoesNotProveWritableStorage() {
        XCTAssertFalse(
            HarnSecretStoreResolver.isSystemStoreReachable {
                throw HarnSecretError.notFound(
                    provider: "keychain",
                    id: HarnSecretID(namespace: "n", name: "probe")
                )
            }
        )
    }

    func testAStoreThatCannotAnswerIsNotReachable() {
        XCTAssertFalse(
            HarnSecretStoreResolver.isSystemStoreReachable {
                throw HarnSecretError.backend(
                    provider: "keychain",
                    message: "Couldn't access platform storage: SS error: prompt dismissed"
                )
            }
        )
    }

    func testACompleteProbeProvesWritableStorage() {
        XCTAssertTrue(HarnSecretStoreResolver.isSystemStoreReachable {})
    }

    func testNativeReadinessProbeWritesReadsAndRemovesItsSyntheticEntry() async throws {
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let url = try makeStoreFile(mode: 0o600)
        let id = HarnSecretID(namespace: "__burin_store_probe__", name: UUID().uuidString)
        let account = "\(id.namespace)/\(id.name)"
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.readinessProgram,
            input: [account: "synthetic-readiness-probe"],
            backend: .file(path: url.path), inheritedEnvironment: [:]
        )
        XCTAssertEqual(result, .succeeded)
        do {
            _ = try await FileSecretStore(fileURL: url).get(id)
            XCTFail("The readiness probe must remove its synthetic entry")
        } catch let error as HarnSecretError {
            guard case .notFound = error else { throw error }
        }
    }

    // MARK: - An exposed store is refused (the negative control)

    func testAWorldReadableStoreIsRefusedAndNamesTheCause() throws {
        let url = try makeStoreFile(mode: 0o644)
        XCTAssertThrowsError(try FileSecretStore.ensureExclusivelyOwned(url.path)) { error in
            let text = "\(error)"
            XCTAssertTrue(
                text.contains("readable beyond its owner"),
                "the refusal must name the exposure, not a generic backend fault: \(text)"
            )
            XCTAssertTrue(
                text.contains("chmod 600"),
                "a refusal a reader cannot act on is half a diagnostic: \(text)"
            )
        }
    }

    func testAnOwnerOnlyStoreIsAccepted() throws {
        let url = try makeStoreFile(mode: 0o600)
        XCTAssertNoThrow(try FileSecretStore.ensureExclusivelyOwned(url.path))
    }

    /// Positive control for the guard itself: an absent file is not an
    /// exposure, or a first run could never write its first secret.
    func testAnAbsentStoreIsNotTreatedAsExposed() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bc8489-absent-\(UUID().uuidString).json")
        XCTAssertNoThrow(try FileSecretStore.ensureExclusivelyOwned(url.path))
    }

    func testAnEmptyExistingStoreIsNotOverwrittenAsIfItWereAbsent() async throws {
        let url = try makeStoreFile(mode: 0o600)
        try Data().write(to: url)
        let store = FileSecretStore(fileURL: url)
        do {
            try await store.set(HarnSecretID(namespace: "fixture", name: "token"), value: Data("synthetic".utf8))
            XCTFail("an existing empty store must be reported as malformed")
        } catch let error as HarnSecretError {
            XCTAssertTrue("\(error)".contains("not valid JSON"))
        }
        XCTAssertEqual(try Data(contentsOf: url), Data())
    }

    func testASymbolicLinkCannotStandInForAnOwnedStore() throws {
        let url = try makeStoreFile(mode: 0o600)
        let link = url.deletingLastPathComponent().appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertThrowsError(try FileSecretStore.ensureExclusivelyOwned(link.path))
    }

    func testRuntimeAndHelperUseTheOwnedPathRatherThanAmbientHarnPath() {
        let environment = [
            "HARN_SECRET_PROVIDERS": "file",
            HarnSecretStoreResolver.storePathEnvironmentKey: "/test-owned/secrets.json",
            "HARN_SECRET_FILE_PATH": "/ambient/untrusted.json"
        ]
        let selected = HarnSecretStoreResolver.runtimeEnvironment(
            environment: environment, allowsTestOnlyOverrides: true, systemStoreReachable: true
        )
        XCTAssertEqual(selected["HARN_SECRET_PROVIDERS"], "file")
        XCTAssertEqual(selected["HARN_SECRET_FILE_PATH"], "/test-owned/secrets.json")
        let production = HarnSecretStoreResolver.runtimeEnvironment(
            environment: environment, allowsTestOnlyOverrides: false, systemStoreReachable: false
        )
        XCTAssertEqual(production["HARN_SECRET_FILE_PATH"], HarnSecretStoreResolver.userFallbackStorePath())
    }

    func testFileHelperCannotBypassAnEnvironmentOnlyChainRefusal() {
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: "/must-not-launch", program: "", input: [String: String](),
            backend: .file(path: "/must-not-create/secrets.json"),
            inheritedEnvironment: ["HARN_SECRET_PROVIDERS": "env"]
        )
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.reason?.contains("separate helper processes") == true)
    }

    func testRuntimePreservesExplicitChainsForCanonicalValidation() {
        for chain in ["env", "file,keyring", "future-provider", "FILE"] {
            for permitsOverride in [false, true] {
                let selected = HarnSecretStoreResolver.runtimeEnvironment(
                    environment: [
                        "HARN_SECRET_PROVIDERS": chain,
                        HarnSecretStoreResolver.storePathEnvironmentKey: "/test-owned/secrets.json"
                    ],
                    allowsTestOnlyOverrides: permitsOverride, systemStoreReachable: false
                )
                XCTAssertEqual(selected["HARN_SECRET_PROVIDERS"], chain)
                XCTAssertNil(selected["HARN_SECRET_FILE_PATH"])
            }
        }
    }

    func testFileChainSelectionUsesCanonicalWhitespaceNormalization() {
        let selected = HarnSecretStoreResolver.runtimeEnvironment(
            environment: ["HARN_SECRET_PROVIDERS": " file "],
            allowsTestOnlyOverrides: false, systemStoreReachable: true
        )
        XCTAssertEqual(selected["HARN_SECRET_PROVIDERS"], "file")
        XCTAssertEqual(selected["HARN_SECRET_FILE_PATH"], HarnSecretStoreResolver.userFallbackStorePath())
    }

    func testConcurrentReachabilityReadsPublishOneProbe() {
        let memo = SecretStoreReachabilityMemo()
        let calls = LockedProbeCount()
        DispatchQueue.concurrentPerform(iterations: 20) { _ in
            XCTAssertTrue(memo.resolve {
                calls.increment()
                return true
            })
        }
        XCTAssertEqual(calls.value, 1)
    }

    func testMixedDurableBackendsAreRefusedBeforeLaunchingAHelper() {
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: "/must-not-launch", program: "", input: [String: String](),
            inheritedEnvironment: ["HARN_SECRET_PROVIDERS": "file,keyring"]
        )
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.reason?.contains("use one store") == true)
    }

    // These opt-in cases invoke the exact discovered runtime. A missing file
    // adapter fails the positive arm; it is never treated as a reason to skip.
    func testNativeFileGrantIsVisibleToSwiftAndNewVMThenRevoked() async throws {
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let url = try makeStoreFile(mode: 0o600)
        let backend = HarnProviderCredentialBroker.CredentialHelperBackend.file(path: url.path)
        let account = "burin.provider_auth/native_fixture"
        let id = HarnSecretID(namespace: "burin.provider_auth", name: "native_fixture")
        let secret = "synthetic-only-\(UUID().uuidString)"
        let staged = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary, program: HarnProviderCredentialBroker.stageProgram,
            input: [account: secret], redacting: [secret], backend: backend, inheritedEnvironment: [:]
        )
        XCTAssertEqual(staged, .succeeded)
        let store = FileSecretStore(fileURL: url)
        let read = try await store.get(id)
        XCTAssertEqual(read, Data(secret.utf8))
        let verified = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary, program: HarnProviderCredentialBroker.verificationProgram,
            input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [account: secret]),
            redacting: [secret], backend: backend, inheritedEnvironment: [:]
        )
        XCTAssertEqual(verified, .succeeded)
        let deleted = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary, program: HarnProviderCredentialBroker.deleteProgram,
            input: [account], backend: backend, inheritedEnvironment: [:]
        )
        XCTAssertEqual(deleted, .succeeded)
        let missing = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary, program: HarnProviderCredentialBroker.verificationProgram,
            input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [account: secret]),
            redacting: [secret], backend: backend, inheritedEnvironment: [:]
        )
        XCTAssertFalse(missing.succeeded)
        XCTAssertFalse(missing.reason?.contains(secret) == true)
        let remaining = try await store.list(prefix: HarnSecretID(namespace: id.namespace, name: ""))
        XCTAssertTrue(remaining.isEmpty)
    }

    func testSwiftFileWriteIsVisibleToNativeHelperAndKeepsOtherKeys() async throws {
        let binary = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let url = try makeStoreFile(mode: 0o600)
        let store = FileSecretStore(fileURL: url)
        let id = HarnSecretID(namespace: "interop", name: "café/用户")
        let secret = "synthetic-swift-value"
        try await store.set(id, value: Data(secret.utf8))
        let backend = HarnProviderCredentialBroker.CredentialHelperBackend.file(path: url.path)
        let verified = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary, program: HarnProviderCredentialBroker.verificationProgram,
            input: HarnProviderCredentialBroker.verificationExpectedDigests(for: ["interop/café/用户": secret]),
            redacting: [secret], backend: backend, inheritedEnvironment: [:]
        )
        XCTAssertEqual(verified, .succeeded)
        let staged = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary, program: HarnProviderCredentialBroker.stageProgram,
            input: ["interop/native": "synthetic-native-value"], backend: backend, inheritedEnvironment: [:]
        )
        XCTAssertEqual(staged, .succeeded)
        let stillPresent = try await store.get(id)
        XCTAssertEqual(stillPresent, Data(secret.utf8))
        let native = try await store.get(HarnSecretID(namespace: "interop", name: "native"))
        XCTAssertEqual(native, Data("synthetic-native-value".utf8))
    }

    /// A store in its own directory, because the real one lives in a private
    /// directory the write path tightens to 0700. Pointing a store at the
    /// shared temp directory makes it try to tighten that, which is a property
    /// of the fixture rather than of the code under test.
    private func makeStoreFile(mode: Int) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bc8489-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("harn-secrets.json")
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: mode],
            ofItemAtPath: url.path
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private final class LockedProbeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// The branch the broker takes and the name the receipt records must come from
/// one call. They were derived separately, and a configured store path made
/// them disagree: the receipt read `file` on a run that staged through the
/// keyring helper.
final class SecretBackendAgreementTests: XCTestCase {

    func testAConfiguredStorePathReportsTheFileBackend() {
        XCTAssertEqual(
            HarnSecretStoreResolver.activeBackend(
                environment: [
                    HarnSecretStoreResolver.storePathEnvironmentKey: "/tmp/unused.json"
                ]
            ),
            .file
        )
    }

    func testSwitchedOffStorageIsItsOwnBackendRatherThanASystemOne() {
        XCTAssertEqual(
            HarnSecretStoreResolver.activeBackend(
                environment: [SystemCredentialAccessPolicy.skipEnvironmentKey: "1"]
            ),
            .disabled,
            "reporting `system` here would send staging down the helper path on a "
                + "host that was told to touch no store at all"
        )
    }

    /// The receipt's string and the branch's enum are the same decision.
    func testTheRecordedNameIsTheResolvedBackend() {
        let environment = [
            HarnSecretStoreResolver.storePathEnvironmentKey: "/tmp/unused.json"
        ]
        XCTAssertEqual(
            HarnSecretStoreResolver.activeBackendName(environment: environment),
            HarnSecretStoreResolver.activeBackend(environment: environment).rawValue
        )
    }
}
