import AcceptanceSupport
import XCTest
@testable import BurinCore

final class HarnProviderCredentialBrokerTests: XCTestCase {
    func testSuccessfulHelperCannotReturnSuccessWithAnUnfinishedStderrReader() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let fixture = try HeldBrokerStderrFixture()
        defer { fixture.releaseAndRemove() }

        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: fixture.helper.path,
            program: "nil",
            input: [String: String](),
            inheritedEnvironment: [:]
        )

        XCTAssertEqual(try String(contentsOf: fixture.ready, encoding: .utf8), "ready\n",
                       "The child must actually hold the inherited stderr descriptor")
        XCTAssertFalse(result.succeeded, "Helper exit alone cannot certify reader completion")
        XCTAssertTrue(result.reason?.contains("stderr reader did not finish") == true,
                      "Refuse the actual unfinished reader, not an unrelated helper failure")
    }

    func testFailedHelperCollectsAndRedactsItsFinalDiagnostic() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("failed-helper")
        try "#!/bin/sh\n/bin/cat >&2\nexit 7\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let credential = "synthetic-\(UUID().uuidString)"
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: helper.path,
            program: "nil",
            input: ["probe": credential + String(repeating: "x", count: 32_000)],
            redacting: [credential],
            inheritedEnvironment: [:]
        )

        let reason = try XCTUnwrap(result.reason)
        XCTAssertTrue(reason.contains("exited with status 7"))
        XCTAssertTrue(reason.contains("<redacted>"), "The final stderr must actually be captured")
        XCTAssertFalse(reason.contains(credential))
        XCTAssertTrue(reason.hasSuffix("(truncated)"))
        XCTAssertLessThanOrEqual(reason.count, HarnProviderCredentialBroker.maximumDiagnosticCharacters + 200)
        XCTAssertFalse(reason.contains("reader completion is unmeasured"))
    }

    func testUnlaunchableHelperFinishesItsReaderBeforeReportingTheLaunchFailure() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: absent.path,
            program: "nil",
            input: [String: String](),
            inheritedEnvironment: [:]
        )
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.reason?.contains("could not be launched") == true)
        XCTAssertFalse(result.reason?.contains("reader completion is unmeasured") == true)
    }

}

extension HarnProviderCredentialBrokerTests {
    func testHelperProcessReceivesSessionDiscoveryWithoutUnrelatedEnvironment() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("environment-probe")
        let harnStore = directory.appendingPathComponent("harn-secrets.json").path
        // Inspect the launched process environment, which the native keyring
        // backend reads. Isolated harness.env deliberately hides these keys.
        let script = """
        #!/bin/sh
        set -eu
        /bin/cat >/dev/null
        test "$1" = run
        test "$2" = --environment-policy
        test "$3" = isolated
        test "${DBUS_SESSION_BUS_ADDRESS:-}" = unix:path=/tmp/broker-fixture-bus || exit 21
        test "${XDG_RUNTIME_DIR:-}" = /tmp/broker-fixture-runtime || exit 22
        test "${DISPLAY:-}" = :broker-fixture || exit 23
        test "${WAYLAND_DISPLAY:-}" = broker-fixture-wayland || exit 24
        test "${UNRELATED_BROKER_TEST+x}" != x || exit 25
        test "${HARN_SECRET_PROVIDERS:-}" = file || exit 26
        test "${HARN_SECRET_FILE_PATH:-}" = "\(harnStore)" || exit 27
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let inherited = [
            "DBUS_SESSION_BUS_ADDRESS": "unix:path=/tmp/broker-fixture-bus",
            "XDG_RUNTIME_DIR": "/tmp/broker-fixture-runtime",
            "DISPLAY": ":broker-fixture",
            "WAYLAND_DISPLAY": "broker-fixture-wayland",
            "HARN_SECRET_PROVIDERS": "file",
            HarnSecretStoreResolver.storePathEnvironmentKey: harnStore,
            "HARN_SECRET_FILE_PATH": "/ambient/untrusted.json",
            "UNRELATED_BROKER_TEST": "must-not-cross-the-boundary"
        ]
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: helper.path,
            program: "nil",
            input: [String: String](),
            inheritedEnvironment: inherited
        )
        XCTAssertEqual(result, .succeeded)
    }

    func testBundledHarnAcceptsCredentialBrokerHelperPrograms() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        try CredentialStorePrecondition.requireWritableStoreThroughHelper(binary: binary)

        XCTAssertEqual(
            HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: HarnProviderCredentialBroker.stageProgram,
                input: [String: String]()
            ),
            .succeeded,
            "The staging helper must compile and run against the pinned Harn runtime"
        )
        XCTAssertEqual(
            HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: HarnProviderCredentialBroker.verificationProgram,
                input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [:])
            ),
            .succeeded,
            "The verification helper must compile and run against the pinned Harn runtime"
        )
        XCTAssertEqual(
            HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: HarnProviderCredentialBroker.deleteProgram,
                input: [String]()
            ),
            .succeeded,
            "The deletion helper must compile and run against the pinned Harn runtime"
        )
    }

    /// The headless pin for bc#6989: verification must **pass** on a value the
    /// secret chain really holds.
    ///
    /// The keyring-backed version of this check cannot run on a CI runner whose
    /// login keychain is locked — `secrets.write` fails with
    /// `errSecInteractionNotAllowed` long before the comparison under test, so
    /// the only lane that runs it proved nothing (bc#7015). This runs the same
    /// program text through the same real binary with the value supplied on the
    /// child's environment instead, so the destructuring and comparison logic
    /// is provable anywhere.
    ///
    /// What this does not cover: the keyring integration itself. That stays
    /// with the keychain-gated tests, which skip loudly when they cannot run.
    func testVerificationPassesForAValueTheSecretChainHolds() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let account = "burin.provider_auth_headless/verify_\(UUID().uuidString.lowercased())"
        let credential = "synthetic-\(UUID().uuidString)"

        let verified = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.verificationProgram,
            input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [
                account: credential
            ]),
            redacting: [credential],
            backend: .testEnvironmentSecrets([account: credential])
        )

        XCTAssertEqual(
            verified,
            .succeeded,
            """
            Verification rejected a value the secret chain holds. A verifier \
            that cannot pass makes staging fail for every provider, so every \
            raw credential is dropped and the session runs with no grants \
            (bc#6989).
            """
        )
    }

    /// The two failure causes must stay distinguishable, headlessly.
    ///
    /// Conflating them is what let bc#6989 survive: a missing expected digest
    /// reported itself as a value mismatch, which reads like a keyring problem.
    func testHeadlessVerificationSeparatesAMissingDigestFromAMismatch() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let account = "burin.provider_auth_headless/causes_\(UUID().uuidString.lowercased())"
        let credential = "synthetic-\(UUID().uuidString)"
        let other = "synthetic-\(UUID().uuidString)"
        let backend = HarnProviderCredentialBroker.CredentialHelperBackend
            .testEnvironmentSecrets([account: credential])

        let mismatch = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.verificationProgram,
            input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [account: other]),
            redacting: [credential, other],
            backend: backend
        )
        let mismatchReason = try XCTUnwrap(mismatch.reason)
        XCTAssertTrue(
            mismatchReason.contains("does not match"),
            "A value that differs must report a mismatch; got: \(mismatchReason)"
        )
        XCTAssertFalse(mismatchReason.contains("received no digest"))

        // The value the broken destructuring produced for every account.
        let missing = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.verificationProgram,
            input: [account: String?.none],
            redacting: [credential],
            backend: backend
        )
        let missingReason = try XCTUnwrap(missing.reason)
        XCTAssertTrue(
            missingReason.contains("received no digest"),
            "A missing digest must name itself, not masquerade as a mismatch; "
                + "got: \(missingReason)"
        )

        for reason in [mismatchReason, missingReason] {
            XCTAssertFalse(reason.contains(credential))
            XCTAssertFalse(reason.contains(other))
        }
    }

    /// The falsifier for bc#6679's diagnostic half: run the real helper down a
    /// failing path and require the reason to come back instead of going to
    /// `nullDevice`.
    ///
    /// Pre-change this cannot pass — `runHarn` answered `Bool` and both of the
    /// child's streams were `FileHandle.nullDevice`, so there was no reason to
    /// assert on.
    func testFailingHelperReportsItsReasonWithoutEchoingTheCredential() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let credential = "synthetic-broker-probe-\(UUID().uuidString)"
        let account = "burin.provider_auth.test.\(UUID().uuidString.lowercased())/never_written"

        // Verification against a key nothing staged is the exact shape bc#6651
        // produced: the helper exits non-zero with the reason on stderr.
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: binary,
            program: HarnProviderCredentialBroker.verificationProgram,
            input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [
                account: credential
            ]),
            redacting: [credential]
        )

        let reason = try XCTUnwrap(
            result.reason,
            "A failing credential helper must report why, not discard its output"
        )
        XCTAssertTrue(
            reason.contains("exited with status"),
            "The reason must name the helper's terminal state; got: \(reason)"
        )
        XCTAssertTrue(
            reason.lowercased().contains("secret"),
            "The reason must carry the helper's own stderr text; got: \(reason)"
        )
        XCTAssertFalse(
            reason.contains(credential),
            "A helper diagnostic must never carry a credential value"
        )
        XCTAssertFalse(reason.contains("\n"), "Diagnostics are flattened to one line")
    }

    func testRedactionRemovesCredentialValuesFromHelperOutput() {
        let credential = "sk-synthetic-\(UUID().uuidString)"
        let shorterOverlap = String(credential.prefix(12))
        let raw = """
        environment policy: isolated
        error: keyring rejected \(credential)
        \tpayload was {"burin.provider_auth/openai_api_key":"\(credential)"}
        """

        let redacted = HarnProviderCredentialBroker.redactedDiagnostic(
            raw,
            secrets: [shorterOverlap, credential]
        )

        XCTAssertFalse(redacted.contains(credential))
        XCTAssertFalse(redacted.contains(shorterOverlap))
        XCTAssertTrue(redacted.contains("<redacted>"))
        XCTAssertTrue(redacted.contains("keyring rejected"))
        XCTAssertFalse(redacted.contains("\n"))
        XCTAssertFalse(redacted.contains("\t"))
    }

    func testDiagnosticIsTruncatedSoAHelperCannotFloodTheLog() {
        let raw = String(repeating: "x", count: 5_000)

        let redacted = HarnProviderCredentialBroker.redactedDiagnostic(raw, secrets: [])

        XCTAssertLessThanOrEqual(
            redacted.count,
            HarnProviderCredentialBroker.maximumDiagnosticCharacters + 16
        )
        XCTAssertTrue(redacted.hasSuffix("(truncated)"))
    }

    func testVerificationProgramReadsExpectedDigestsFromStdinWithoutEmbeddingSecrets() {
        let credential = "provider-secret-\(UUID().uuidString)"
        let account = "burin.provider_auth/openai_api_key"
        let program = HarnProviderCredentialBroker.verificationProgram
        let expected = HarnProviderCredentialBroker.verificationExpectedDigests(for: [
            account: credential
        ])

        XCTAssertTrue(program.contains("read_stdin"))
        XCTAssertTrue(program.contains("sha256(harness.secrets.read"))
        XCTAssertFalse(program.contains(credential))
        XCTAssertFalse(program.contains(account))
        XCTAssertEqual(Array(expected.keys), [account])
        XCTAssertFalse(expected.keys.contains { $0.contains("\\/") })
    }

    func testRawCredentialsAreBatchStagedBehindHarnReferences() {
        let stager = RecordingCredentialStager()
        let broker = HarnProviderCredentialBroker(stageCredentials: stager.stage)
        let first = "provider-secret-\(UUID().uuidString)"
        let second = "provider-secret-\(UUID().uuidString)"

        let references = broker.references(for: [
            "OPENAI_API_KEY": first,
            "FIREWORKS_API_KEY": second
        ])

        XCTAssertEqual(
            references["OPENAI_API_KEY"],
            "harn-secret://burin.provider_auth/openai_api_key"
        )
        XCTAssertEqual(
            references["FIREWORKS_API_KEY"],
            "harn-secret://burin.provider_auth/fireworks_api_key"
        )
        XCTAssertEqual(stager.calls.count, 1)
        XCTAssertEqual(stager.calls[0]["burin.provider_auth/openai_api_key"], first)
        XCTAssertEqual(stager.calls[0]["burin.provider_auth/fireworks_api_key"], second)
        XCTAssertFalse(references.values.contains(first))
        XCTAssertFalse(references.values.contains(second))
    }

    func testExistingHarnReferencePassesThroughWithoutStaging() {
        let stager = RecordingCredentialStager()
        let broker = HarnProviderCredentialBroker(stageCredentials: stager.stage)
        let reference = "harn-secret://operator/anthropic"

        XCTAssertEqual(
            broker.references(for: ["ANTHROPIC_API_KEY": reference]),
            ["ANTHROPIC_API_KEY": reference]
        )
        XCTAssertTrue(stager.calls.isEmpty)
    }

    func testStagingFailureNeverFallsBackToRawCredentials() {
        let broker = HarnProviderCredentialBroker(
            stageCredentials: { _ in .failed(reason: "helper unavailable") }
        )

        XCTAssertTrue(
            broker.references(for: ["OPENAI_API_KEY": "raw-secret"]).isEmpty
        )
    }

    /// The plumbing half of bc#6679's falsifier: the helper's reason must reach
    /// the caller, not stop at the broker.
    func testStagingFailureReasonReachesTheCallerInsteadOfBeingDiscarded() {
        let reason = "all secret providers failed: keyring: the login keychain is locked"
        let credential = "synthetic-provider-secret-\(UUID().uuidString)"
        let broker = HarnProviderCredentialBroker(
            stageCredentials: { _ in .failed(reason: reason) }
        )

        XCTAssertTrue(broker.references(for: ["OPENAI_API_KEY": credential]).isEmpty)
        XCTAssertEqual(broker.lastStagingFailureReason, reason)
        XCTAssertFalse(
            broker.lastStagingFailureReason?.contains(credential) ?? false,
            "The surfaced reason must never carry a credential value"
        )
    }

    func testSuccessfulStagingClearsAnEarlierFailureReason() {
        let outcomes = MutexBox(initialState: [
            HarnProviderCredentialBroker.CredentialHelperResult.failed(reason: "keyring locked"),
            .succeeded
        ])
        let broker = HarnProviderCredentialBroker(
            stageCredentials: { _ in outcomes.withLock { $0.removeFirst() } }
        )

        _ = broker.references(for: ["OPENAI_API_KEY": "first-synthetic-value"])
        XCTAssertEqual(broker.lastStagingFailureReason, "keyring locked")

        _ = broker.references(for: ["OPENAI_API_KEY": "rotated-synthetic-value"])
        XCTAssertNil(broker.lastStagingFailureReason)
    }

    func testHermeticRunForwardsReferencesWithoutTouchingNativeKeyring() {
        let stager = RecordingCredentialStager()
        let broker = HarnProviderCredentialBroker(
            stageCredentials: stager.stage,
            keychainDisabled: { true }
        )
        let existingReference = "harn-secret://operator/anthropic"

        let references = broker.references(for: [
            "ANTHROPIC_API_KEY": existingReference,
            "OPENAI_API_KEY": "raw-provider-secret"
        ])

        XCTAssertEqual(references, ["ANTHROPIC_API_KEY": existingReference])
        XCTAssertTrue(stager.calls.isEmpty)
    }

    func testHarnLaunchBoundaryRejectsRawProviderCredentialOverrides() {
        let raw = "raw-provider-secret"
        let reference = "harn-secret://operator/openai"

        let environment = HarnVMBridge.harnProcessEnvironment(extra: [
            "ANTHROPIC_API_KEY": raw,
            "OPENAI_API_KEY": reference
        ])

        XCTAssertNil(environment["ANTHROPIC_API_KEY"])
        XCTAssertEqual(environment["OPENAI_API_KEY"], reference)
        XCTAssertEqual(
            environment["HARN_SECRET_NAMESPACE"],
            HarnProviderCredentialBroker.secretNamespace
        )
        XCTAssertEqual(environment[SystemCredentialAccessPolicy.skipEnvironmentKey], "1")
        XCTAssertFalse(environment.values.contains(raw))
    }

    func testExplicitLaunchProviderChainOverridesAmbientFileStore() {
        let environment = HarnVMBridge.harnProcessEnvironment(
            extra: ["HARN_SECRET_PROVIDERS": "env"],
            baseEnvironment: [
                "HARN_SECRET_PROVIDERS": "file",
                HarnSecretStoreResolver.storePathEnvironmentKey: "/test-owned/secrets.json"
            ]
        )

        XCTAssertEqual(environment["HARN_SECRET_PROVIDERS"], "env")
    }

    func testHarnLaunchBoundaryLayersBundledProvidersBelowUserConfig() {
        let userConfig = "/tmp/user-providers.toml"
        let environment = HarnVMBridge.harnProcessEnvironment(
            extra: [:],
            baseEnvironment: ["HARN_PROVIDERS_CONFIG": userConfig]
        )

        XCTAssertEqual(environment["HARN_PROVIDERS_CONFIG"], userConfig)
        XCTAssertEqual(
            environment[HarnVMBridge.hostProvidersConfigEnvironmentKey],
            HarnVMBridge.providersConfigPath
        )
    }

    func testUnchangedCredentialIsStagedOnceAndRotationRestagesIt() {
        let stager = RecordingCredentialStager()
        let broker = HarnProviderCredentialBroker(stageCredentials: stager.stage)

        _ = broker.references(for: ["OPENAI_API_KEY": "first-synthetic-value"])
        _ = broker.references(for: ["OPENAI_API_KEY": "first-synthetic-value"])
        _ = broker.references(for: ["OPENAI_API_KEY": "rotated-synthetic-value"])

        XCTAssertEqual(stager.calls.count, 2)
        XCTAssertEqual(
            stager.calls[1]["burin.provider_auth/openai_api_key"],
            "rotated-synthetic-value"
        )
    }

    func testProjectAllowsStagedCredentialsAndOmitsNothing() {
        let broker = HarnProviderCredentialBroker(
            stageCredentials: { _ in .succeeded }
        )
        let projection = broker.project(["OPENAI_API_KEY": "raw-secret"])
        XCTAssertEqual(
            projection.granted["OPENAI_API_KEY"],
            "harn-secret://burin.provider_auth/openai_api_key"
        )
        XCTAssertTrue(projection.omitted.isEmpty)
        XCTAssertFalse(projection.granted.values.contains("raw-secret"))
    }

    func testProjectMissingInputIsEmptyGrantedAndEmptyOmitted() {
        let broker = HarnProviderCredentialBroker(
            stageCredentials: { _ in .succeeded }
        )
        let projection = broker.project([:])
        XCTAssertTrue(projection.granted.isEmpty)
        XCTAssertTrue(projection.omitted.isEmpty)
        XCTAssertFalse(projection.isStagingFailure)
        XCTAssertFalse(projection.isKeychainDisabled)
    }

    func testProjectEmptyValueIsOmittedNotAStagingFailure() {
        let broker = HarnProviderCredentialBroker(
            stageCredentials: { _ in .succeeded }
        )
        let projection = broker.project(["OPENAI_API_KEY": "   "])
        XCTAssertTrue(projection.granted.isEmpty)
        XCTAssertEqual(projection.omitted.map(\.kind), [.emptyValue])
        XCTAssertEqual(projection.omitted.map(\.envKey), ["OPENAI_API_KEY"])
        XCTAssertFalse(projection.isStagingFailure)
    }

    func testProjectStagingFailureOmitsDiscoveredKeysWithTheHelperReason() {
        let reason = "all secret providers failed: keyring locked"
        let credential = "synthetic-provider-secret-\(UUID().uuidString)"
        let broker = HarnProviderCredentialBroker(
            stageCredentials: { _ in .failed(reason: reason) }
        )
        let projection = broker.project(["OPENAI_API_KEY": credential])
        XCTAssertTrue(projection.granted.isEmpty)
        XCTAssertTrue(projection.isStagingFailure)
        XCTAssertEqual(projection.omitted.map(\.kind), [.stagingFailed])
        XCTAssertEqual(projection.omitted.first?.reason, reason)
        XCTAssertFalse(projection.omitted.contains { $0.reason.contains(credential) })
    }

    func testProjectKeychainDisabledIsDistinctFromStagingFailureAndFromAbsence() {
        let broker = HarnProviderCredentialBroker(
            stageCredentials: { _ in .failed(reason: "should not run") },
            keychainDisabled: { true }
        )
        let projection = broker.project(["OPENAI_API_KEY": "raw-secret"])
        XCTAssertTrue(projection.granted.isEmpty)
        XCTAssertTrue(projection.isKeychainDisabled)
        XCTAssertFalse(projection.isStagingFailure)
        XCTAssertEqual(projection.omitted.map(\.kind), [.keychainDisabled])
        XCTAssertNotEqual(
            broker.project([:]).omitted.map(\.kind),
            projection.omitted.map(\.kind)
        )
    }

    // MARK: - Naming the condition, not a user action (bc#8489)

    func testASecretServiceFaultReportsIndicatorsWithoutInventingAPromptHistory() {
        let helperWords = "all secret providers failed: keyring: failed to store keyring "
            + "credential: Couldn't access platform storage: SS error: prompt dismissed"
        let named = HarnProviderCredentialBroker.diagnosedCause(
            helperWords,
            chain: "keyring",
            hasPromptIndicators: false
        )

        XCTAssertTrue(
            named.contains("no desktop-session indicators"),
            "report the observed diagnostic context: \(named)"
        )
        XCTAssertTrue(
            named.contains("configured secret providers: keyring"),
            "the reader has to know the configured provider chain: \(named)"
        )
        XCTAssertFalse(named.contains("did not occur"), "environment indicators cannot prove prompt history")
        XCTAssertFalse(named.contains("host has no secret store"), "missing indicators cannot prove an absent service")
        XCTAssertTrue(
            named.contains(helperWords),
            "the helper's own words must survive, so nothing is hidden: \(named)"
        )
    }

    /// Negative control. Without it, a rewrite that fired on every failure
    /// would pass the assertions above while destroying every other diagnosis.
    func testAnUnrelatedHelperFailureKeepsItsOwnWordsAndGainsOnlyTheChain() {
        let helperWords = "the credential payload could not be encoded"
        let named = HarnProviderCredentialBroker.diagnosedCause(
            helperWords,
            chain: "keyring",
            hasPromptIndicators: false
        )

        XCTAssertEqual(named, "configured secret providers: keyring; \(helperWords)")
        XCTAssertFalse(
            named.contains("no desktop-session indicators"),
            "a failure that is not a secret-store fault must not be diagnosed as one: \(named)"
        )
    }

    func testAnEmptyChainSaysNoProviderWasConfiguredRatherThanNamingNone() {
        let named = HarnProviderCredentialBroker.diagnosedCause(
            "boom",
            chain: "",
            hasPromptIndicators: false
        )
        XCTAssertTrue(
            named.contains("no secret provider was configured"),
            "an empty chain is its own condition, not an empty list: \(named)"
        )
    }

    // MARK: - The documented override stops being a silent no-op (bc#8489)

    /// NEGATIVE CONTROL for the rewrite above. A session that could have shown
    /// a dialog keeps the helper's words, or a real dismissal is reported as a
    /// host with no secret store and the reader looks in the wrong place.
    func testADismissedPromptOnASessionThatCouldPromptIsNotRewritten() {
        let helperWords = "all secret providers failed: keyring: Couldn't access platform "
            + "storage: SS error: prompt dismissed"
        let named = HarnProviderCredentialBroker.diagnosedCause(
            helperWords,
            chain: "keyring",
            hasPromptIndicators: true
        )

        XCTAssertEqual(named, "configured secret providers: keyring; \(helperWords)")
        XCTAssertFalse(
            named.contains("did not occur"),
            "a session that can prompt must not be told the prompt never happened: \(named)"
        )
    }

    func testACallerNamedProviderChainIsHonoured() {
        XCTAssertEqual(
            HarnProviderCredentialBroker.requestedProviderChain(
                in: ["HARN_SECRET_PROVIDERS": "keyring"]
            ),
            "keyring"
        )
    }

    /// A helper cannot serve an `env` chain, because staging and read-back
    /// verification are separate helper processes and the `env` provider
    /// writes into the process that performs the write. The broker routes an
    /// explicit `env` chain to session memory before any helper runs (see
    /// `HarnSessionSecretMemoryTests`); this is the helper-level refusal.
    func testAnEnvChainIsRefusedRatherThanHonouredIntoADroppedSession() {
        XCTAssertNil(
            HarnProviderCredentialBroker.requestedProviderChain(
                in: ["HARN_SECRET_PROVIDERS": "env,keyring"]
            ),
            "a chain this broker cannot serve must not be selected"
        )
        let refusal = HarnProviderCredentialBroker.unsupportedProviderChain("env,keyring")
        XCTAssertNotNil(refusal)
        XCTAssertTrue(
            refusal?.contains("separate helper processes") ?? false,
            "the refusal has to say why, or it reads as an arbitrary restriction: "
                + "\(refusal ?? "nil")"
        )
        XCTAssertNil(
            HarnProviderCredentialBroker.unsupportedProviderChain("keyring"),
            "a chain this broker can serve must not be refused"
        )
    }

    func testAnAbsentOrBlankChainLeavesTheDefaultInPlace() {
        XCTAssertNil(HarnProviderCredentialBroker.requestedProviderChain(in: [:]))
        XCTAssertNil(
            HarnProviderCredentialBroker.requestedProviderChain(
                in: ["HARN_SECRET_PROVIDERS": "   "]
            ),
            "a blank override must not select an empty chain, which would disable every provider"
        )
    }
}

private final class RecordingCredentialStager: @unchecked Sendable {
    private(set) var calls: [[String: String]] = []

    lazy var stage: @Sendable ([String: String])
        -> HarnProviderCredentialBroker.CredentialHelperResult = { [weak self] credentials in
            self?.calls.append(credentials)
            return .succeeded
        }
}

/// The direct helper exits successfully only after its child acknowledges an
/// open inherited stderr descriptor. The test controls when that writer closes;
/// no sleep or scheduling race supplies the unfinished-reader condition.
private final class HeldBrokerStderrFixture {
    let directory: URL
    let helper: URL
    let ready: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        helper = directory.appendingPathComponent("held-stderr-helper")
        ready = directory.appendingPathComponent("ready-proof")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        set -eu
        /bin/cat >/dev/null
        root=$(/usr/bin/dirname "$0")
        /usr/bin/mkfifo "$root/release" "$root/ready" "$root/completed"
        (
          exec 9<> "$root/release"
          printf 'ready\\n' > "$root/ready-proof"
          printf 'ready\\n' > "$root/ready"
          IFS= read -r release <&9
          exec 2>&-
          printf 'completed\\n' > "$root/completed"
        ) &
        IFS= read -r ready < "$root/ready"
        test "$ready" = ready
        exit 0
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
    }

    func releaseAndRemove() {
        // The ready witness means the child's read/write control descriptor is
        // open before the helper exits, so this release never waits for a reader
        // that has not started. Preserve an unstarted fixture on launch failure.
        guard FileManager.default.fileExists(atPath: ready.path) else { return }
        do {
            let release = try FileHandle(forWritingTo: directory.appendingPathComponent("release"))
            try release.write(contentsOf: Data("release\n".utf8))
            try release.close()
            let completed = try FileHandle(forReadingFrom: directory.appendingPathComponent("completed"))
            let acknowledgement = completed.readDataToEndOfFile()
            try completed.close()
            XCTAssertEqual(String(data: acknowledgement, encoding: .utf8), "completed\n")
            try FileManager.default.removeItem(at: directory)
        } catch {
            XCTFail("Could not reconcile the controlled stderr writer: \(error)")
        }
    }
}
