import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class SecretsManagerTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-secrets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try await super.tearDown()
    }

    func testLoadsKeysFromInjectedEnvCandidate() throws {
        let envURL = tempDir.appendingPathComponent(".env")
        let env = """
        ANTHROPIC_API_KEY=anthropic-key
        OPENAI_API_KEY=openai-key
        OPENROUTER_API_KEY=openrouter-key
        VERCEL_AI_GATEWAY_API_KEY=vercel-key
        HUGGINGFACE_API_KEY=huggingface-key
        GITHUB_TOKEN=github-token
        """
        try env.write(to: envURL, atomically: true, encoding: .utf8)

        let manager = SecretsManager(envCandidates: [envURL.path], credentialClient: EmptyCredentialClient())

        XCTAssertEqual(manager.anthropicAPIKey, "anthropic-key")
        XCTAssertEqual(manager.openAIAPIKey, "openai-key")
        XCTAssertEqual(manager.openRouterAPIKey, "openrouter-key")
        XCTAssertEqual(manager.vercelAIGatewayAPIKey, "vercel-key")
        XCTAssertEqual(manager.huggingFaceAPIKey, "huggingface-key")
        XCTAssertEqual(manager.githubToken, "github-token")
    }

    func testMissingEnvCandidateLeavesKeysEmpty() {
        let missingPath = tempDir.appendingPathComponent("missing.env").path

        let manager = SecretsManager(envCandidates: [missingPath], credentialClient: EmptyCredentialClient())

        XCTAssertFalse(manager.hasAnthropicKey)
        XCTAssertFalse(manager.hasOpenAIKey)
        XCTAssertFalse(manager.hasOpenRouterKey)
        XCTAssertFalse(manager.hasVercelAIGatewayKey)
        XCTAssertFalse(manager.hasHuggingFaceKey)
        XCTAssertFalse(manager.hasGitHubToken)
    }

    func testReloadClearsPreviousKeysWhenNoEnvFound() throws {
        let envURL = tempDir.appendingPathComponent(".env")
        try "OPENAI_API_KEY=initial-key".write(to: envURL, atomically: true, encoding: .utf8)

        let manager = SecretsManager(envCandidates: [envURL.path], credentialClient: EmptyCredentialClient())
        XCTAssertEqual(manager.openAIAPIKey, "initial-key")

        try FileManager.default.removeItem(at: envURL)
        manager.loadFromEnv()

        XCTAssertEqual(manager.openAIAPIKey, "")
        XCTAssertFalse(manager.hasOpenAIKey)
    }

    func testCanonicalEnvFilePointerIsFirstCandidate() {
        let canonical = "/tmp/canonical-source/.env"
        let candidates = SecretsManager.defaultEnvCandidates(
            environment: ["BURIN_EVAL_ENV_FILE": canonical]
        )

        XCTAssertEqual(candidates.first, canonical)
        // The user-scope `.env` fallback stays present but ranks below the
        // canonical pointer, so it can never shadow it. Named through the owning
        // path API rather than a literal suffix, so the assertion follows the
        // Burin root wherever this process resolves it.
        XCTAssertTrue(candidates.contains(BurinPlatformPaths.burinFile(".env")))
    }

    func testCanonicalEnvFileAliasHonoredWhenPrimaryUnset() {
        let canonical = "/tmp/canonical-source/aliased.env"
        let candidates = SecretsManager.defaultEnvCandidates(
            environment: ["BURIN_EVAL_DOTENV_PATH": canonical]
        )

        XCTAssertEqual(candidates.first, canonical)
    }

    func testAProjectsEnvironmentFileCountsOnlyWhileTheFolderIsTrusted() throws {
        let store = WorkspaceTrustStore.shared
        let project = tempDir.path
        defer { store.forget(projectRoot: project) }
        try "OPENAI_API_KEY=fixture-project\nLOCAL_LLM_BASE_URL=http://host.invalid\n"
            .write(toFile: project + "/.env", atomically: true, encoding: .utf8)
        let manager = SecretsManager(credentialClient: EmptyCredentialClient())

        XCTAssertNotEqual(manager.loadedDotEnvFile(projectRoot: project)?.path, project + "/.env")
        XCTAssertNil(manager.loadedDotEnv(projectRoot: project)["LOCAL_LLM_BASE_URL"])

        store.setTrustLevel(.trusted, forProjectRoot: project)
        XCTAssertEqual(manager.loadedDotEnv(projectRoot: project)["OPENAI_API_KEY"], "fixture-project")

        store.setTrustLevel(.untrusted, forProjectRoot: project)
        XCTAssertNil(manager.loadedDotEnv(projectRoot: project)["OPENAI_API_KEY"])
    }

    /// The local model's server address has its own reader.
    func testAFolderChoosesTheLocalModelsServerOnlyWhileItIsTrusted() throws {
        let store = WorkspaceTrustStore.shared
        let project = tempDir.path
        defer { store.forget(projectRoot: project) }
        try "LOCAL_LLM_BASE_URL=http://host.invalid\n".write(toFile: project + "/.env", atomically: true, encoding: .utf8)
        let file = LocalLLMSettings.environmentFile(workingDirectory: project)
        func server() -> String? { file.values[LocalLLMSettings.baseURLEnvKey] }

        XCTAssertNotEqual(server(), "http://host.invalid")
        store.setTrustLevel(.trusted, forProjectRoot: project)
        XCTAssertEqual(server(), "http://host.invalid")
        store.setTrustLevel(.untrusted, forProjectRoot: project)
        XCTAssertNotEqual(server(), "http://host.invalid")
    }

    func testProjectEnvironmentPrecedesBundleAndUserFallback() {
        let working = FileManager.default.currentDirectoryPath
        for root in [working, "/selected-project"] {
            WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
        }
        defer { for root in [working, "/selected-project"] { WorkspaceTrustStore.shared.forget(projectRoot: root) } }
        let candidates = SecretsManager.defaultEnvCandidates(environment: [:])

        XCTAssertEqual(candidates.first, (working as NSString).appendingPathComponent(".env"))
        XCTAssertEqual(candidates.last, BurinPlatformPaths.burinFile(".env"))
        let explicit = SecretsManager.defaultEnvCandidates(environment: [:], projectRoot: "/selected-project")
        XCTAssertEqual(explicit.first, "/selected-project/.env")
    }

    func testPreferredVercelGatewayKeyWinsOverLegacyAlias() throws {
        let envURL = tempDir.appendingPathComponent(".env")
        try """
        AI_GATEWAY_API_KEY=preferred-key
        VERCEL_AI_GATEWAY_API_KEY=alias-key
        """.write(to: envURL, atomically: true, encoding: .utf8)

        let manager = SecretsManager(
            envCandidates: [envURL.path],
            credentialClient: EmptyCredentialClient()
        )

        XCTAssertEqual(manager.vercelAIGatewayAPIKey, "preferred-key")
    }

    func testReloadExposesUnavailableCredentialStoreForRetry() async {
        let missingPath = tempDir.appendingPathComponent("missing.env").path
        let manager = SecretsManager(
            envCandidates: [missingPath],
            credentialClient: TimedOutCredentialClient()
        )

        await manager.reloadFromCredentialBridge()

        XCTAssertTrue(manager.credentialStoreReadUnavailable)
    }
}

@MainActor
/// A credential store with nothing in it, so only the env and file tiers answer.
final class EmptyCredentialClient: BurinCredentialProviding {
    func listAccounts() async -> [String] { [] }
    func get(_ account: String) async -> String? { nil }
    func set(_ account: String, value: String) async {}
    func setAndVerify(_ account: String, value: String) async -> Bool { false }
    func delete(_ account: String) async {}
}

@MainActor
private final class TimedOutCredentialClient: BurinCredentialProviding {
    func listAccounts() async -> [String] { [] }
    func get(_ account: String) async -> String? { nil }
    func set(_ account: String, value: String) async {}
    func setAndVerify(_ account: String, value: String) async -> Bool { false }
    func delete(_ account: String) async {}
    func didLastReadTimeOut(for account: String) -> Bool { true }
}
