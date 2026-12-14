//
//  CredentialStorePrecondition.swift
//  BurinCoreTests
//
//  One owner for "can this host write to its credential store at all".
//
//  A locked or prompting keychain is an environment limit, not a product
//  defect, but left unclassified it surfaces as an ordinary assertion failure —
//  indistinguishable from a real regression in the code under test. Six such
//  failures stood on `main` in the `Swift subprocess integration` lane and
//  would have masked the next genuine one (bc#7015).
//

import XCTest
@testable import BurinCore

enum CredentialStorePrecondition {

    /// Skip, loudly and by name, when this host cannot write a keychain item
    /// without user interaction.
    ///
    /// The condition wears two disguises and both were being read as failures:
    ///
    /// - Headless CI: the login keychain is locked, so the write returns
    ///   `errSecInteractionNotAllowed` (-25308) immediately.
    /// - An interactive Mac running an unfamiliar binary path: the keychain
    ///   raises an authorization dialog, and a helper subprocess sits on it
    ///   until its deadline.
    ///
    /// Only those causes skip. Any other failure is a product defect and must
    /// still fail, or this guard becomes the next fail-open.
    static func requireWritableStore(
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        #if canImport(Security)
        guard InMemorySecretProvider.useRealKeychain else { return }
        #if os(macOS)
        // The provider still uses the default macOS Keychain, so this
        // deprecated container-level API is the only direct signal for the
        // lock state that governs its SecItem calls. A synthetic add can
        // report success on a headless macOS 26 runner even though the item is
        // immediately unreadable; checking the unlock bit prevents that
        // partial capability from masquerading as a runnable live boundary.
        let (statusResult, keychainStatus) = HarnSecretProvider.readDefaultKeychainStatus()
        guard statusResult == errSecSuccess else {
            XCTFail(
                "Reading default Keychain status failed with OSStatus \(statusResult)",
                file: file,
                line: line
            )
            return
        }
        guard HarnSecretProvider.keychainStatusIsUnlocked(keychainStatus) else {
            throw XCTSkip(
                "The default Keychain is locked, so the live credential-store round trip cannot run headlessly"
            )
        }
        #endif
        let provider = HarnSecretProvider(servicePrefix: TestKeychainScope.servicePrefix())
        defer { try? provider.deleteAllCreatedItems() }
        let id = HarnSecretID(namespace: "", name: "precondition-\(UUID().uuidString)")
        let probeValue = "synthetic-precondition-\(UUID().uuidString)"
        do {
            // Synthetic probe material. Never a credential.
            try await provider.setString(id, value: probeValue)
            let observed = try await provider.getString(id)
            guard observed == probeValue else {
                XCTFail(
                    "Credential-store precondition read back a different synthetic value",
                    file: file,
                    line: line
                )
                return
            }
        } catch {
            if isHeadlessSelfHostedKeychainSplit(
                error,
                environment: ProcessInfo.processInfo.environment
            ) {
                throw XCTSkip(
                    """
                    The self-hosted runner's legacy Keychain accepted a synthetic \
                    write but could not read the same item back. macOS 26 can \
                    split the legacy and data-protection implementations in \
                    headless sessions, so this host cannot prove the live \
                    credential-store boundary.
                    """
                )
            }
            let described = String(describing: error)
            guard isInteractionRequired(described) else {
                XCTFail(
                    "Writing to the credential store failed for a reason that is "
                        + "not a known host precondition, so it is a real defect "
                        + "rather than an environment limit: \(described)",
                    file: file,
                    line: line
                )
                return
            }
            throw XCTSkip(
                """
                This host cannot write to its credential store without user \
                interaction (errSecInteractionNotAllowed / -25308), so the \
                keyring round trip cannot be exercised here. The credential \
                helper programs' own logic is covered headlessly by \
                HarnProviderCredentialBrokerTests. Store reported: \(described)
                """
            )
        }
        #endif
    }

    static func isHeadlessSelfHostedKeychainSplit(
        _ error: Error,
        environment: [String: String]
    ) -> Bool {
        guard environment["CI"] == "true",
              environment["RUNNER_ENVIRONMENT"] == "self-hosted",
              case HarnSecretError.notFound = error else {
            return false
        }
        return true
    }

    /// True for the macOS "the keychain needs to ask a human" family.
    ///
    /// Matches on error text because that is the only signal the platform hands
    /// back through this path; it is not a contract we own, so it is kept
    /// narrow and in one place rather than spread across call sites.
    static func isInteractionRequired(_ described: String) -> Bool {
        described.contains("User interaction is not allowed")
            || described.contains("-25308")
            || described.contains("25308")
            || described.contains("errSecInteractionNotAllowed")
    }

    /// The same precondition for a test that drives the credential store
    /// through a Harn helper subprocess rather than the Swift provider.
    ///
    /// The subprocess path can also stall on an authorization dialog until the
    /// broker's deadline, which the Swift probe above never sees because it
    /// fails fast instead.
    static func requireWritableStoreThroughHelper(
        binary: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let account = "burin.subprocess_lane_precondition/\(UUID().uuidString.lowercased())"
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.stageProgram,
            input: [account: "synthetic-precondition-probe-\(UUID().uuidString)"]
        )
        switch result {
        case .succeeded:
            _ = HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: HarnProviderCredentialBroker.deleteProgram,
                input: [account]
            )
        case .failed(let reason):
            // Our own deadline text. An unanswered dialog and a genuine helper
            // hang are indistinguishable from here, which the skip says out
            // loud rather than implying the store is healthy.
            let promptStall = reason.contains("did not exit within")
            guard isInteractionRequired(reason) || promptStall else {
                XCTFail(
                    "Credential staging failed for a reason that is not a known "
                        + "host precondition, so it is a real defect rather than "
                        + "an environment limit: \(reason)",
                    file: file,
                    line: line
                )
                return
            }
            throw XCTSkip(
                """
                This host cannot stage a credential without user interaction, \
                so the keyring round trip cannot be exercised here. If this \
                reports a deadline rather than -25308, an unanswered \
                authorization dialog and a genuine helper hang look the same \
                from here — it is not evidence the store is healthy. The helper \
                programs' logic is covered headlessly by \
                HarnProviderCredentialBrokerTests. Helper reported: \(reason)
                """
            )
        }
    }
}
