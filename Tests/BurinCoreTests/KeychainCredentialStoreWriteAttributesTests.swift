#if canImport(Security)

import XCTest
@testable import BurinCore

/// Cross-surface parity with the Rust TUI writer
/// (`crates/burin-tui/host/src/credentials/macos_keychain.rs`). Both writers
/// send the same class, service, and protection class for every `com.burin`
/// item; the Rust test `macos_keychain_writer_sends_the_swift_writers_attributes`
/// asserts the identical triple, so a change on either side fails one of the
/// two tests until the other follows (#7612). Pure dictionary inspection over
/// the query the store builds: the real Keychain is never touched, and the
/// keys are compared by their wire spelling so this file needs no
/// Security.framework import of its own.
final class KeychainCredentialStoreWriteAttributesTests: XCTestCase {

    /// Wire spellings shared with the Rust `WRITE_ATTRIBUTES` table:
    /// `class`/`genp` is kSecClass/kSecClassGenericPassword, `svce` is
    /// kSecAttrService, `pdmn`/`cku` is
    /// kSecAttrAccessible/kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly.
    private static let sharedAttributes: [(key: String, value: String)] = [
        ("class", "genp"),
        ("svce", "com.burin"),
        ("pdmn", "cku")
    ]

    func testAddQueryCarriesTheSharedWriteAttributes() {
        let query = KeychainCredentialStore.addQuery(service: "com.burin", account: "openai", value: "sk")
        for (key, value) in Self.sharedAttributes {
            XCTAssertEqual(query[key] as? String, value, "\(key) drifted from the Rust writer")
        }
        XCTAssertEqual(query["acct"] as? String, "openai")
        XCTAssertEqual(query["v_Data"] as? Data, Data("sk".utf8))
    }

    func testExactlyOneProtectionClassIsSentAndNoDataProtectionKeychainOptIn() {
        let query = KeychainCredentialStore.addQuery(service: "com.burin", account: "a", value: "v")
        XCTAssertEqual(query.keys.filter { $0 == "pdmn" }.count, 1)
        XCTAssertNil(query["nleg"],
                     "kSecUseDataProtectionKeychain needs an entitlement the TUI binary does not have")
    }
}

#endif
