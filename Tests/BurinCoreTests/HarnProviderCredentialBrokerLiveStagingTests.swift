import AcceptanceSupport
import XCTest
@testable import BurinCore

/// End-to-end cover for the projection path the product actually runs: real
/// binary discovery, real helper subprocesses, real keyring round trip.
///
/// The pre-existing subprocess test runs each helper program with *empty*
/// input, so it proves only that the programs compile against the pinned
/// runtime — nothing is ever staged or read back. That is why a projection
/// that returned no references at all could ship unnoticed (bc#6651).
final class HarnProviderCredentialBrokerLiveStagingTests: XCTestCase {

    /// Isolated from `burin.provider_auth/*` so a test never reads, writes, or
    /// overwrites a real provider credential.
    private let probeNamespace = "burin.provider_auth_livetest"

    func testRealBrokerProjectsARawCredentialToAResolvableReference() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        // Projection returns early when the hermetic contract disables the
        // credential store, which would make this pass for the wrong reason.
        guard InMemorySecretProvider.useRealKeychain else {
            throw XCTSkip("BURIN_TEST_KEYCHAIN=1 enables the real keyring this round trip needs")
        }
        try CredentialStorePrecondition.requireWritableStoreThroughHelper(binary: binary)

        let broker = HarnProviderCredentialBroker(referenceNamespace: probeNamespace)
        let envKey = "PROBE_API_KEY"
        let credential = "synthetic-\(UUID().uuidString)"

        let references = broker.references(for: [envKey: credential])
        addTeardownBlock { broker.delete(references: references.values) }

        let reference = try XCTUnwrap(
            references[envKey],
            """
            The broker returned no reference for a credential it was handed. \
            This is the shape of the bc#6651 outage: the session environment \
            carries no provider at all, so Harn has nothing to dispatch to.
            """
        )
        XCTAssertTrue(reference.hasPrefix(HarnProviderCredentialBroker.referencePrefix))
        XCTAssertFalse(
            reference.contains(credential),
            "A reference must never carry the raw secret value"
        )
    }

    /// The pin for bc#6989: verification must **pass** on a value that really
    /// was staged by an earlier process.
    ///
    /// Every other check on this program asserts that it *fails*, and against
    /// the broken program those all passed vacuously — `entries()` yields
    /// `{key, value}`, the shipped code destructured `{key, digest}`, `digest`
    /// bound null, the comparison was always true, and the program threw on
    /// every input. A verifier that can never say yes satisfies every negative
    /// test ever written for it. Only the positive arm sees the defect.
    ///
    /// Both halves run through `runHarn`, so this exercises the real helper
    /// subprocesses and the real keyring, in the two-process shape production
    /// uses: stage, then verify from a process that did not do the staging.
    func testVerificationPassesForAValueAnEarlierProcessStaged() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        guard InMemorySecretProvider.useRealKeychain else {
            throw XCTSkip("BURIN_TEST_KEYCHAIN=1 enables the real keyring this round trip needs")
        }
        try CredentialStorePrecondition.requireWritableStoreThroughHelper(binary: binary)

        let account = "\(probeNamespace)/verify_roundtrip_\(UUID().uuidString.lowercased())"
        let credential = "synthetic-\(UUID().uuidString)"
        addTeardownBlock {
            _ = HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: HarnProviderCredentialBroker.deleteProgram,
                input: [account]
            )
        }

        XCTAssertEqual(
            HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: HarnProviderCredentialBroker.stageProgram,
                input: [account: credential],
                redacting: [credential]
            ),
            .succeeded,
            "Staging a synthetic credential must succeed before verification means anything"
        )

        let verified = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.verificationProgram,
            input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [
                account: credential
            ]),
            redacting: [credential]
        )

        XCTAssertEqual(
            verified,
            .succeeded,
            """
            Verification rejected a value it had just staged. A verifier that \
            cannot pass makes `stageCredentials` fail for every provider, so \
            `references(for:)` drops every raw credential and the session runs \
            with no grants at all (bc#6989).
            """
        )
    }

    /// The two ways verification can fail must not share a message.
    ///
    /// Conflating them is what let bc#6989 survive: a missing expected digest
    /// reported itself as "the staged value does not match", which reads like a
    /// keyring problem and sends the reader to the wrong subsystem.
    func testVerificationDistinguishesAMissingDigestFromAMismatch() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        guard InMemorySecretProvider.useRealKeychain else {
            throw XCTSkip("BURIN_TEST_KEYCHAIN=1 enables the real keyring this round trip needs")
        }
        try CredentialStorePrecondition.requireWritableStoreThroughHelper(binary: binary)

        let account = "\(probeNamespace)/verify_causes_\(UUID().uuidString.lowercased())"
        let credential = "synthetic-\(UUID().uuidString)"
        let otherCredential = "synthetic-\(UUID().uuidString)"
        addTeardownBlock {
            _ = HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: HarnProviderCredentialBroker.deleteProgram,
                input: [account]
            )
        }
        XCTAssertEqual(
            HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: HarnProviderCredentialBroker.stageProgram,
                input: [account: credential],
                redacting: [credential]
            ),
            .succeeded
        )

        let mismatch = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.verificationProgram,
            input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [
                account: otherCredential
            ]),
            redacting: [credential, otherCredential]
        )
        let mismatchReason = try XCTUnwrap(mismatch.reason)
        XCTAssertTrue(
            mismatchReason.contains("does not match"),
            "A staged value that differs must report a mismatch; got: \(mismatchReason)"
        )
        XCTAssertFalse(mismatchReason.contains("received no digest"))

        // A payload whose expected digest is absent. This is exactly the value
        // the broken destructuring produced on every account.
        let missingDigest = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.verificationProgram,
            input: [account: String?.none],
            redacting: [credential]
        )
        let missingReason = try XCTUnwrap(missingDigest.reason)
        XCTAssertTrue(
            missingReason.contains("received no digest"),
            "A missing expected digest must name itself, not masquerade as a "
                + "mismatch; got: \(missingReason)"
        )

        for reason in [mismatchReason, missingReason] {
            XCTAssertFalse(reason.contains(credential))
            XCTAssertFalse(reason.contains(otherCredential))
        }
    }

    /// Account names always contain a `/`. Verification no longer embeds them
    /// in Harn source; they travel as JSON object keys on stdin so a JSON-only
    /// slash escape cannot become a Harn lookup of a different name.
    func testVerificationExpectedDigestsCarryTheAccountNameUnescaped() {
        let account = "burin.provider_auth/openai_api_key"
        let expected = HarnProviderCredentialBroker.verificationExpectedDigests(for: [
            account: "value"
        ])

        XCTAssertEqual(Array(expected.keys), [account])
        XCTAssertFalse(
            HarnProviderCredentialBroker.verificationProgram.contains("\\/"),
            "The verification program must not embed JSON-escaped account names"
        )
        XCTAssertFalse(
            HarnProviderCredentialBroker.verificationProgram.contains(account),
            "Account names belong on stdin, not in generated Harn source"
        )
    }
}
