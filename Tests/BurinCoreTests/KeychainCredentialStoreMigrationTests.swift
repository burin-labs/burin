import XCTest
@testable import BurinCore

#if canImport(Security)

/// Regression coverage for the legacy Keychain migration. The bug: the
/// migration loop deleted the only (legacy) copy of a credential even when
/// the copy into the canonical service silently failed, and then wrote the
/// migration sentinel unconditionally so the loss was locked in forever.
///
/// These tests drive the pure `KeychainCredentialStore.migrateLegacy`
/// helper with in-memory dictionary fakes (keyed by service) so we never
/// touch the real Keychain. A `saveSucceeds` flag simulates a rejected
/// SecItemAdd (locked keychain / ACL mismatch on a resigned binary).
final class KeychainCredentialStoreMigrationTests: XCTestCase {

    private let canonical = "com.burin"
    private let legacy = "com.burin.code"

    /// Mutable in-memory stand-in for the Keychain, indexed by
    /// (service, account). `saveSucceeds` lets a test force the canonical
    /// SecItemAdd to fail while legacy reads keep working.
    private final class FakeKeychain {
        var store: [String: [String: String]] = [:]
        var saveSucceeds = true
        private(set) var deletedLegacy: [(String, String)] = []

        func list(_ service: String) -> [String] {
            Array((store[service] ?? [:]).keys).sorted()
        }

        func load(_ service: String, _ account: String) -> String? {
            store[service]?[account]
        }

        func save(_ service: String, _ account: String, _ value: String) -> Bool {
            guard saveSucceeds else { return false }
            store[service, default: [:]][account] = value
            return true
        }

        func delete(_ service: String, _ account: String) {
            store[service]?.removeValue(forKey: account)
            deletedLegacy.append((service, account))
        }
    }

    private func run(_ fake: FakeKeychain) -> Bool {
        KeychainCredentialStore.migrateLegacy(
            legacyServices: [legacy],
            canonicalService: canonical,
            primitives: KeychainCredentialStore.MigrationPrimitives(
                listAccounts: { fake.list($0) },
                loadValue: { fake.load($0, $1) },
                saveValue: { fake.save($0, $1, $2) },
                deleteEntry: { fake.delete($0, $1) }
            )
        )
    }

    /// The core regression: when the canonical SecItemAdd is rejected, the
    /// legacy entry MUST survive and the migration MUST report failure so
    /// the caller withholds the sentinel and retries next launch. Before the
    /// fix the legacy entry was deleted unconditionally and the credential
    /// was lost forever.
    func testFailedCanonicalSaveDoesNotDeleteLegacyAndBlocksSentinel() {
        let fake = FakeKeychain()
        fake.store[legacy] = ["anthropic": "sk-secret"]
        fake.saveSucceeds = false

        let allSucceeded = run(fake)

        XCTAssertFalse(
            allSucceeded,
            "A rejected canonical write must report not-all-succeeded so the sentinel is withheld"
        )
        XCTAssertEqual(
            fake.load(legacy, "anthropic"),
            "sk-secret",
            "The only copy of the credential must survive a failed canonical write"
        )
        XCTAssertNil(
            fake.load(canonical, "anthropic"),
            "Canonical service must not hold a value when the save was rejected"
        )
        XCTAssertTrue(
            fake.deletedLegacy.isEmpty,
            "deleteEntry(legacy) must not run when the canonical copy is unconfirmed"
        )
    }

    /// Happy path: a successful copy migrates the value and removes the
    /// legacy entry, and the migration reports full success.
    func testSuccessfulMigrationCopiesAndDeletesLegacy() {
        let fake = FakeKeychain()
        fake.store[legacy] = ["anthropic": "sk-secret", "openai": "sk-other"]

        let allSucceeded = run(fake)

        XCTAssertTrue(allSucceeded)
        XCTAssertEqual(fake.load(canonical, "anthropic"), "sk-secret")
        XCTAssertEqual(fake.load(canonical, "openai"), "sk-other")
        XCTAssertNil(fake.load(legacy, "anthropic"))
        XCTAssertNil(fake.load(legacy, "openai"))
    }

    /// An account already present in the canonical service is not
    /// overwritten, but the redundant legacy copy is still cleaned up and
    /// the migration reports success.
    func testAlreadyMigratedAccountIsNotOverwrittenButLegacyIsCleanedUp() {
        let fake = FakeKeychain()
        fake.store[legacy] = ["anthropic": "stale-legacy"]
        fake.store[canonical] = ["anthropic": "current-canonical"]

        let allSucceeded = run(fake)

        XCTAssertTrue(allSucceeded)
        XCTAssertEqual(
            fake.load(canonical, "anthropic"),
            "current-canonical",
            "An existing canonical value must not be overwritten by a stale legacy copy"
        )
        XCTAssertNil(
            fake.load(legacy, "anthropic"),
            "The redundant legacy entry is safe to remove once the canonical copy is confirmed"
        )
    }

    /// A mixed run where one account migrates and another fails must report
    /// overall failure (so the sentinel is withheld and the whole scan
    /// retries), while still preserving the entry that could not migrate.
    func testMixedSuccessAndFailureReportsFailureAndPreservesUnmigratedEntry() {
        let fake = FakeKeychain()
        fake.store[legacy] = ["openai": "sk-openai", "anthropic": "sk-secret"]
        // First account migrates, then writes start failing for the rest.
        var sawFirst = false
        let result = KeychainCredentialStore.migrateLegacy(
            legacyServices: [legacy],
            canonicalService: canonical,
            primitives: KeychainCredentialStore.MigrationPrimitives(
                listAccounts: { _ in ["openai", "anthropic"] },
                loadValue: { fake.load($0, $1) },
                saveValue: { service, account, value in
                    if sawFirst {
                        return false
                    }
                    sawFirst = true
                    return fake.save(service, account, value)
                },
                deleteEntry: { fake.delete($0, $1) }
            )
        )

        XCTAssertFalse(result, "Any failed account must drop allSucceeded to false")
        // "openai" (processed first) migrates successfully; "anthropic"
        // (second) has its canonical save rejected, so its sole legacy copy
        // must be preserved rather than destroyed.
        XCTAssertNotNil(
            fake.load(canonical, "openai"),
            "The account that migrated must be present in the canonical service"
        )
        XCTAssertNotNil(
            fake.load(legacy, "anthropic"),
            "The account whose canonical save failed must keep its legacy copy"
        )
    }
}

#endif
