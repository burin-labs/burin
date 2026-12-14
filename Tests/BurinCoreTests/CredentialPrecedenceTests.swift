import XCTest
@testable import BurinCore

final class CredentialPrecedenceTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-precedence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try await super.tearDown()
    }

    func testCanonicalEnvFilePointerIsFirstCandidate() {
        let canonical = "/tmp/canonical-source/.env"
        let candidates = CredentialPrecedence.defaultDotEnvCandidates(
            environment: ["BURIN_EVAL_ENV_FILE": canonical]
        )

        XCTAssertEqual(candidates.first, canonical)
        XCTAssertTrue(candidates.contains(BurinPlatformPaths.burinFile(".env")))
    }

    func testCanonicalEnvFileAliasHonoredWhenPrimaryUnset() {
        let canonical = "/tmp/canonical-source/aliased.env"
        let candidates = CredentialPrecedence.defaultDotEnvCandidates(
            environment: ["BURIN_EVAL_DOTENV_PATH": canonical]
        )

        XCTAssertEqual(candidates.first, canonical)
    }

    func testNoCanonicalPointerLeavesExtraThenUserFallback() {
        let extra = "/tmp/host-extra/.env"
        let candidates = CredentialPrecedence.defaultDotEnvCandidates(
            environment: [:],
            extraCandidates: [extra]
        )

        XCTAssertEqual(candidates.first, extra)
        XCTAssertEqual(candidates.last, BurinPlatformPaths.burinFile(".env"))
    }

    func testProcessEnvironmentBeatsDotenvForTheSameKey() {
        let hit = CredentialPrecedence.resolve(
            envKeys: ["OPENAI_API_KEY"],
            processEnvironment: ["OPENAI_API_KEY": "from-process"],
            dotenv: ["OPENAI_API_KEY": "from-file"]
        )

        XCTAssertEqual(hit?.tier, .processEnvironment)
        XCTAssertEqual(hit?.value, "from-process")
    }

    func testIndependentInputsResolveEveryNameThroughItsOwnTier() {
        let hits = CredentialPrecedence.resolveIndependent(
            envKeys: ["NOVEL_SDK_TOKEN", "NOVEL_SDK_PROFILE", "NOVEL_SDK_EMPTY", "NOVEL_SDK_ABSENT"],
            processEnvironment: ["NOVEL_SDK_TOKEN": "process-token", "NOVEL_SDK_EMPTY": " "],
            dotenv: [
                "NOVEL_SDK_TOKEN": "shadowed-token", "NOVEL_SDK_PROFILE": "file-profile",
                "NOVEL_SDK_EMPTY": "file-fallback", "UNDECLARED_SECRET": "excluded"
            ]
        )
        XCTAssertEqual(Set(hits.keys), ["NOVEL_SDK_TOKEN", "NOVEL_SDK_PROFILE", "NOVEL_SDK_EMPTY"])
        XCTAssertEqual(hits["NOVEL_SDK_TOKEN"]?.value, "process-token")
        XCTAssertEqual(hits["NOVEL_SDK_TOKEN"]?.tier, .processEnvironment)
        XCTAssertEqual(hits["NOVEL_SDK_PROFILE"]?.value, "file-profile")
        XCTAssertEqual(hits["NOVEL_SDK_PROFILE"]?.tier, .dotenvFile)
        XCTAssertEqual(hits["NOVEL_SDK_EMPTY"]?.value, "file-fallback")
        XCTAssertEqual(hits["NOVEL_SDK_EMPTY"]?.tier, .dotenvFile)
    }

    func testPreferredKeyInDotenvBeatsAliasInProcessEnvironment() {
        let hit = CredentialPrecedence.resolve(
            envKeys: ["AI_GATEWAY_API_KEY", "VERCEL_AI_GATEWAY_API_KEY"],
            processEnvironment: ["VERCEL_AI_GATEWAY_API_KEY": "alias-process"],
            dotenv: ["AI_GATEWAY_API_KEY": "preferred-file"]
        )

        XCTAssertEqual(hit?.envKey, "AI_GATEWAY_API_KEY")
        XCTAssertEqual(hit?.tier, .dotenvFile)
        XCTAssertEqual(hit?.value, "preferred-file")
    }

    func testDurableReaderIsLastAndOnlyUsedWhenEarlierTiersMiss() {
        let hit = CredentialPrecedence.resolve(
            envKeys: ["OPENAI_API_KEY"],
            processEnvironment: [:],
            dotenv: [:],
            durableValue: { _ in "from-store" }
        )

        XCTAssertEqual(hit?.tier, .durableStore)
        XCTAssertEqual(hit?.value, "from-store")
    }

    func testLoadFirstDotEnvSkipsMissingCandidates() throws {
        let missing = tempDir.appendingPathComponent("missing.env").path
        let present = tempDir.appendingPathComponent("present.env")
        try "OPENAI_API_KEY=from-candidate\n".write(to: present, atomically: true, encoding: .utf8)

        let loaded = CredentialPrecedence.loadFirstDotEnv(candidates: [missing, present.path])

        XCTAssertEqual(loaded?.values["OPENAI_API_KEY"], "from-candidate")
        XCTAssertEqual(loaded?.path, (present.path as NSString).standardizingPath)
    }

    func testParseStripsQuotesAndDecodesTabEscape() {
        let values = CredentialPrecedence.parseDotEnv(
            """
            OPENAI_API_KEY="sk-key-value"
            NOTE='single'
            ESCAPED=col1\\tcol2
            """
        )

        XCTAssertEqual(values["OPENAI_API_KEY"], "sk-key-value")
        XCTAssertEqual(values["NOTE"], "single")
        XCTAssertEqual(values["ESCAPED"], "col1\tcol2")
    }

    func testDecodeDotEnvEscapesHandlesCommonSequences() {
        let decoded = CredentialPrecedence.decodeDotEnvEscapes(#"line1\nline2\t\"quoted\""#)
        XCTAssertEqual(decoded, "line1\nline2\t\"quoted\"")
    }

    func testParseRejectsEmbeddedNUL() {
        let values = CredentialPrecedence.parseDotEnv("OPENAI_API_KEY=abc\u{0}def")
        XCTAssertNil(values["OPENAI_API_KEY"])
    }

    // MARK: - bc#7623: project .env tier and typed source errors

    func testProjectRootsFollowRustPrecedence() {
        let roots = CredentialPrecedence.projectRoots(
            explicit: "/work/explicit",
            environment: ["HARN_PROJECT_ROOT": "/work/harn"],
            currentDirectory: "/work/cwd"
        )
        XCTAssertEqual(roots, ["/work/explicit", "/work/harn", "/work/cwd"])
    }

    func testProjectRootsDedupeAndDropEmpty() {
        let roots = CredentialPrecedence.projectRoots(
            explicit: "/work/same",
            environment: ["HARN_PROJECT_ROOT": ""],
            currentDirectory: "/work/same"
        )
        XCTAssertEqual(roots, ["/work/same"])
    }

    func testProjectDotEnvSitsBetweenPointerAndUserFallback() {
        let canonical = "/tmp/canonical-source/.env"
        let candidates = CredentialPrecedence.defaultDotEnvCandidates(
            environment: ["BURIN_EVAL_ENV_FILE": canonical],
            projectRoots: ["/work/project"]
        )
        XCTAssertEqual(candidates.first, canonical)
        XCTAssertEqual(candidates[1], "/work/project/.env")
        XCTAssertEqual(candidates.last, BurinPlatformPaths.burinFile(".env"))
    }

    func testLiveGauntletEnvironmentAdmitsOnlyOpaqueCredentialReferences() {
        let gauntlet = FirstRunGauntlet(options: FirstRunGauntletOptions())
        var context = FirstRunGauntletContext()
        context.projectedCredentialEnvironment = [
            "FIREWORKS_API_KEY": "raw-value-must-not-cross",
            "OPENAI_API_KEY": "harn-secret://burin.first_run_gauntlet/openai_api_key"
        ]

        XCTAssertEqual(
            gauntlet.liveCredentialEnvironment(context: context),
            ["OPENAI_API_KEY": "harn-secret://burin.first_run_gauntlet/openai_api_key"]
        )
    }

    /// A measured synthetic grant must carry names and opaque references only.
    /// Explicit provider/file selection isolates this canary from operator keys.
    func testCredentialStageOutcomeNeverCarriesTheCredentialValue() async throws {
        let provider = try unusedCatalogProvider()
        let envKey = try XCTUnwrap(provider.authEnvKeys.first)
        let secret = "leak-canary-\(UUID().uuidString)"
        let envFile = tempDir.appendingPathComponent("canary.env")
        try "\(envKey)=\(secret)\n"
            .write(to: envFile, atomically: true, encoding: .utf8)

        let gauntlet = FirstRunGauntlet(options: FirstRunGauntletOptions(
            projectRoot: tempDir.path,
            provider: provider.name,
            envFile: envFile.path
        ))
        var context = FirstRunGauntletContext()
        defer { gauntlet.cleanUpCredentialGrant(context: &context) }
        let outcome = await gauntlet.probeCredentialGrant(context: &context)

        XCTAssertFalse(outcome.detail.contains(secret), "stage detail carries the credential value")
        for (key, value) in outcome.facts {
            XCTAssertFalse(value.contains(secret), "fact \(key) carries the credential value")
        }
        if outcome.status == .skipped,
           outcome.skipReason == .keychainDisabledByContract,
           SystemCredentialAccessPolicy.isDisabled(),
           outcome.facts["omission_kind"] == ProviderCredentialOmissionKind.keychainDisabled.rawValue {
            throw XCTSkip("credential-store policy denied access and the broker measured it")
        }
        XCTAssertEqual(outcome.status, .passed)
        XCTAssertEqual(outcome.facts["projection_probe"], "ok")
        XCTAssertEqual(outcome.facts["candidate_provider_count"], "1")
        XCTAssertEqual(outcome.facts["discovered_count"], "1")
        XCTAssertEqual(outcome.facts["discovered_env_keys"], envKey)
        XCTAssertEqual(outcome.facts["granted_count"], "1")
        XCTAssertEqual(context.grantedProviders, Set([provider.name]))
        XCTAssertEqual(Set(context.projectedCredentialEnvironment.keys), Set([envKey]))
        let reference = try XCTUnwrap(context.projectedCredentialEnvironment[envKey])
        XCTAssertTrue(reference.hasPrefix(HarnProviderCredentialBroker.referencePrefix))
        XCTAssertFalse(reference.contains(secret), "projected reference carries the credential value")
    }

    func testReadDotEnvThrowsTypedErrorForMissingPath() {
        let missing = tempDir.appendingPathComponent("nope.env").path
        XCTAssertThrowsError(try CredentialPrecedence.readDotEnv(at: missing)) { error in
            XCTAssertEqual(error as? CredentialPrecedence.SourceError, .unreadable(path: missing))
        }
    }

    func testReadDotEnvReturnsParsedValuesForReadablePath() throws {
        let path = tempDir.appendingPathComponent("ok.env").path
        try "FOO_KEY=bar\n".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(try CredentialPrecedence.readDotEnv(at: path), ["FOO_KEY": "bar"])
    }

    private func unusedCatalogProvider() throws -> ProviderRegistry.Provider {
        let processEnvironment = ProcessInfo.processInfo.environment
        return try XCTUnwrap(ProviderRegistry.shared.providers().first(where: {
            $0.requiresAPIKey && !$0.authEnvKeys.isEmpty
                && $0.authEnvKeys.allSatisfy { CredentialPrecedence.nonEmpty(processEnvironment[$0]) == nil }
        }), "the credential canary requires a provider with every auth alias absent from the process")
    }
}
