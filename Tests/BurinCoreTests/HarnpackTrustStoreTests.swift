import XCTest
@testable import BurinCore

final class HarnpackTrustStoreTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("harnpack-trust-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeStore(now: @escaping HarnpackTrustStore.DateProvider = Date.init) -> HarnpackTrustStore {
        HarnpackTrustStore(filePath: tempDir.appendingPathComponent("trust.json").path, now: now)
    }

    func testGetReturnsNilForUntrustedKey() {
        let store = makeStore()
        XCTAssertNil(store.get(keyId: "ed25519:abc"))
        XCTAssertFalse(store.isUnsignedAllowed(bundleId: "anything"))
        XCTAssertFalse(store.isUnsignedAllowed(bundleId: nil))
    }

    func testTrustingASignedKeyPersists() {
        let store = makeStore()
        let entry = store.trust(
            keyId: "ed25519:abc",
            fingerprint: "sha256:def",
            bundleId: "hello"
        )
        XCTAssertEqual(entry.keyId, "ed25519:abc")
        XCTAssertEqual(entry.fingerprint, "sha256:def")
        XCTAssertFalse(entry.allowUnsigned)
        XCTAssertEqual(entry.bundleId, "hello")

        // Survives reload
        let reloaded = makeStore().get(keyId: "ed25519:abc")
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(reloaded?.bundleId, "hello")
    }

    func testTrustingASecondTimePreservesFirstSeenAt() {
        let start = Date(timeIntervalSince1970: 1_000)
        let clock = ManualDateClock([
            start,
            start.addingTimeInterval(1)
        ])
        let store = makeStore(now: clock.now)
        let first = store.trust(keyId: "k1", fingerprint: nil, bundleId: "a")
        let second = store.trust(keyId: "k1", fingerprint: "fp2", bundleId: "b")
        XCTAssertEqual(first.firstSeenAt, second.firstSeenAt)
        XCTAssertGreaterThan(second.lastUsedAt, first.lastUsedAt)
        XCTAssertEqual(second.fingerprint, "fp2")
        XCTAssertEqual(second.bundleId, "b")
    }

    func testTrustUnsignedIsScopedPerBundle() {
        let store = makeStore()
        XCTAssertFalse(store.isUnsignedAllowed(bundleId: "bundle-x"))
        let entry = store.trustUnsigned(bundleId: "bundle-x")
        XCTAssertNotNil(entry, "trustUnsigned should succeed with a real bundle id")
        XCTAssertTrue(store.isUnsignedAllowed(bundleId: "bundle-x"))
        // F8: a different bundle id must NOT inherit the override.
        XCTAssertFalse(store.isUnsignedAllowed(bundleId: "bundle-y"))
        XCTAssertEqual(
            store.get(keyId: HarnpackTrustStore.unsignedKeyId(forBundleId: "bundle-x"))?.allowUnsigned,
            true
        )
    }

    func testTrustUnsignedRequiresBundleId() {
        let store = makeStore()
        XCTAssertNil(store.trustUnsigned(bundleId: nil))
        XCTAssertNil(store.trustUnsigned(bundleId: ""))
        XCTAssertNil(store.trustUnsigned(bundleId: "   "))
        // No entry should have been persisted.
        XCTAssertTrue(store.listAll().isEmpty)
    }

    func testForgetReturnsTrueWhenEntryExisted() {
        let store = makeStore()
        store.trust(keyId: "k1", fingerprint: nil, bundleId: nil)
        XCTAssertTrue(store.forget(keyId: "k1"))
        XCTAssertFalse(store.forget(keyId: "k1"))
        XCTAssertNil(store.get(keyId: "k1"))
    }

    func testTrustFileIsWrittenWith0600Perms() throws {
        let store = makeStore()
        store.trust(keyId: "k", fingerprint: nil, bundleId: nil)
        let attrs = try FileManager.default.attributesOfItem(atPath: store.path)
        guard let perms = attrs[.posixPermissions] as? NSNumber else {
            XCTFail("Missing posixPermissions attribute")
            return
        }
        XCTAssertEqual(perms.intValue & 0o777, 0o600)
    }

    /// Regression: a pre-existing loose `~/.burin` directory must be
    /// re-tightened to 0700 on every write, not left world-listable.
    /// Before the fix `ensureDirectoryExists` only set 0700 when it
    /// created the directory itself, so a 0755 dir stayed traversable
    /// and the brief first-write window on the trust file was reachable.
    func testWriteReTightensPreexistingLooseDirectory() throws {
        let dir = tempDir.appendingPathComponent(".burin", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)

        let store = HarnpackTrustStore(filePath: dir.appendingPathComponent("harnpack-trust.json").path)
        store.trust(keyId: "k", fingerprint: nil, bundleId: nil)

        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        guard let perms = attrs[.posixPermissions] as? NSNumber else {
            XCTFail("Missing posixPermissions attribute on directory")
            return
        }
        XCTAssertEqual(perms.intValue & 0o777, 0o700)
    }
}
